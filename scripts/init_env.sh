#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

env_file="${ENV_FILE:-.env}"

command -v openssl >/dev/null 2>&1 || {
    echo "[FAIL] openssl не установлен" >&2
    exit 127
}

random_hex() {
    openssl rand -hex "$1"
}

get_value() {
    sed -n "s/^$1=//p" "$env_file" | tail -n 1
}

ensure_value() {
    name="$1"
    value="$2"
    grep -q "^${name}=" "$env_file" || printf '%s=%s\n' "$name" "$value" >> "$env_file"
}

umask 077
touch "$env_file"
chmod 600 "$env_file"

ensure_value KEYCLOAK_ADMIN_PASSWORD "$(random_hex 24)"
ensure_value KEYCLOAK_CLIENT_SECRET "$(random_hex 24)"
ensure_value POSTGRES_PASSWORD "$(random_hex 24)"
ensure_value POSTGRES_REPLICATION_PASSWORD "$(random_hex 24)"
ensure_value RABBITMQ_PASSWORD "$(random_hex 24)"
ensure_value RABBITMQ_ERLANG_COOKIE "$(random_hex 32)"
ensure_value REDIS_PASSWORD "$(random_hex 24)"
ensure_value GRAFANA_ADMIN_PASSWORD "$(random_hex 24)"
ensure_value GRAYLOG_PASSWORD "$(random_hex 16)"
ensure_value GRAYLOG_PASSWORD_SECRET "$(random_hex 48)"

graylog_password="$(get_value GRAYLOG_PASSWORD)"
graylog_hash="$(printf '%s' "$graylog_password" | openssl dgst -sha256 | awk '{print $NF}')"
ensure_value GRAYLOG_ROOT_PASSWORD_SHA2 "$graylog_hash"
ensure_value OPENSEARCH_INITIAL_ADMIN_PASSWORD "OpenSearch!1$(random_hex 12)"

echo "Переменные окружения готовы: $env_file"
