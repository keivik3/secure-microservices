#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
export COMPOSE_PROFILES=acl-demo

cleanup() {
    remove_services acl-denied-client
}
trap cleanup EXIT INT TERM

compose up -d acl-denied-client >/dev/null

echo "=== 1. Запрещённый IP-адрес источника ==="
compose exec -T acl-denied-client python -c '
import urllib.error
import urllib.request
try:
    urllib.request.urlopen("http://waf:8080/", timeout=5)
except urllib.error.HTTPError as error:
    if error.code != 403:
        raise SystemExit(f"ожидался 403, получен {error.code}")
else:
    raise SystemExit("запрещённый IP был пропущен")
'
pass "IP 172.30.10.250 заблокирован с HTTP 403"

echo "=== 2. Разрешённый IP-адрес источника ==="
status="$(curl --cacert .tls/ca.crt -sS -o /dev/null -w '%{http_code}' https://localhost:8443/)"
[ "$status" = 200 ] || fail "разрешённый IP: ожидался 200, получен $status"
pass "разрешённый IP пропущен"

echo
echo "Итог: ACL блокирует denylist и пропускает остальные IP"
