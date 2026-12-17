#!/bin/sh
set -e
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

pass=0
fail=0

check() {
    expected="$1"
    source="$2"
    target="$3"
    port="$4"
    reason="$5"
    if compose exec -T "$source" sh -c '
        host=$1
        port=$2
        if command -v python >/dev/null 2>&1; then
            exec python -c "import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), 2)" "$host" "$port"
        fi
        exec nc -z -w 2 "$host" "$port"
    ' sh "$target" "$port" >/dev/null 2>&1
    then
        result="доступен"
        actual=ok
    else
        result="недоступен"
        actual=deny
    fi
    if [ "$expected" = "$actual" ]; then
        mark=PASS
        pass=$((pass + 1))
    else
        mark=FAIL
        fail=$((fail + 1))
    fi
    echo "[$mark] $source -> $target:$port: $result ($reason)"
}

echo "=== Явные разрешения (одна сеть) ==="
check ok   waf                   frontend    8080  "WAF проксирует трафик в frontend"
check ok   frontend              haproxy     8000  "frontend передаёт API-запросы в HAProxy"
check ok   haproxy               api-gateway 8000  "HAProxy видит первую реплику"
check ok   haproxy               api-gateway-2 8000 "HAProxy видит вторую реплику"
check ok   api-gateway           repair-service 50054 "gateway в app-net, repair-service доступен"
check ok   repair-service        postgres   5432 "repair-service в data-net, БД доступна"
check ok   repair-service        redis      6379 "repair-service в data-net, кэш доступен"
check ok   repair-service        rabbitmq   5671 "repair-service в data-net, TLS брокера доступен"
check ok   notification-service  rabbitmq   5671 "консьюмер в data-net, TLS брокера доступен"

echo "=== Явные запреты (разные сети) ==="
check deny waf                   postgres   5432 "WAF НЕ в data-net — БД недоступна"
check deny frontend              postgres   5432 "frontend НЕ в data-net — БД недоступна"
check deny haproxy               postgres   5432 "HAProxy НЕ в data-net — БД недоступна"
check deny api-gateway           postgres   5432 "gateway НЕ в data-net — БД недоступна"
check deny api-gateway           rabbitmq   5671 "gateway НЕ в data-net — брокер недоступен"
check deny notification-service  keycloak   8080 "notification-service НЕ в app-net — Keycloak недоступен"
check ok   prometheus            notification-service 8011 "Prometheus забирает метрики по monitoring-net"
check deny postgres              keycloak   8080 "БД НЕ в app-net — Keycloak недоступен"

echo
echo "Итог: $pass успешно, $fail ошибок"
[ "$fail" -eq 0 ]
