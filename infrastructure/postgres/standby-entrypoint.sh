#!/bin/sh
set -eu

if [ "$(id -u)" = "0" ]; then
    mkdir -p "$PGDATA"
    chown -R postgres:postgres "$PGDATA"
    install -d -o postgres -g postgres -m 700 /var/lib/postgresql/tls
    install -o postgres -g postgres -m 644 /run/data-tls/ca.crt \
        /run/data-tls/internal-server.crt /var/lib/postgresql/tls/
    install -o postgres -g postgres -m 600 /run/data-tls/internal-server.key \
        /var/lib/postgresql/tls/server.key
    mv /var/lib/postgresql/tls/internal-server.crt /var/lib/postgresql/tls/server.crt
    exec gosu postgres /bin/sh /standby-entrypoint.sh "$@"
fi

export PGSSLMODE=verify-full
export PGSSLROOTCERT=/var/lib/postgresql/tls/ca.crt

if [ -s "$PGDATA/PG_VERSION" ] && [ -f "$PGDATA/standby.signal" ]; then
    primary_id=""
    until [ -n "$primary_id" ]; do
        primary_id="$(PGPASSWORD="$POSTGRES_PASSWORD" psql \
            -h postgres -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atqc \
            'SELECT system_identifier FROM pg_control_system()' 2>/dev/null || true)"
        [ -n "$primary_id" ] || sleep 1
    done
    standby_id="$(pg_controldata "$PGDATA" | awk -F': *' \
        '/Database system identifier/ {print $2}')"
    if [ "$standby_id" != "$primary_id" ]; then
        echo "Standby: идентификатор primary изменился, создаём новую копию"
        find "$PGDATA" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    fi
fi

if [ -s "$PGDATA/PG_VERSION" ] && [ ! -f "$PGDATA/standby.signal" ]; then
    echo "Standby: создаём новую копию после failover"
    find "$PGDATA" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
fi

if [ ! -s "$PGDATA/PG_VERSION" ]; then
    echo "Standby: ожидаем PostgreSQL primary..."
    until pg_isready -h postgres -U replicator -d rail_repair >/dev/null 2>&1; do
        sleep 1
    done

    find "$PGDATA" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
    until pg_basebackup \
        -d "host=postgres user=replicator application_name=standby sslmode=verify-full sslrootcert=/var/lib/postgresql/tls/ca.crt" \
        -D "$PGDATA" \
        -Fp -Xs -P -R -S standby
    do
        echo "Standby: повторяем pg_basebackup..."
        sleep 2
    done
    chmod 700 "$PGDATA"
fi

docker-entrypoint.sh "$@" &
postgres_pid=$!
trap 'kill -TERM "$postgres_pid" 2>/dev/null || true' INT TERM

until pg_isready -q; do sleep 1; done
failures=0
while kill -0 "$postgres_pid" 2>/dev/null; do
    if [ "$(psql -U app -d rail_repair -Atqc 'SELECT pg_is_in_recovery()')" = t ]; then
        if pg_isready -q -t 1 -h postgres -U app -d rail_repair; then
            failures=0
        else
            failures=$((failures + 1))
            if [ "$failures" -ge 3 ]; then
                echo "Standby: master недоступен, выполняю автоматическое повышение"
                pg_ctl -D "$PGDATA" promote -w
                psql -U app -d rail_repair -c \
                    "ALTER SYSTEM SET synchronous_standby_names = ''" >/dev/null
                psql -U app -d rail_repair -c "SELECT pg_reload_conf()" >/dev/null
                failures=0
            fi
        fi
    fi
    sleep 2
done

wait "$postgres_pid"
