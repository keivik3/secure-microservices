#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
CONTAINER_ENGINE="${1:-${CONTAINER_ENGINE:-podman}}"
export CONTAINER_ENGINE
sh scripts/init_env.sh
sh scripts/init_tls.sh
. scripts/lib/runtime.sh
set -a
. ./.env
set +a

update_postgres_password() {
    printf '%s\n' "ALTER ROLE app WITH PASSWORD :'db_password';" | \
        compose exec -T postgres psql -v ON_ERROR_STOP=1 -U app -d rail_repair \
            --set=db_password="$POSTGRES_PASSWORD" >/dev/null 2>&1
}

sync_existing_postgres_password() {
    postgres_id="$(service_container_id postgres)"
    [ -n "$postgres_id" ] || return 0
    container start "$postgres_id" >/dev/null
    retry 30 1 update_postgres_password || fail "не удалось обновить локальный пароль PostgreSQL"
}

repair_ready() {
    compose exec -T repair-service python -c \
        'import socket; s = socket.create_connection(("127.0.0.1", 50054), 2); s.close()' \
        >/dev/null 2>&1
}

api_ready() {
    compose exec -T api-gateway python -c \
        'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8000/api/health", timeout=2)' \
        >/dev/null 2>&1
}

frontend_ready() {
    compose exec -T frontend wget -q --spider http://127.0.0.1:8080/
}

waf_ready() {
    curl --cacert .tls/ca.crt -fsS https://localhost:8443/ >/dev/null 2>&1
}

wait_service() {
    service="$1"
    message="$2"
    probe="$3"
    retry 60 1 "$probe" && return
    compose logs "$service" >&2 || true
    fail "$message"
}

sync_grafana_password() {
    compose exec -T grafana grafana cli admin reset-admin-password \
        "$GRAFANA_ADMIN_PASSWORD" >/dev/null
}

stop_security_profile() {
    for service in security-log-agent security-management-gateway graylog \
        security-opensearch security-mongodb security-alert-receiver; do
        container_id="$(service_container_id "$service")"
        [ -n "$container_id" ] || continue
        running="$(container inspect "$container_id" --format '{{.State.Running}}')"
        [ "$running" = true ] || continue
        container stop "$container_id" >/dev/null
    done
}

echo "=== Этап 1/10. Назначение проекта ==="
echo "Rail Repair: регистрация и обработка заявок на ремонт железной дороги"
pass "назначение проекта описано"

echo "=== Этап 2/10. Микросервисы и развёртывание ==="
sync_existing_postgres_password
if [ "${SKIP_BUILD:-0}" = "1" ]; then
    compose up -d
else
    compose up --build -d
fi
wait_service repair-service "repair-service не готов принимать gRPC-запросы" repair_ready
wait_service api-gateway "API Gateway не готов" api_ready
wait_service frontend "frontend не готов" frontend_ready
wait_service waf "WAF не готов" waf_ready
sync_grafana_password
sh scripts/keycloak-setup.sh
compose ps
pass "микросервисы собраны и запущены"

echo "=== Этап 3/10. PostgreSQL, Redis и RabbitMQ ==="
sh scripts/demo_product.sh

echo "=== Этап 4/10. Сегментация сетей и firewall ==="
sh scripts/check_network.sh
sh scripts/demo_network_failure.sh

echo "=== Этап 5/10. Надёжность ==="
sh scripts/demo_backup_restore.sh
stop_security_profile
sh scripts/demo_ha.sh

echo "=== Этап 6/10. Балансировка и нагрузка ==="
sh scripts/demo_load_balancing.sh

echo "=== Этап 7/10. RBAC, ACL и TLS ==="
sh scripts/demo_rbac.sh
sh scripts/demo_acl.sh
sh scripts/demo_tls.sh

echo "=== Этап 8/10. WAF ==="
sh scripts/demo_waf.sh

echo "=== Этап 9/10. Prometheus и Grafana ==="
sh scripts/demo_monitoring.sh

echo "=== Этап 10/10. Graylog, warning и alert ==="
sh scripts/demo_security_monitoring.sh

echo "=== Итог ==="
pass "все 10 этапов методички прошли успешно"
