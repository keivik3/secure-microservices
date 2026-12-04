#!/bin/sh
set -eu

cd "$(dirname "$0")/.."

if [ -f .env ]; then
  set -a
  . ./.env
  set +a
fi

ADMIN_USER="${KEYCLOAK_ADMIN:-admin}"
ADMIN_PASS="${KEYCLOAK_ADMIN_PASSWORD:?Добавьте KEYCLOAK_ADMIN_PASSWORD в .env}"
CLIENT_ID="${KEYCLOAK_CLIENT_ID:-my_app}"
CLIENT_SECRET="${KEYCLOAK_CLIENT_SECRET:?Добавьте KEYCLOAK_CLIENT_SECRET в .env}"

# HOME=/tmp нужен, чтобы kcadm сохранил kcadm.config в доступном каталоге.
# Никаких --config и --quiet здесь нет.
KC="docker compose exec -T -e HOME=/tmp keycloak /opt/keycloak/bin/kcadm.sh"

echo "== Вход администратором =="
$KC config credentials \
  --server http://localhost:8080 \
  --realm master \
  --user "$ADMIN_USER" \
  --password "$ADMIN_PASS"

echo "== Настройка клиента $CLIENT_ID =="
if $KC get clients -r master \
  -q clientId="$CLIENT_ID" \
  --fields id --format csv --noquotes | grep -q .
then
  echo "Клиент $CLIENT_ID уже существует"
else
  $KC create clients -r master \
    -s clientId="$CLIENT_ID" \
    -s enabled=true \
    -s secret="$CLIENT_SECRET" \
    -s publicClient=false \
    -s serviceAccountsEnabled=true \
    -s directAccessGrantsEnabled=true \
    -s standardFlowEnabled=false

  echo "Клиент $CLIENT_ID создан"
fi

echo "== Назначение ролей service account =="
for role in manage-users view-users; do
  if $KC add-roles -r master \
    --uusername "service-account-$CLIENT_ID" \
    --cclientid realm-management \
    --rolename "$role" 2>/dev/null
  then
    echo "Роль $role назначена"
  else
    echo "Роль $role уже назначена"
  fi
done

echo
echo "Настройка Keycloak завершена."