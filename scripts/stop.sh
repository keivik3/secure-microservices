#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

CONTAINER_ENGINE="${1:-docker}"
COMPOSE_PROFILES=security-monitoring
export CONTAINER_ENGINE COMPOSE_PROFILES

sh scripts/compose.sh down --remove-orphans
