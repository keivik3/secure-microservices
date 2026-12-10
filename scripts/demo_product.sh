#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

GRPCURL_IMAGE="${GRPCURL_IMAGE:-docker.io/fullstorydev/grpcurl:latest}"
ticket_id=""

. scripts/lib/runtime.sh
set -a
. ./.env
set +a
APP_NETWORK="${APP_NETWORK:-${COMPOSE_PROJECT_NAME}_app-net}"
gateway_token=""

redis_cli() {
    compose exec -T -e REDISCLI_AUTH="$REDIS_PASSWORD" redis redis-cli "$@"
}

grpc() {
    container run --rm --network "$APP_NETWORK" -v "$PWD/.tls:/tls:ro" "$GRPCURL_IMAGE" \
        -cacert /tls/ca.crt -cert /tls/client.crt -key /tls/client.key "$@"
}

gateway() {
    printf '%s' "$gateway_token" | compose exec -T api-gateway python -c '
import sys
import urllib.request
request = urllib.request.Request("http://127.0.0.1:8000" + sys.argv[1])
request.add_header("Authorization", "Bearer " + sys.stdin.read().strip())
response = urllib.request.urlopen(request, timeout=25)
print(f"{response.status}|{response.read().decode()}")
' "$1"
}

cleanup() {
    if [ -n "$ticket_id" ]; then
        grpc -d "{\"id\":$ticket_id}" repair-service:50054 repair.RepairService/DeleteTicket >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT INT TERM

echo "=== 1. gRPC service discovery ==="
services=""
attempt=1
while [ "$attempt" -le 30 ]; do
    services="$(grpc repair-service:50054 list 2>/dev/null || true)"
    if printf '%s\n' "$services" | grep -q '^repair.RepairService$'; then
        break
    fi
    sleep 1
    attempt=$((attempt + 1))
done
printf '%s\n' "$services"
printf '%s\n' "$services" | grep -q '^repair.RepairService$' || fail "RepairService не найден"
pass "RepairService доступен"

echo "=== 2. CreateTicket ==="
stamp="$(date +%Y%m%d_%H%M%S)"
created="$(grpc -d "{\"track_section\":\"DEMO-$stamp\",\"defect_type\":\"RAIL\",\"description\":\"Демонстрация продуктового сценария\",\"priority\":\"CRITICAL\",\"reporter\":\"defense_demo\"}" repair-service:50054 repair.RepairService/CreateTicket)"
printf '%s\n' "$created"
ticket_id="$(printf '%s\n' "$created" | sed -n 's/.*"id": *"\([0-9][0-9]*\)".*/\1/p' | sed -n '1p')"
[ -n "$ticket_id" ] || fail "не удалось получить id заявки"
pass "создана заявка id=$ticket_id"

echo "=== 3. PostgreSQL ==="
db_count="$(compose exec -T postgres psql -U app -d rail_repair -Atqc "SELECT COUNT(*) FROM tickets WHERE id = $ticket_id")"
[ "$db_count" = "1" ] || fail "заявка не найдена в PostgreSQL"
compose exec -T postgres psql -U app -d rail_repair -c \
    "SELECT id, track_section, priority, status FROM tickets WHERE id = $ticket_id;"
pass "INSERT и SELECT в PostgreSQL работают"

echo "=== 4. Пункт 3.2: SQL schema file and applied schema ==="
schema_file="services/repair_service/schema.sql"
[ -f "$schema_file" ] || fail "не найден SQL-файл схемы: $schema_file"
echo "SQL-файл, создающий таблицу и индексы: $schema_file"
sed -n '1,120p' "$schema_file"
column_count="$(compose exec -T postgres psql -U app -d rail_repair -Atqc \
    "SELECT COUNT(*) FROM information_schema.columns WHERE table_schema = 'public' AND table_name = 'tickets'")"
[ "$column_count" -ge 12 ] || fail "схема из SQL-файла не применена: найдено столбцов $column_count"
compose exec -T postgres psql -U app -d rail_repair -c '\d tickets'
pass "SQL-файл существует, таблица tickets создана, схема применена"

echo "=== 5. Redis cache-aside ==="
generation_key="rail-repair:v2:ticket-card-page:generation"
generation="$(redis_cli GET "$generation_key")"
generation="${generation:-0}"
card_query="{\"track_section\":\"DEMO-$stamp\",\"page\":1,\"page_size\":20}"
cache_key="$(python3 -c '
import hashlib, json, sys
query = {"status": None, "priority": None, "track_section": sys.argv[2], "page": 1, "page_size": 20}
digest = hashlib.sha256(json.dumps(query, sort_keys=True, ensure_ascii=False, separators=(",", ":")).encode()).hexdigest()[:20]
print(f"rail-repair:v2:ticket-card-page:g{sys.argv[1]}:{digest}")
' "$generation" "DEMO-$stamp")"
redis_cli DEL "$cache_key" >/dev/null
grpc -d "$card_query" repair-service:50054 repair.RepairService/ListTicketCards >/dev/null
cached="$(redis_cli EXISTS "$cache_key")"
[ "$cached" = "1" ] || fail "страница TicketCard не попала в Redis"
redis_cli GET "$cache_key" | python3 -c '
import json, sys
payload = json.load(sys.stdin)
allowed = {"id", "track_section", "defect_type", "description", "priority", "status", "updated_at"}
assert payload["cards"] and set(payload["cards"][0]) == allowed, payload
'
grpc -d "$card_query" repair-service:50054 repair.RepairService/ListTicketCards >/dev/null
pass "кэш содержит только TicketCard и обслуживает повторное чтение страницы"

echo "=== 6. Update and cache invalidation ==="
grpc -d "{\"id\":$ticket_id,\"crew\":\"Демо-бригада\",\"planned_date\":\"2026-11-15\"}" \
    repair-service:50054 repair.RepairService/AssignTicket >/dev/null
generation_after_assign="$(redis_cli GET "$generation_key")"
[ "$generation_after_assign" -gt "$generation" ] || fail "generation не изменилась после AssignTicket"
grpc -d "{\"id\":$ticket_id,\"status\":\"IN_PROGRESS\",\"comment\":\"Демонстрация\"}" \
    repair-service:50054 repair.RepairService/UpdateTicketStatus >/dev/null
generation_after_update="$(redis_cli GET "$generation_key")"
[ "$generation_after_update" -gt "$generation_after_assign" ] || fail "generation не изменилась после update"
status="$(compose exec -T postgres psql -U app -d rail_repair -Atqc "SELECT status FROM tickets WHERE id = $ticket_id")"
[ "$status" = "IN_PROGRESS" ] || fail "UPDATE статуса не сохранился"
pass "UPDATE и инвалидация Redis работают"

echo "=== 7. RabbitMQ consumer ==="
event_found=0
attempt=1
while [ "$attempt" -le 5 ]; do
    logs="$(compose logs notification-service 2>&1 || true)"
    if printf '%s\n' "$logs" | grep -q "заявка №$ticket_id"; then
        event_found=1
        break
    fi
    sleep 1
    attempt=$((attempt + 1))
done
[ "$event_found" = "1" ] || fail "notification-service не получил событие"
printf '%s\n' "$logs" | grep "заявка №$ticket_id" | tail -n 4
pass "RabbitMQ доставил событие consumer-сервису"

echo "=== 8. REST API Gateway ==="
gateway_token="$(printf '%s' "$KEYCLOAK_ADMIN_PASSWORD" | compose exec -T api-gateway python -c '
import json, sys, urllib.request
request = urllib.request.Request(
    "http://127.0.0.1:8000/api/auth/login",
    data=json.dumps({"username": "admin", "password": sys.stdin.read()}).encode(),
    headers={"Content-Type": "application/json"},
)
print(json.load(urllib.request.urlopen(request, timeout=25))["access_token"])
')"
gateway_ticket="$(gateway "/api/tickets/$ticket_id")"
printf '%s\n' "$gateway_ticket"
printf '%s\n' "$gateway_ticket" | grep -q "^200|.*\"id\":\"$ticket_id\"" || \
    fail "API Gateway не получил заявку через gRPC"
gateway_cards="$(gateway "/api/ticket-cards?track_section=DEMO-$stamp")"
printf '%s\n' "$gateway_cards" | grep -q "^200|.*\"id\":\"$ticket_id\"" || \
    fail "API Gateway не получил TicketCard через gRPC"
pass "REST -> gRPC работает для полной заявки и TicketCard"

echo "=== 9. DeleteTicket ==="
grpc -d "{\"id\":$ticket_id}" repair-service:50054 repair.RepairService/DeleteTicket >/dev/null
db_count="$(compose exec -T postgres psql -U app -d rail_repair -Atqc "SELECT COUNT(*) FROM tickets WHERE id = $ticket_id")"
[ "$db_count" = "0" ] || fail "DELETE не удалил заявку из PostgreSQL"
generation_after_delete="$(redis_cli GET "$generation_key")"
[ "$generation_after_delete" -gt "$generation_after_update" ] || fail "generation не изменилась после DELETE"
ticket_id=""
pass "DELETE удалил заявку и инвалидировал страницы TicketCard"

echo
echo "Итог: продуктовый сценарий выполнен успешно"
