#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

CONTAINER_ENGINE="${1:-docker}"
export CONTAINER_ENGINE

. scripts/lib/runtime.sh

if ! container info >/dev/null 2>&1; then
    pass "$CONTAINER_ENGINE не запущен; стенд уже остановлен"
    exit 0
fi

ids="$(container ps -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME")"
[ -z "$ids" ] || container stop $ids >/dev/null
pass "контейнеры проекта остановлены; данные сохранены"
