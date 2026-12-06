#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

base_url="${WAF_URL:-https://localhost:8443}"
ca_file="${TLS_CA_FILE:-.tls/ca.crt}"

command -v curl >/dev/null 2>&1 || fail "curl не найден"

restart_waf() {
    compose restart waf >/dev/null
    attempt=1
    while [ "$attempt" -le 30 ]; do
        if compose exec -T api-gateway python -c \
            'import socket; s = socket.create_connection(("waf", 8080), 2); s.close()' \
            >/dev/null 2>&1; then
            return 0
        fi
        sleep 1
        attempt=$((attempt + 1))
    done
    compose logs waf >&2 || true
    fail "WAF не готов"
}

request_status() {
    curl --cacert "$ca_file" -sS -o /dev/null -w '%{http_code}' "$@"
}

echo "=== 1. Обычный запрос проходит через WAF ==="
restart_waf
status="$(request_status "$base_url/")"
[ "$status" = 200 ] || fail "ожидался HTTP 200, получен $status"
pass "безопасный запрос пропущен"

echo "=== 2. SQL injection блокируется OWASP CRS ==="
status="$(request_status --get --data-urlencode "track_section=1' OR '1'='1' --" "$base_url/api/tickets")"
[ "$status" = 403 ] || fail "SQLi: ожидался HTTP 403, получен $status"
pass "SQL injection заблокирована"

echo "=== 3. XSS блокируется OWASP CRS ==="
status="$(request_status --get --data-urlencode 'track_section=<script>alert(document.cookie)</script>' "$base_url/api/tickets")"
[ "$status" = 403 ] || fail "XSS: ожидался HTTP 403, получен $status"
pass "XSS заблокирован"

echo "=== 4. Лимит 10 запросов с IP за минуту ==="
restart_waf
compose exec -T api-gateway python -c '
import urllib.error
import urllib.request

for number in range(1, 11):
    response = urllib.request.urlopen(f"http://waf:8080/styles.css?waf_rate={number}", timeout=5)
    if response.status != 200:
        raise SystemExit(f"запрос {number}: ожидался 200, получен {response.status}")

try:
    urllib.request.urlopen("http://waf:8080/styles.css?waf_rate=11", timeout=5)
except urllib.error.HTTPError as error:
    if error.code == 429:
        print("10 запросов прошли, 11-й заблокирован с HTTP 429")
    else:
        raise SystemExit(f"ожидался 429, получен {error.code}")
else:
    raise SystemExit("11-й запрос не был заблокирован")
'
pass "лимит 10 запросов в минуту работает"

status="$(request_status "$base_url/")"
[ "$status" = 200 ] || fail "приложение недоступно после WAF-тестов: HTTP $status"

echo
echo "Итог: WAF пропускает обычный трафик и блокирует rate limit, SQLi и XSS"
