#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

tls_dir=.tls
config=infrastructure/tls/openssl.cnf

command -v openssl >/dev/null 2>&1 || {
    echo "[FAIL] openssl не установлен" >&2
    exit 127
}

issue_certificate() {
    name="$1"
    subject="$2"
    extension="$3"
    [ -f "$tls_dir/$name.key" ] && [ -f "$tls_dir/$name.crt" ] && return
    openssl req -new -newkey rsa:2048 -nodes -sha256 \
        -subj "$subject" \
        -keyout "$tls_dir/$name.key" \
        -out "$tls_dir/$name.csr" >/dev/null 2>&1
    openssl ca -batch -config "$config" -extensions "$extension" \
        -in "$tls_dir/$name.csr" \
        -out "$tls_dir/$name.crt" >/dev/null 2>&1
    rm -f "$tls_dir/$name.csr"
}

umask 077
mkdir -p "$tls_dir/newcerts" "$tls_dir/runtime/waf" "$tls_dir/runtime/grpc"
chmod 755 "$tls_dir/runtime" "$tls_dir/runtime/waf" "$tls_dir/runtime/grpc"
touch "$tls_dir/index.txt"
[ -f "$tls_dir/serial" ] || printf '1000\n' > "$tls_dir/serial"
[ -f "$tls_dir/crlnumber" ] || printf '1000\n' > "$tls_dir/crlnumber"

if [ ! -f "$tls_dir/ca.key" ] || [ ! -f "$tls_dir/ca.crt" ]; then
    openssl req -x509 -newkey rsa:3072 -nodes -days 3650 -sha256 \
        -subj '/CN=Rail Repair Local CA' \
        -addext 'basicConstraints=critical,CA:TRUE' \
        -addext 'keyUsage=critical,keyCertSign,cRLSign' \
        -addext 'subjectKeyIdentifier=hash' \
        -keyout "$tls_dir/ca.key" \
        -out "$tls_dir/ca.crt" >/dev/null 2>&1
fi

issue_certificate server /CN=localhost server_cert

if [ -f "$tls_dir/internal-server.crt" ] && \
    ! openssl x509 -in "$tls_dir/internal-server.crt" -noout -text | grep -q 'DNS:rabbitmq-3'; then
    rm -f "$tls_dir/internal-server.key" "$tls_dir/internal-server.crt"
fi

issue_certificate internal-server /CN=rail-repair-internal internal_server_cert
issue_certificate client /CN=rail-repair-grpc-client client_cert

openssl ca -gencrl -config "$config" -out "$tls_dir/ca.crl" >/dev/null 2>&1

chmod 600 "$tls_dir/ca.key" "$tls_dir/server.key" \
    "$tls_dir/internal-server.key" "$tls_dir/client.key"
chmod 644 "$tls_dir/ca.crt" "$tls_dir/server.crt" "$tls_dir/ca.crl" \
    "$tls_dir/internal-server.crt" "$tls_dir/client.crt"

install -m 444 "$tls_dir/server.crt" "$tls_dir/runtime/waf/server.crt"
install -m 444 "$tls_dir/server.key" "$tls_dir/runtime/waf/server.key"
install -m 444 "$tls_dir/ca.crt" "$tls_dir/runtime/grpc/ca.crt"
install -m 444 "$tls_dir/internal-server.crt" "$tls_dir/runtime/grpc/internal-server.crt"
install -m 444 "$tls_dir/internal-server.key" "$tls_dir/runtime/grpc/internal-server.key"
install -m 444 "$tls_dir/client.crt" "$tls_dir/runtime/grpc/client.crt"
install -m 444 "$tls_dir/client.key" "$tls_dir/runtime/grpc/client.key"

echo "TLS-сертификаты готовы: $tls_dir"
