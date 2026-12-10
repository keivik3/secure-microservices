#!/bin/sh
set -eu

install -d -o postgres -g postgres -m 700 /var/lib/postgresql/tls
install -o postgres -g postgres -m 644 /run/data-tls/ca.crt \
    /run/data-tls/internal-server.crt /var/lib/postgresql/tls/
install -o postgres -g postgres -m 600 /run/data-tls/internal-server.key \
    /var/lib/postgresql/tls/server.key
mv /var/lib/postgresql/tls/internal-server.crt /var/lib/postgresql/tls/server.crt

exec docker-entrypoint.sh "$@"
