#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

CONTAINER_ENGINE="${1:-docker}"
COMPOSE_PROFILES=security-monitoring
export CONTAINER_ENGINE COMPOSE_PROFILES

. scripts/lib/runtime.sh

sh scripts/init_env.sh
sh scripts/init_tls.sh
compose up -d --build >/tmp/rail-repair-start.log 2>&1 || {
    cat /tmp/rail-repair-start.log >&2
    fail "не удалось собрать и запустить стенд"
}
sh scripts/keycloak-setup.sh
curl --cacert .tls/ca.crt -fsS https://localhost:8443/api/health >/dev/null || \
    fail "WAF/API не готовы"
pass "стенд запущен: https://localhost:8443/"
