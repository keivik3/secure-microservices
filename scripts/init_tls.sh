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

if [ -f "$tls_dir/ca.crt" ] && \
    ! openssl x509 -in "$tls_dir/ca.crt" -noout -text | grep -q 'Certificate Sign'; then
    echo "Локальный CA без keyCertSign устарел; перевыпускаю локальную цепочку"
    rm -f "$tls_dir/ca.key" "$tls_dir/ca.crt" "$tls_dir/ca.crl" \
        "$tls_dir/server.key" "$tls_dir/server.crt" "$tls_dir/server.csr" \
        "$tls_dir/internal-server.key" "$tls_dir/internal-server.crt" \
        "$tls_dir/internal-server.csr" "$tls_dir/client.key" "$tls_dir/client.crt" \
        "$tls_dir/client.csr" "$tls_dir/index.txt" "$tls_dir/index.txt.attr" \
        "$tls_dir/serial" "$tls_dir/crlnumber"
    find "$tls_dir/newcerts" -type f -delete
fi

[ -f "$tls_dir/index.txt" ] || : > "$tls_dir/index.txt"
[ -f "$tls_dir/serial" ] || printf '1000\n' > "$tls_dir/serial"
[ -f "$tls_dir/crlnumber" ] || printf '1000\n' > "$tls_dir/crlnumber"

if [ ! -f "$tls_dir/ca.key" ] || [ ! -f "$tls_dir/ca.crt" ]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -sha256 \
        -subj '/CN=Rail Repair Local CA' \
        -addext 'basicConstraints=critical,CA:TRUE' \
        -addext 'keyUsage=critical,keyCertSign,cRLSign' \
        -addext 'subjectKeyIdentifier=hash' \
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

if [ ! -f "$tls_dir/internal-server.key" ] || [ ! -f "$tls_dir/internal-server.crt" ]; then
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -subj '/CN=rail-repair-internal' \
        -keyout "$tls_dir/internal-server.key" -out "$tls_dir/internal-server.csr" >/dev/null 2>&1
    openssl ca -batch -config "$config" -extensions internal_server_cert \
        -in "$tls_dir/internal-server.csr" -out "$tls_dir/internal-server.crt" >/dev/null 2>&1
    rm -f "$tls_dir/internal-server.csr"
fi

if ! openssl x509 -in "$tls_dir/internal-server.crt" -noout -text | grep -q 'DNS:postgres'; then
    rm -f "$tls_dir/internal-server.key" "$tls_dir/internal-server.crt"
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -subj '/CN=rail-repair-internal' \
        -keyout "$tls_dir/internal-server.key" -out "$tls_dir/internal-server.csr" >/dev/null 2>&1
    openssl ca -batch -config "$config" -extensions internal_server_cert \
        -in "$tls_dir/internal-server.csr" -out "$tls_dir/internal-server.crt" >/dev/null 2>&1
    rm -f "$tls_dir/internal-server.csr"
fi

if [ ! -f "$tls_dir/client.key" ] || [ ! -f "$tls_dir/client.crt" ]; then
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -subj '/CN=rail-repair-grpc-client' \
        -keyout "$tls_dir/client.key" -out "$tls_dir/client.csr" >/dev/null 2>&1
    openssl ca -batch -config "$config" -extensions client_cert \
        -in "$tls_dir/client.csr" -out "$tls_dir/client.crt" >/dev/null 2>&1
    rm -f "$tls_dir/client.csr"
fi

openssl ca -gencrl -config "$config" -out "$tls_dir/ca.crl" >/dev/null 2>&1
chmod 600 "$tls_dir/ca.key" "$tls_dir/server.key" \
    "$tls_dir/internal-server.key" "$tls_dir/client.key"
chmod 644 "$tls_dir/ca.crt" "$tls_dir/server.crt" "$tls_dir/ca.crl" \
    "$tls_dir/internal-server.crt" "$tls_dir/client.crt"

mkdir -p "$tls_dir/runtime/waf" "$tls_dir/runtime/grpc"
chmod 755 "$tls_dir/runtime" "$tls_dir/runtime/waf" "$tls_dir/runtime/grpc"
rm -f "$tls_dir/runtime/waf/server.crt" "$tls_dir/runtime/waf/server.key" \
    "$tls_dir/runtime/grpc/ca.crt" "$tls_dir/runtime/grpc/internal-server.crt" \
    "$tls_dir/runtime/grpc/internal-server.key" "$tls_dir/runtime/grpc/client.crt" \
    "$tls_dir/runtime/grpc/client.key"
cp "$tls_dir/server.crt" "$tls_dir/runtime/waf/server.crt"
cp "$tls_dir/server.key" "$tls_dir/runtime/waf/server.key"
cp "$tls_dir/ca.crt" "$tls_dir/runtime/grpc/ca.crt"
cp "$tls_dir/internal-server.crt" "$tls_dir/runtime/grpc/internal-server.crt"
cp "$tls_dir/internal-server.key" "$tls_dir/runtime/grpc/internal-server.key"
cp "$tls_dir/client.crt" "$tls_dir/runtime/grpc/client.crt"
cp "$tls_dir/client.key" "$tls_dir/runtime/grpc/client.key"
chmod 444 "$tls_dir/runtime/waf/server.crt" "$tls_dir/runtime/waf/server.key" \
    "$tls_dir/runtime/grpc/ca.crt" "$tls_dir/runtime/grpc/internal-server.crt" \
    "$tls_dir/runtime/grpc/internal-server.key" "$tls_dir/runtime/grpc/client.crt" \
    "$tls_dir/runtime/grpc/client.key"
echo "TLS-сертификат готов: $tls_dir/server.crt"
