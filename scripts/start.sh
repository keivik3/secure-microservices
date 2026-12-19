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

compose up -d --build >/tmp/rail-repair-start.log 2>&1 || {
    cat /tmp/rail-repair-start.log >&2
    fail "не удалось собрать и запустить стенд"
}
sh scripts/keycloak-setup.sh

auth_ready() {
    compose exec -T user-service python -c '
import grpc
from services.common.grpc_tls import secure_channel
grpc.channel_ready_future(secure_channel("auth-service:8081")).result(timeout=3)
' >/dev/null 2>&1
}

graylog_ready() {
    curl --max-time 3 -fsS -u "admin:$GRAYLOG_PASSWORD" \
        -H 'X-Requested-By: security-monitoring-setup' \
        --cacert .tls/ca.crt https://127.0.0.1:9447/api/system/lbstatus >/dev/null 2>&1
}

retry 30 2 auth_ready || fail "Auth Service не готов"
retry 10 3 graylog_ready || {
    container image prune -a -f >/dev/null
    if [ "$CONTAINER_ENGINE" = podman ]; then
        container image prune -a -f --build-cache >/dev/null
    else
        container builder prune -a -f >/dev/null
    fi
    compose restart graylog >/dev/null
    retry 60 3 graylog_ready || {
        compose logs graylog >&2 || true
        fail "Graylog не готов"
    }
}
GRAYLOG_PASSWORD="$GRAYLOG_PASSWORD" python3 scripts/graylog_setup.py >/dev/null

curl --cacert .tls/ca.crt -fsS https://localhost:8443/api/health >/dev/null || \
    fail "WAF/API не готовы"
pass "стенд запущен: https://localhost:8443/"
