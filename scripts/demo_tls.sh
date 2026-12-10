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

echo
echo "Итог: внешний трафик принимается только по TLS"
