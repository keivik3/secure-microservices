#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
. scripts/lib/runtime.sh
compose "$@"
