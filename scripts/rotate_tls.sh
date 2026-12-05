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
    compose restart waf >/dev/null
    attempt=1
    while [ "$attempt" -le 30 ]; do
        if curl --cacert "$tls_dir/ca.crt" -fsS \
            https://localhost:8443/healthz >/dev/null 2>&1; then
            break
        fi
        [ "$attempt" -lt 30 ] || {
            compose logs waf >&2 || true
            echo "[FAIL] WAF не поднялся с новым сертификатом" >&2
            exit 1
        }
        sleep 1
        attempt=$((attempt + 1))
    done
fi

echo "Старый сертификат отозван (serial $serial), новый выпущен и WAF перезапущен"
