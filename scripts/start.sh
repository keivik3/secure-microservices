#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

CONTAINER_ENGINE="${1:-docker}"
COMPOSE_PROFILES=security-monitoring
export CONTAINER_ENGINE COMPOSE_PROFILES

. scripts/lib/runtime.sh

sh scripts/init_env.sh
sh scripts/init_tls.sh
set -a
. ./.env
set +a

compose down --remove-orphans >/dev/null 2>&1 || true
compose up -d --build >/tmp/rail-repair-start.log 2>&1 || {
    cat /tmp/rail-repair-start.log >&2
    fail "не удалось собрать и запустить стенд"
}
sh scripts/keycloak-setup.sh

auth_ready() {
    printf '%s' "$KEYCLOAK_ADMIN_PASSWORD" | compose exec -T api-gateway python -c '
import json
import sys
import urllib.request

request = urllib.request.Request(
    "http://127.0.0.1:8000/api/auth/login",
    data=json.dumps({"username": "admin", "password": sys.stdin.read()}).encode(),
    headers={"Content-Type": "application/json"},
)
response = json.load(urllib.request.urlopen(request, timeout=10))
raise SystemExit("access_token" not in response)
' >/dev/null 2>&1
}

graylog_ready() {
    curl --max-time 3 -fsS -u "admin:$GRAYLOG_PASSWORD" \
        -H 'X-Requested-By: security-monitoring-setup' \
        --cacert .tls/ca.crt https://127.0.0.1:9447/api/system/lbstatus >/dev/null 2>&1
}

retry 30 2 auth_ready || fail "Auth Service не готов"
container image prune -a -f >/dev/null
compose restart graylog >/dev/null
retry 60 3 graylog_ready || fail "Graylog не готов"
GRAYLOG_PASSWORD="$GRAYLOG_PASSWORD" python3 scripts/graylog_setup.py >/dev/null

curl --cacert .tls/ca.crt -fsS https://localhost:8443/api/health >/dev/null || \
    fail "WAF/API не готовы"
pass "стенд запущен: https://localhost:8443/"
