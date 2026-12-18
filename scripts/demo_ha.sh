#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

postgres_failed=0
rabbit_stopped=""

start_service() {
    service="$1"
    id="$(service_container_id "$service")"
    [ -n "$id" ] || return 1
    container start "$id" >/dev/null 2>&1 || true
    [ "$(container inspect -f '{{.State.Running}}' "$id" 2>/dev/null || true)" = true ]
}

stop_service() {
    id="$(service_container_id "$1")"
    [ -n "$id" ] || return 1
    container stop "$id" >/dev/null 2>&1 || true
    [ "$(container inspect -f '{{.State.Running}}' "$id" 2>/dev/null || true)" = false ]
}

restore_architecture() {
    if [ -n "$rabbit_stopped" ]; then
        retry 10 2 start_service "$rabbit_stopped" || true
        rabbit_stopped=""
    fi
    [ "$postgres_failed" = 1 ] || return 0
    echo "Восстанавливаем исходную primary/standby-схему..."
    retry 10 2 stop_service postgres-standby || return 1
    retry 10 2 start_service postgres || return 1
    retry 10 2 start_service postgres-standby || return 1
    retry 120 1 postgres_value postgres-standby 'SELECT pg_is_in_recovery()' t || {
        echo "Новый standby не перешёл в recovery" >&2
        return 1
    }
    repair_id="$(service_container_id repair-service)"
    [ -z "$repair_id" ] || container restart "$repair_id" >/dev/null
    postgres_failed=0
    pass "исходная primary/standby-схема восстановлена"
}

cleanup() {
    restore_architecture || {
        sleep 2
        restore_architecture
    } || {
        sleep 2
        restore_architecture
    }
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

postgres_value() {
    service="$1"
    sql="$2"
    expected="$3"
    id="$(service_container_id "$service")"
    [ -n "$id" ] || return 1
    value="$(container exec "$id" psql -U app -d rail_repair -Atqc "$sql" 2>/dev/null || true)"
    [ "$value" = "$expected" ]
}

create_ticket() {
    marker="$1"
    compose exec -T api-gateway python -c '
import sys
from main import client, pb
r = client.CreateTicket(pb.CreateTicketRequest(
    track_section=sys.argv[1], defect_type=pb.RAIL,
    description="Проверка отказоустойчивости", priority=pb.CRITICAL,
    reporter="ha_demo",
), timeout=10)
print(r.ticket.id)
' "$marker"
}

cluster_ready() {
    id="$(service_container_id rabbitmq)"
    [ -n "$id" ] || return 1
    status="$(container exec "$id" rabbitmqctl cluster_status 2>/dev/null || true)"
    printf '%s\n' "$status" | grep -q 'rabbit@rabbitmq' &&
        printf '%s\n' "$status" | grep -q 'rabbit@rabbitmq-2' &&
        printf '%s\n' "$status" | grep -q 'rabbit@rabbitmq-3'
}

echo "=== PostgreSQL: приложение переключается на standby ==="
retry 30 1 postgres_value postgres 'SELECT sync_state FROM pg_stat_replication WHERE application_name = '\''standby'\''' sync ||
    fail "PostgreSQL standby не синхронизирован"
before="HA-BEFORE-$(date +%s)"
before_id="$(create_ticket "$before")"
retry 20 1 postgres_value postgres-standby "SELECT COUNT(*) FROM tickets WHERE id = $before_id" 1 ||
    fail "заявка не реплицировалась на standby"
pass "приложение записало заявку, standby получил её синхронно"

container kill "$(service_container_id postgres)" >/dev/null
postgres_failed=1
retry 60 1 postgres_value postgres-standby 'SELECT pg_is_in_recovery()' f ||
    fail "standby не стал primary"

after="HA-AFTER-$(date +%s)"
after_id=""
create_after_failover() {
    after_id="$(create_ticket "$after" 2>/dev/null || true)"
    [ -n "$after_id" ]
}
retry 30 1 create_after_failover || fail "приложение не подключилось к новому primary"
postgres_value postgres-standby "SELECT COUNT(*) FROM tickets WHERE id = $after_id" 1 ||
    fail "заявка не записана после переключения"
pass "primary остановлен, приложение продолжило запись через standby"

echo "=== RabbitMQ: приложение переключается на другой узел ==="
retry 60 1 cluster_ready || fail "кластер RabbitMQ не готов"
leader="$(container exec "$(service_container_id rabbitmq)" rabbitmqctl list_queues name leader --no-table-headers |
    awk '$1 == "notifications" {sub("rabbit@", "", $2); print $2}')"
case "$leader" in
    rabbitmq|rabbitmq-2|rabbitmq-3) ;;
    *) fail "не найден leader quorum queue notifications" ;;
esac
compose stop "$leader" >/dev/null
rabbit_stopped="$leader"

rabbit_marker="HA-RABBIT-$(date +%s)"
rabbit_id=""
create_after_rabbit_failure() {
    rabbit_id="$(create_ticket "$rabbit_marker" 2>/dev/null || true)"
    [ -n "$rabbit_id" ]
}
retry 30 1 create_after_rabbit_failure || fail "приложение не создало заявку после отказа RabbitMQ"
event_received() {
    compose logs notification-service 2>&1 | grep -q "заявка №$rabbit_id"
}
retry 30 1 event_received || fail "уведомление не прошло через оставшиеся узлы RabbitMQ"
pass "leader $leader остановлен, quorum queue доставила новое событие"

retry 10 2 start_service "$leader"
rabbit_stopped=""
cleanup
trap - EXIT INT TERM
echo
echo "Итог: основное приложение использует PostgreSQL standby и RabbitMQ cluster"
