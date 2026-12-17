#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

echo "=== 1. Незашифрованный HTTP снаружи не публикуется ==="
if curl -fsS --connect-timeout 2 http://127.0.0.1:8000/ >/dev/null 2>&1; then
    fail "незашифрованный HTTP на порту 8000 неожиданно доступен"
fi
pass "внешний незашифрованный HTTP недоступен"

for port in 3000 8080 9000 9091 15672 18080; do
    if curl -fsS --connect-timeout 1 "http://127.0.0.1:$port/" >/dev/null 2>&1; then
        fail "административный HTTP неожиданно доступен на порту $port"
    fi
done
pass "административные HTTP-порты наружу не опубликованы"

echo "=== 2. HTTPS проверяется локальным CA ==="
status="$(curl --cacert .tls/ca.crt -sS -o /dev/null -w '%{http_code}' https://localhost:8443/)"
[ "$status" = 200 ] || fail "HTTPS: ожидался 200, получен $status"
openssl verify -CAfile .tls/ca.crt .tls/server.crt >/dev/null
openssl x509 -in .tls/server.crt -noout -checkend 86400 >/dev/null
pass "TLS-цепочка, hostname и срок действия корректны"

curl --cacert .tls/ca.crt -fsS https://127.0.0.1:9443/api/health >/dev/null
curl --cacert .tls/ca.crt -fsS https://127.0.0.1:9444/-/ready >/dev/null
pass "Grafana и Prometheus доступны только через административный TLS gateway"

echo "=== 3. Внутренний gRPC принимает только mTLS ==="
compose exec -T api-gateway python -c '
import grpc
for target in ("repair-service:50054", "user-service:50053"):
    channel = grpc.insecure_channel(target)
    try:
        grpc.channel_ready_future(channel).result(timeout=2)
    except grpc.FutureTimeoutError:
        continue
    raise SystemExit(f"незашифрованный gRPC неожиданно подключился к {target}")
'
pass "незашифрованный gRPC отклонён; mTLS подтверждён healthcheck приложения"

echo "=== 4. Хранилища принимают только TLS ==="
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
    raise SystemExit("незашифрованное подключение к хранилищу неожиданно прошло")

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
pass "PostgreSQL, Redis и RabbitMQ принимают TLS и отклоняют незашифрованные соединения"

echo
echo "Итог: внешний трафик, gRPC и подключения к хранилищам защищены TLS"
