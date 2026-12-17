#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
sh scripts/init_env.sh
sh scripts/init_tls.sh
set -a
. ./.env
set +a

command -v curl >/dev/null 2>&1 || fail "curl не найден"
command -v python3 >/dev/null 2>&1 || fail "python3 не найден"

if [ "$CONTAINER_ENGINE" = podman ] && [ -z "${CONTAINER_SOCKET:-}" ]; then
    CONTAINER_SOCKET="$(container info --format '{{.Host.RemoteSocket.Path}}')"
    CONTAINER_SOCKET="${CONTAINER_SOCKET#unix://}"
    export CONTAINER_SOCKET
fi
COMPOSE_PROFILES=security-monitoring
export COMPOSE_PROFILES

echo "=== 1. Запуск Graylog и сборщика логов ==="
security_services="security-mongodb security-opensearch graylog security-alert-receiver security-log-agent security-probe security-management-gateway"
recreate_security=0
for service in security-opensearch graylog; do
    container_id="$(service_container_id "$service")"
    [ -n "$container_id" ] || continue
    oom_killed="$(container inspect "$container_id" --format '{{.State.OOMKilled}}')"
    [ "$oom_killed" = true ] && recreate_security=1
done
if [ "$recreate_security" -eq 1 ]; then
    echo "Обнаружен прошлый OOMKill; пересоздаём контейнеры мониторинга ИБ"
    remove_services security-log-agent security-management-gateway graylog \
        security-opensearch security-mongodb security-alert-receiver
fi
running_services="$(container ps \
    --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
    --format '{{.Label "com.docker.compose.service"}}')"
all_running=1
for service in $security_services; do
    if ! printf '%s\n' "$running_services" | grep -Fxq "$service"; then
        all_running=0
        break
    fi
done
if [ "$all_running" -eq 0 ]; then
    compose up --build -d $security_services >/dev/null
fi

graylog_ready() {
    curl --max-time 3 -fsS -u "admin:$GRAYLOG_PASSWORD" \
        -H 'X-Requested-By: security-monitoring-demo' \
        --cacert .tls/ca.crt https://127.0.0.1:9447/api/system/lbstatus >/dev/null 2>&1
}
retry 60 3 graylog_ready || fail "Graylog не стал готов за 3 минуты"
setup_json="$(GRAYLOG_PASSWORD="$GRAYLOG_PASSWORD" \
    GRAYLOG_URL=https://127.0.0.1:9447/api GRAYLOG_CA_FILE=.tls/ca.crt \
    python3 scripts/graylog_setup.py)"
alert_id="$(printf '%s' "$setup_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["alert_definition_id"])')"
warning_id="$(printf '%s' "$setup_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["warning_definition_id"])')"
pass "Graylog готов, GELF input и два правила настроены"

wait_event_processor() {
    event_definition_id="$1"
    retry 120 2 event_processor_ready || \
        fail "обработчик событий $event_definition_id не догнал текущее время"
}

event_processor_ready() {
    compose exec -T security-mongodb mongosh graylog --quiet --eval "
const state = db.event_processor_state.findOne({event_definition_id: '$event_definition_id'});
if (!state || !state.max_processed_timestamp) quit(1);
const lag = Date.now() - state.max_processed_timestamp.getTime();
quit(lag >= 0 && lag <= 20000 ? 0 : 1);
" >/dev/null 2>&1
}

vector_ready() {
    compose logs security-log-agent 2>&1 | grep -q 'Vector has started'
}

restart_vector() {
    compose restart security-log-agent >/dev/null
    retry 20 1 vector_ready || fail "Vector не перезапустился"
}

echo "=== 2. Экспорт логов всех компонент ==="
sleep 5
agent_logs="$(compose logs security-log-agent 2>&1)"
running="$(container ps \
    --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
    --format '{{.ID}} {{.Names}}')"
missing=""
while read -r container_id container_name; do
    [ -n "$container_id" ] || continue
    case "$container_name" in
        *security-log-agent*) continue ;;
    esac
    if ! printf '%s\n' "$agent_logs" | grep -Fq "$container_id"; then
        missing="$missing $container_name"
    fi
done <<EOF
$running
EOF
[ -z "$missing" ] || fail "Vector не подключился к контейнерам: $missing"
pass "Vector читает stdout/stderr всех запущенных контейнеров проекта"

security_components_ready() {
    compose exec -T api-gateway python -c '
import json
import urllib.parse
import urllib.request

expected = {"graylog", "mongodb", "opensearch", "vector"}
url = "http://prometheus:9090/api/v1/query?" + urllib.parse.urlencode({
    "query": "security_component_up == 1",
})
result = json.load(urllib.request.urlopen(url, timeout=5))["data"]["result"]
available = {item["metric"]["component"] for item in result}
raise SystemExit(expected - available != set())
'
}
retry 15 2 security_components_ready >/dev/null 2>&1 || fail "не все компоненты безопасности доступны в Prometheus"
pass "Prometheus видит Graylog, MongoDB, OpenSearch и Vector"

wait_event_processor "$warning_id"
wait_event_processor "$alert_id"
pass "обработчики событий Graylog готовы"

authentication_ready() {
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
retry 30 2 authentication_ready || fail "путь API Gateway -> Auth Service -> Keycloak не готов"
pass "аутентификация готова к проверке warning"

echo "=== 3. Warning: три неуспешных входа за 30 секунд ==="
restart_vector
for _attempt in 1 2 3; do
    compose exec -T api-gateway python -c '
import json
import urllib.error
import urllib.request

request = urllib.request.Request(
    "http://127.0.0.1:8000/api/auth/login",
    data=json.dumps({"username": "admin", "password": "definitely-wrong"}).encode(),
    headers={"Content-Type": "application/json"},
)
try:
    urllib.request.urlopen(request, timeout=10)
except urllib.error.HTTPError:
    pass
' >/dev/null 2>&1 || true
done

graylog_event_exists() {
    definition_id="$1"
    range="$2"
    events="$(curl --max-time 10 -fsS -u "admin:$GRAYLOG_PASSWORD" \
        -H 'X-Requested-By: security-monitoring-demo' \
        -H 'Content-Type: application/json' \
        --cacert .tls/ca.crt -X POST https://127.0.0.1:9447/api/events/search \
        --data "{\"query\":\"\",\"timerange\":{\"type\":\"relative\",\"range\":$range},\"page\":1,\"per_page\":100,\"sort_by\":\"timestamp\",\"sort_direction\":\"desc\"}")"
    printf '%s' "$events" | python3 -c '
import json
import sys

definition_id = sys.argv[1]
events = json.load(sys.stdin)["events"]
raise SystemExit(not any(item["event"]["event_definition_id"] == definition_id for item in events))
' "$definition_id"
}
retry 20 3 graylog_event_exists "$warning_id" 120 || fail "warning о повторных ошибках входа не создан"
pass "Graylog создал warning с priority=3"

echo "=== 4. Alert: недоступность второй реплики ==="
notification_count() {
    curl --max-time 5 --cacert .tls/ca.crt -fsS https://127.0.0.1:9448/notifications | \
        python3 -c 'import json,sys; print(json.load(sys.stdin)["count"])'
}
before="$(notification_count)"
gateway_stopped=0
restore_gateway() {
    if [ "$gateway_stopped" -eq 1 ]; then
        compose start api-gateway-2 >/dev/null 2>&1 || true
    fi
}
trap restore_gateway EXIT INT TERM
restart_vector
compose stop api-gateway-2 >/dev/null
gateway_stopped=1

new_notification_received() {
    after="$(notification_count)"
    [ "$after" -gt "$before" ]
}
retry 30 3 new_notification_received || fail "alert не доставлен в HTTP receiver за 90 секунд"
restore_gateway

gateway_id="$(service_container_id api-gateway-2)"
gateway_healthy() {
    health="$(container inspect "$gateway_id" --format '{{.State.Health.Status}}')"
    [ "$health" = healthy ]
}
retry 30 2 gateway_healthy || fail "api-gateway-2 не восстановилась: $health"
gateway_stopped=0
trap - EXIT INT TERM

graylog_event_exists "$alert_id" 180 || fail "событие alert не найдено в Graylog"
pass "Graylog создал alert с priority=5, отправил HTTP-уведомление и восстановил реплику"

echo "=== 5. Стабильность стека ==="
for service in security-opensearch graylog; do
    container_id="$(service_container_id "$service")"
    [ -n "$container_id" ] || fail "контейнер $service не найден"
    state="$(container inspect "$container_id" --format '{{.State.Status}} {{.State.OOMKilled}}')"
    [ "$state" = "running false" ] || fail "$service: $state"
done
pass "Graylog и OpenSearch работают без OOMKill"

echo
echo "Итог: мониторинг ИБ работает"
echo "Graylog: https://127.0.0.1:9447/ (user: admin, password: из .env)"
echo "Уведомления: https://127.0.0.1:9448/notifications"
