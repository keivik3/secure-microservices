#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

CONTAINER_ENGINE="${1:-docker}"
COMPOSE_PROFILES=security-monitoring
export CONTAINER_ENGINE COMPOSE_PROFILES

sh scripts/init_env.sh
sh scripts/init_tls.sh
sh scripts/compose.sh down --remove-orphans
sh scripts/compose.sh up -d --build
sh scripts/keycloak-setup.sh
sh scripts/compose.sh ps
