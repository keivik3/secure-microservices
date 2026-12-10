#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

env_file="${ENV_FILE:-.env}"
command -v openssl >/dev/null 2>&1 || {
    echo "[FAIL] openssl не установлен" >&2
    exit 127
}

if [ -e "$env_file" ]; then
    if ! grep -q '^KEYCLOAK_CLIENT_SECRET=' "$env_file"; then
        umask 077
        printf 'KEYCLOAK_CLIENT_SECRET=%s\n' "$(openssl rand -hex 24)" >> "$env_file"
        echo "Добавлен секрет клиента Keycloak в локальный $env_file"
    fi
    if ! grep -q '^GRAFANA_ADMIN_PASSWORD=' "$env_file"; then
        umask 077
        printf 'GRAFANA_ADMIN_PASSWORD=%s\n' "$(openssl rand -hex 24)" >> "$env_file"
        echo "Добавлен пароль Grafana в локальный $env_file"
    fi
    if ! grep -q '^REDIS_PASSWORD=' "$env_file"; then
        umask 077
        printf 'REDIS_PASSWORD=%s\n' "$(openssl rand -hex 24)" >> "$env_file"
        echo "Добавлен пароль Redis в локальный $env_file"
    fi
    if ! grep -q '^GRAYLOG_PASSWORD=' "$env_file"; then
        umask 077
        printf 'GRAYLOG_PASSWORD=%s\n' "$(openssl rand -hex 16)" >> "$env_file"
        echo "Добавлен пароль Graylog в локальный $env_file"
    fi
    graylog_password="$(sed -n 's/^GRAYLOG_PASSWORD=//p' "$env_file")"
    if ! grep -q '^GRAYLOG_PASSWORD_SECRET=' "$env_file"; then
        umask 077
        printf 'GRAYLOG_PASSWORD_SECRET=%s\n' "$(openssl rand -hex 48)" >> "$env_file"
        echo "Добавлен password secret Graylog в локальный $env_file"
    fi
    if ! grep -q '^GRAYLOG_ROOT_PASSWORD_SHA2=' "$env_file"; then
        umask 077
        printf 'GRAYLOG_ROOT_PASSWORD_SHA2=%s\n' \
            "$(printf '%s' "$graylog_password" | openssl dgst -sha256 | awk '{print $NF}')" >> "$env_file"
        echo "Добавлен хэш пароля Graylog в локальный $env_file"
    fi
    if ! grep -q '^OPENSEARCH_INITIAL_ADMIN_PASSWORD=' "$env_file"; then
        umask 077
        printf 'OPENSEARCH_INITIAL_ADMIN_PASSWORD=OpenSearch!1%s\n' \
            "$(openssl rand -hex 12)" >> "$env_file"
        echo "Добавлен пароль OpenSearch в локальный $env_file"
    fi
    exit 0
fi

umask 077
tmp_file="${env_file}.tmp.$$"
cleanup() {
    rm -f -- "$tmp_file"
}
trap cleanup EXIT INT TERM

graylog_password="$(openssl rand -hex 16)"
graylog_password_hash="$(printf '%s' "$graylog_password" | openssl dgst -sha256 | awk '{print $NF}')"

cat > "$tmp_file" <<EOF
KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -hex 24)
KEYCLOAK_CLIENT_SECRET=$(openssl rand -hex 24)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
POSTGRES_REPLICATION_PASSWORD=$(openssl rand -hex 24)
RABBITMQ_PASSWORD=$(openssl rand -hex 24)
RABBITMQ_ERLANG_COOKIE=$(openssl rand -hex 32)
REDIS_PASSWORD=$(openssl rand -hex 24)
GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 24)
GRAYLOG_PASSWORD=$graylog_password
GRAYLOG_PASSWORD_SECRET=$(openssl rand -hex 48)
GRAYLOG_ROOT_PASSWORD_SHA2=$graylog_password_hash
OPENSEARCH_INITIAL_ADMIN_PASSWORD=OpenSearch!1$(openssl rand -hex 12)
EOF
mv -- "$tmp_file" "$env_file"
trap - EXIT INT TERM
echo "Создан локальный $env_file"
