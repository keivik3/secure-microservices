#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

echo "=== 1. Plain HTTP снаружи не публикуется ==="
if curl -fsS --connect-timeout 2 http://127.0.0.1:8000/ >/dev/null 2>&1; then
    fail "plain HTTP на порту 8000 неожиданно доступен"
fi
pass "внешний plain HTTP недоступен"

echo "=== 2. HTTPS проверяется локальным CA ==="
status="$(curl --cacert .tls/ca.crt -sS -o /dev/null -w '%{http_code}' https://localhost:8443/)"
[ "$status" = 200 ] || fail "HTTPS: ожидался 200, получен $status"
openssl verify -CAfile .tls/ca.crt .tls/server.crt >/dev/null
openssl x509 -in .tls/server.crt -noout -checkend 86400 >/dev/null
pass "TLS-цепочка, hostname и срок действия корректны"

echo
echo "Итог: внешний трафик принимается только по TLS"
