#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
export COMPOSE_PROFILES=load-test

echo "=== 1. Две реплики API Gateway и HAProxy ==="
compose up -d api-gateway api-gateway-2 haproxy >/dev/null
for service in api-gateway api-gateway-2 haproxy; do
    [ -n "$(service_container_id "$service")" ] || fail "$service не запущен"
done
pass "api-gateway, api-gateway-2 и haproxy запущены"

echo "=== 2. Нагрузочный тест k6: 20 запросов/с, 10 секунд ==="
compose run --rm load-test

echo
echo "Итог: HAProxy распределил нагрузку между двумя репликами, пороги k6 пройдены"
