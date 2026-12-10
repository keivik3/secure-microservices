#!/bin/sh
set -eu
mkdir -p "$HOME"
chown rabbitmq:rabbitmq "$HOME"
chown -R rabbitmq:rabbitmq /var/lib/rabbitmq
install -d -o rabbitmq -g rabbitmq -m 700 /var/lib/rabbitmq/tls
install -o rabbitmq -g rabbitmq -m 644 /run/data-tls/ca.crt \
    /run/data-tls/internal-server.crt /var/lib/rabbitmq/tls/
install -o rabbitmq -g rabbitmq -m 600 /run/data-tls/internal-server.key \
    /var/lib/rabbitmq/tls/server.key
mv /var/lib/rabbitmq/tls/internal-server.crt /var/lib/rabbitmq/tls/server.crt
[ "$#" -gt 0 ] || set -- rabbitmq-server
exec docker-entrypoint.sh "$@"
