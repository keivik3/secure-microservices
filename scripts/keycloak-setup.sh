#!/bin/sh
set -eu

cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh

if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

ADMIN_USER="${KEYCLOAK_ADMIN:-admin}"
ADMIN_PASS="${KEYCLOAK_ADMIN_PASSWORD:?Добавьте KEYCLOAK_ADMIN_PASSWORD в .env}"
CLIENT_ID="${KEYCLOAK_CLIENT_ID:-my_app}"
CLIENT_SECRET="${KEYCLOAK_CLIENT_SECRET:?Добавьте KEYCLOAK_CLIENT_SECRET в .env}"
REALM="${KEYCLOAK_REALM:-master}"
if [ "$REALM" = master ]; then
  MANAGEMENT_CLIENT_ID=master-realm
else
  MANAGEMENT_CLIENT_ID=realm-management
fi

kc() {
  compose exec -T -e HOME=/tmp keycloak /opt/keycloak/bin/kcadm.sh "$@"
}

echo "== Вход администратором =="
kc config credentials \
  --server http://localhost:8080 \
  --realm master \
  --user "$ADMIN_USER" \
  --password "$ADMIN_PASS"

echo "== Настройка клиента $CLIENT_ID =="
client_uuid="$(kc get clients -r master -q clientId="$CLIENT_ID" \
  --fields id --format csv --noquotes | sed -n '1p')"
if [ -z "$client_uuid" ]; then
  kc create clients -r master \
    -s clientId="$CLIENT_ID" \
    -s enabled=true \
    -s secret="$CLIENT_SECRET" \
    -s publicClient=false \
    -s serviceAccountsEnabled=true \
    -s directAccessGrantsEnabled=true \
    -s standardFlowEnabled=false
  client_uuid="$(kc get clients -r master -q clientId="$CLIENT_ID" \
    --fields id --format csv --noquotes | sed -n '1p')"
fi
kc update "clients/$client_uuid" -r master \
  -s secret="$CLIENT_SECRET" \
  -s serviceAccountsEnabled=true \
  -s directAccessGrantsEnabled=true
echo "Клиент $CLIENT_ID настроен"

echo "== Создание прикладных ролей =="
for role in rail-viewer rail-operator rail-admin; do
  if ! kc get "roles/$role" -r master >/dev/null 2>&1; then
    kc create roles -r master -s name="$role" >/dev/null
  fi
  echo "Роль $role готова"
done

echo "== Назначение ролей service account =="
for role in manage-users view-users manage-realm; do
  kc add-roles -r master \
    --uusername "service-account-$CLIENT_ID" \
    --cclientid "$MANAGEMENT_CLIENT_ID" \
    --rolename "$role"
  echo "Роль $role назначена"
done

if kc add-roles -r master --uusername "$ADMIN_USER" --rolename rail-admin 2>/dev/null; then
  echo "Администратору назначена прикладная роль admin"
else
  echo "Роль admin уже назначена администратору"
fi

echo
echo "Настройка Keycloak завершена."
