#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
set -a
. ./.env
set +a

admin_user="${KEYCLOAK_ADMIN:-admin}"
admin_password="${KEYCLOAK_ADMIN_PASSWORD:?Добавьте KEYCLOAK_ADMIN_PASSWORD в .env}"
client_id="${KEYCLOAK_CLIENT_ID:-my_app}"
client_secret="${KEYCLOAK_CLIENT_SECRET:?Добавьте KEYCLOAK_CLIENT_SECRET в .env}"
realm="${KEYCLOAK_REALM:-master}"

kc() {
    compose exec -T -e HOME=/tmp keycloak /opt/keycloak/bin/kcadm.sh "$@"
}

login() {
    kc config credentials \
        --server http://localhost:8080 \
        --realm master \
        --user "$admin_user" \
        --password "$admin_password" >/dev/null 2>&1
}

ensure_role() {
    kc get "roles/$1" -r "$realm" >/dev/null 2>&1 || \
        kc create roles -r "$realm" -s name="$1" >/dev/null
}

retry 60 1 login || fail "Keycloak не готов"

client_uuid="$(kc get clients -r "$realm" -q clientId="$client_id" \
    --fields id --format csv --noquotes | sed -n '1p')"

if [ -z "$client_uuid" ]; then
    kc create clients -r "$realm" \
        -s clientId="$client_id" \
        -s enabled=true \
        -s secret="$client_secret" \
        -s publicClient=false \
        -s serviceAccountsEnabled=true \
        -s directAccessGrantsEnabled=true \
        -s standardFlowEnabled=false >/dev/null
    client_uuid="$(kc get clients -r "$realm" -q clientId="$client_id" \
        --fields id --format csv --noquotes | sed -n '1p')"
fi

kc update "clients/$client_uuid" -r "$realm" \
    -s secret="$client_secret" \
    -s serviceAccountsEnabled=true \
    -s directAccessGrantsEnabled=true >/dev/null

for role in rail-viewer rail-operator rail-admin; do
    ensure_role "$role"
done

management_client=realm-management
[ "$realm" = master ] && management_client=master-realm

for role in manage-users view-users manage-realm; do
    kc add-roles -r "$realm" \
        --uusername "service-account-$client_id" \
        --cclientid "$management_client" \
        --rolename "$role" >/dev/null
done

kc add-roles -r "$realm" --uusername "$admin_user" --rolename rail-admin \
    >/dev/null 2>&1 || true

echo "Keycloak настроен"
