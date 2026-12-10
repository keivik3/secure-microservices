#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

echo "=== 1. Plain HTTP снаружи не публикуется ==="
if curl -fsS --connect-timeout 2 http://127.0.0.1:8000/ >/dev/null 2>&1; then
    fail "plain HTTP на порту 8000 неожиданно доступен"
fi
pass "внешний plain HTTP недоступен"

for port in 3000 8080 9000 9091 15672 18080; do
    if curl -fsS --connect-timeout 1 "http://127.0.0.1:$port/" >/dev/null 2>&1; then
        fail "management plain HTTP неожиданно доступен на порту $port"
    fi
done
pass "plain HTTP management-порты наружу не опубликованы"

echo "=== 2. HTTPS проверяется локальным CA ==="
status="$(curl --cacert .tls/ca.crt -sS -o /dev/null -w '%{http_code}' https://localhost:8443/)"
[ "$status" = 200 ] || fail "HTTPS: ожидался 200, получен $status"
openssl verify -CAfile .tls/ca.crt .tls/server.crt >/dev/null
openssl x509 -in .tls/server.crt -noout -checkend 86400 >/dev/null
pass "TLS-цепочка, hostname и срок действия корректны"

curl --cacert .tls/ca.crt -fsS https://127.0.0.1:9443/api/health >/dev/null
curl --cacert .tls/ca.crt -fsS https://127.0.0.1:9444/-/ready >/dev/null
pass "Grafana и Prometheus доступны только через management TLS gateway"

echo "=== 3. Внутренний gRPC принимает только mTLS ==="
compose exec -T api-gateway python -c '
import grpc
channel = grpc.insecure_channel("central-server:50051")
try:
    grpc.channel_ready_future(channel).result(timeout=2)
except grpc.FutureTimeoutError:
    pass
else:
    raise SystemExit("plaintext gRPC неожиданно подключился к central-server")
'
pass "plaintext gRPC отклонён; штатный mTLS уже подтверждён healthcheck приложения"

echo "=== 4. Data-plane принимает только TLS ==="
compose exec -T repair-service python -c '
import os
import ssl
import pika
import psycopg2
import redis

ca = "/run/grpc-tls/ca.crt"

psycopg2.connect(
    host="postgres", dbname="rail_repair", user="app",
    password=os.environ["POSTGRES_PASSWORD"], sslmode="verify-full", sslrootcert=ca,
).close()
assert redis.Redis(
    host="redis", port=6379, password=os.environ["REDIS_PASSWORD"],
    ssl=True, ssl_ca_certs=ca, ssl_check_hostname=True,
).ping()
credentials = pika.PlainCredentials(os.environ["RABBITMQ_USER"], os.environ["RABBITMQ_PASS"])
connection = pika.BlockingConnection(pika.ConnectionParameters(
    "rabbitmq", 5671, credentials=credentials,
    ssl_options=pika.SSLOptions(ssl.create_default_context(cafile=ca), "rabbitmq"),
))
connection.close()

def rejected(connect):
    try:
        resource = connect()
    except Exception:
        return
    close = getattr(resource, "close", None)
    if close:
        close()
    raise SystemExit("plaintext data-plane connection unexpectedly succeeded")

rejected(lambda: psycopg2.connect(
    host="postgres", dbname="rail_repair", user="app",
    password=os.environ["POSTGRES_PASSWORD"], sslmode="disable", connect_timeout=2,
))
rejected(lambda: redis.Redis(
    host="redis", port=6379, password=os.environ["REDIS_PASSWORD"],
    ssl=False, socket_connect_timeout=2, socket_timeout=2,
).ping())
rejected(lambda: pika.BlockingConnection(pika.ConnectionParameters(
    "rabbitmq", 5671, credentials=credentials, socket_timeout=2, stack_timeout=3,
)))
'
pass "PostgreSQL, Redis и RabbitMQ принимают TLS и отклоняют plaintext"

echo
echo "Итог: внешний, gRPC и data-plane трафик защищены TLS"
