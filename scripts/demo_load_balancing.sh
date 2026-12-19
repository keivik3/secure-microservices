#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
export COMPOSE_PROFILES=load-test

balancer_ready() {
    compose exec -T api-gateway python -c '
import urllib.request
backends = set()
for _ in range(4):
    response = urllib.request.urlopen("http://haproxy:8000/api/health", timeout=2)
    assert response.status == 200
    backends.add(response.headers["X-Backend-Server"])
assert backends == {"api-gateway-1", "api-gateway-2"}, backends
' >/dev/null 2>&1
}

echo "=== 1. Две реплики API Gateway и HAProxy ==="
compose up -d api-gateway api-gateway-2 haproxy >/dev/null
for service in api-gateway api-gateway-2 haproxy; do
    [ -n "$(service_container_id "$service")" ] || fail "$service не запущен"
done
retry 30 1 balancer_ready || fail "HAProxy не видит обе реплики API Gateway"
pass "HAProxy распределяет запросы между api-gateway и api-gateway-2"

echo "=== 2. Нагрузочный тест k6: 20 запросов/с, 10 секунд ==="
compose run --rm --no-deps load-test

echo
echo "Итог: HAProxy распределил нагрузку между двумя репликами, пороги k6 пройдены"
