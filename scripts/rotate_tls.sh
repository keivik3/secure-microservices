#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

tls_dir=".tls"
config="infrastructure/tls/openssl.cnf"

sh scripts/init_tls.sh >/dev/null
serial="$(openssl x509 -in "$tls_dir/server.crt" -noout -serial | cut -d= -f2)"
openssl ca -config "$config" -revoke "$tls_dir/server.crt" \
    -crl_reason superseded >/dev/null 2>&1
openssl ca -gencrl -config "$config" -out "$tls_dir/ca.crl" >/dev/null 2>&1
mv "$tls_dir/server.crt" "$tls_dir/archive/server-$serial.crt"
mv "$tls_dir/server.key" "$tls_dir/archive/server-$serial.key"

sh scripts/init_tls.sh >/dev/null

if [ "${RESTART_WAF:-1}" = 1 ]; then
    . scripts/lib/runtime.sh
    waf_container="$(service_container_id waf)"
    [ -n "$waf_container" ] || fail "контейнер WAF не запущен"
    management_container="$(service_container_id management-gateway)"
    [ -n "$management_container" ] || fail "контейнер management-gateway не запущен"
    container kill --signal HUP "$waf_container" >/dev/null
    container kill --signal HUP "$management_container" >/dev/null
    expected_serial="$(openssl x509 -in "$tls_dir/server.crt" -noout -serial | cut -d= -f2)"

    certificate_ready() {
        served_serial="$(
            printf '\n' | openssl s_client -connect localhost:8443 -servername localhost 2>/dev/null | \
                openssl x509 -noout -serial 2>/dev/null | cut -d= -f2 || true
        )"
        if [ "$served_serial" = "$expected_serial" ] && \
            curl --cacert "$tls_dir/ca.crt" -fsS \
                https://localhost:8443/healthz >/dev/null 2>&1 && \
            curl --cacert "$tls_dir/ca.crt" -fsS \
                https://127.0.0.1:9444/-/ready >/dev/null 2>&1; then
            return 0
        fi
        return 1
    }

    if ! retry 30 1 certificate_ready; then
        compose logs waf >&2 || true
        fail "TLS gateways не поднялись с новым сертификатом"
    fi
fi

echo "Старый сертификат отозван (serial $serial), новый выпущен и WAF перезагружен"
