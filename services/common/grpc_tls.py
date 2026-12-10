"""Единая настройка взаимного TLS для внутренних gRPC-соединений."""

import os
from pathlib import Path

import grpc


TLS_DIR = Path(os.getenv("GRPC_TLS_DIR", "/run/grpc-tls"))


def _read(name: str) -> bytes:
    return (TLS_DIR / name).read_bytes()


def secure_channel(target: str):
    credentials = grpc.ssl_channel_credentials(
        root_certificates=_read("ca.crt"),
        private_key=_read("client.key"),
        certificate_chain=_read("client.crt"),
    )
    return grpc.secure_channel(target, credentials)


def add_secure_port(server, address: str) -> int:
    credentials = grpc.ssl_server_credentials(
        ((_read("internal-server.key"), _read("internal-server.crt")),),
        root_certificates=_read("ca.crt"),
        require_client_auth=True,
    )
    return server.add_secure_port(address, credentials)
