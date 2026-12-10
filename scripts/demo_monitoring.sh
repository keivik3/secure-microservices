#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
set -a
. ./.env
set +a

command -v curl >/dev/null 2>&1 || fail "curl не найден"
APP_NETWORK="${APP_NETWORK:-${COMPOSE_PROJECT_NAME}_app-net}"
GRPCURL_IMAGE="${GRPCURL_IMAGE:-docker.io/fullstorydev/grpcurl:latest}"

echo "=== 1. Генерация метрик приложения ==="
compose exec -T api-gateway python -c '
import urllib.request
urllib.request.urlopen("http://127.0.0.1:8000/api/health", timeout=5).read()
' >/dev/null
container run --rm --network "$APP_NETWORK" -v "$PWD/.tls:/tls:ro" "$GRPCURL_IMAGE" \
    -cacert /tls/ca.crt -cert /tls/client.crt -key /tls/client.key \
    -d '{"page":1,"page_size":1}' \
    central-server:50051 repair.RepairService/ListTickets >/dev/null
pass "REST и gRPC запрос выполнены"

echo "=== 2. Prometheus targets ==="
attempt=1
while [ "$attempt" -le 30 ]; do
    if compose exec -T api-gateway python -c '
import json
import urllib.request

payload = json.load(urllib.request.urlopen(
    "http://prometheus:9090/api/v1/targets?state=active", timeout=5
))
targets = payload["data"]["activeTargets"]
expected = {
    "api-gateway", "auth-service", "central-server", "haproxy", "keycloak", "linux",
    "grafana", "nginx", "notification-service", "postgresql", "prometheus", "rabbitmq",
    "redis", "repair-service", "user-service", "waf",
}
states = {target["labels"]["job"]: target["health"] for target in targets}
missing = expected - states.keys()
down = {job: states[job] for job in expected & states.keys() if states[job] != "up"}
gateway_targets = [target for target in targets if target["labels"]["job"] == "api-gateway"]
gateway_down = [
    target["labels"]["instance"] for target in gateway_targets if target["health"] != "up"
]
if missing or down or len(gateway_targets) != 2 or gateway_down:
    raise SystemExit(
        f"missing={sorted(missing)} down={down} "
        f"api_gateway_targets={len(gateway_targets)} api_gateway_down={gateway_down}"
    )
print("UP: " + ", ".join(sorted(expected)))
'; then
        break
    fi
    [ "$attempt" -lt 30 ] || fail "не все targets Prometheus перешли в UP"
    sleep 2
    attempt=$((attempt + 1))
done
pass "16 jobs и обе реплики API Gateway доступны"

echo "=== 3. Собственные метрики ==="
attempt=1
while [ "$attempt" -le 15 ]; do
    if compose exec -T api-gateway python -c '
import json
import urllib.parse
import urllib.request

metrics = {
    "api_gateway_http_requests_total",
    "central_grpc_requests_total",
    "repair_grpc_requests_total",
    "notification_broker_connected",
}
for metric in sorted(metrics):
    url = "http://prometheus:9090/api/v1/query?" + urllib.parse.urlencode({"query": metric})
    result = json.load(urllib.request.urlopen(url, timeout=5))["data"]["result"]
    if not result:
        raise SystemExit(f"нет серии {metric}")
    print(metric)
'; then
        break
    fi
    [ "$attempt" -lt 15 ] || fail "собственные метрики не найдены"
    sleep 2
    attempt=$((attempt + 1))
done
pass "метрики API Gateway, Central, Repair и Notification Service собираются"

echo "=== 4. Grafana provisioning ==="
attempt=1
while [ "$attempt" -le 30 ]; do
    if curl --cacert .tls/ca.crt -fsS https://127.0.0.1:9443/api/health >/dev/null 2>&1; then
        break
    fi
    [ "$attempt" -lt 30 ] || fail "Grafana не готова"
    sleep 2
    attempt=$((attempt + 1))
done
dashboards="$(curl --cacert .tls/ca.crt -fsS -u "admin:$GRAFANA_ADMIN_PASSWORD" https://127.0.0.1:9443/api/search)"
printf '%s' "$dashboards" | grep -q 'rail-repair-app' || fail "нет дашборда приложения"
printf '%s' "$dashboards" | grep -q 'rail-repair-infra' || fail "нет дашборда инфраструктуры"
pass "источник данных и два дашборда загружены"

echo
echo "Итог: технический мониторинг работает"
echo "Prometheus: https://127.0.0.1:9444/"
echo "Grafana:    https://127.0.0.1:9443/ (user: admin, password: из .env)"
