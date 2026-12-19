#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

CONTAINER_ENGINE="${1:-docker}"
COMPOSE_PROFILES=security-monitoring
export CONTAINER_ENGINE COMPOSE_PROFILES

. scripts/lib/runtime.sh

podman_ready() {
    podman info >/dev/null 2>&1 &&
        podman machine ssh -- test -r "$PWD" >/dev/null 2>&1 &&
        sleep 2 &&
        podman info >/dev/null 2>&1
}

if [ "$CONTAINER_ENGINE" = podman ] && ! podman info >/dev/null 2>&1; then
    state="$(podman machine inspect --format '{{.State}}' 2>/dev/null || true)"
    if [ "$state" = stopped ]; then
        echo "Запускаю Podman VM..."
        podman machine start || fail "Podman VM не запустилась"
    elif [ "$state" = running ]; then
        echo "Ожидаю Podman VM..."
    else
        fail "Podman VM не найдена. Выполните: podman machine init"
    fi
    retry 30 2 podman_ready || fail "Podman VM или каталог проекта недоступны"
fi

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
