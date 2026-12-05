#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

tls_dir=".tls"
config="infrastructure/tls/openssl.cnf"

command -v openssl >/dev/null 2>&1 || {
    echo "[FAIL] openssl не найден" >&2
    exit 127
}

umask 077
mkdir -p "$tls_dir/newcerts" "$tls_dir/archive"
[ -f "$tls_dir/index.txt" ] || : > "$tls_dir/index.txt"
[ -f "$tls_dir/serial" ] || printf '1000\n' > "$tls_dir/serial"
[ -f "$tls_dir/crlnumber" ] || printf '1000\n' > "$tls_dir/crlnumber"

if [ ! -f "$tls_dir/ca.key" ] || [ ! -f "$tls_dir/ca.crt" ]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -sha256 \
        -subj '/CN=Rail Repair Local CA' \
        -keyout "$tls_dir/ca.key" -out "$tls_dir/ca.crt" >/dev/null 2>&1
fi

if [ ! -f "$tls_dir/server.key" ] || [ ! -f "$tls_dir/server.crt" ]; then
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -subj '/CN=localhost' \
        -keyout "$tls_dir/server.key" -out "$tls_dir/server.csr" >/dev/null 2>&1
    openssl ca -batch -config "$config" -extensions server_cert \
        -in "$tls_dir/server.csr" -out "$tls_dir/server.crt" >/dev/null 2>&1
    rm -f "$tls_dir/server.csr"
fi

openssl ca -gencrl -config "$config" -out "$tls_dir/ca.crl" >/dev/null 2>&1
chmod 600 "$tls_dir/ca.key" "$tls_dir/server.key"
chmod 644 "$tls_dir/ca.crt" "$tls_dir/server.crt" "$tls_dir/ca.crl"
echo "TLS-сертификат готов: $tls_dir/server.crt"
