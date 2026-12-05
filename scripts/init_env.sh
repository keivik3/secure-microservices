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
    exit 0
fi

umask 077
tmp_file="${env_file}.tmp.$$"
cleanup() {
    rm -f -- "$tmp_file"
}
trap cleanup EXIT INT TERM

cat > "$tmp_file" <<EOF
KEYCLOAK_ADMIN_PASSWORD=$(openssl rand -hex 24)
KEYCLOAK_CLIENT_SECRET=$(openssl rand -hex 24)
POSTGRES_PASSWORD=$(openssl rand -hex 24)
POSTGRES_REPLICATION_PASSWORD=$(openssl rand -hex 24)
RABBITMQ_PASSWORD=$(openssl rand -hex 24)
RABBITMQ_ERLANG_COOKIE=$(openssl rand -hex 32)
GRAFANA_ADMIN_PASSWORD=$(openssl rand -hex 24)
EOF
mv -- "$tmp_file" "$env_file"
trap - EXIT INT TERM
echo "Создан локальный $env_file"
