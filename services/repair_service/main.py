import logging
import os
import sys
from concurrent import futures

import grpc
from prometheus_client import Counter, Histogram, start_http_server

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.getenv("GEN_PATH", os.path.join(BASE_DIR, "..", "..", "gen")))

import cache
import db
import events
from grpc_reflection.v1alpha import reflection
from handler import RepairService
from proto.repair import repair_pb2, repair_pb2_grpc
from services.common.grpc_metrics import GrpcInterceptor
from services.common.grpc_tls import add_secure_port

logging.basicConfig(
    level=logging.INFO,
    format='{"ts": "%(asctime)s", "level": "%(levelname)s", "logger": "%(name)s", "msg": "%(message)s"}',
)
logger = logging.getLogger("repair.main")

PORT = int(os.getenv("PORT", "50054"))
METRICS_PORT = int(os.getenv("METRICS_PORT", "8010"))
ENABLE_GRPC_REFLECTION = os.getenv("ENABLE_GRPC_REFLECTION", "false").lower() == "true"

REQUESTS = Counter(
    "repair_grpc_requests_total",
    "gRPC requests handled by Repair Service.",
    ("method", "status"),
)
DURATION = Histogram(
    "repair_grpc_request_duration_seconds",
    "Repair Service gRPC request duration in seconds.",
    ("method",),
)


def serve() -> None:
    logger.info("инициализация PostgreSQL...")
    db.init_db()
    cache.init_cache()
    events.init_events()
    start_http_server(METRICS_PORT)
    logger.info("repair-service: Prometheus metrics on :%d", METRICS_PORT)

    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=10),
        interceptors=(GrpcInterceptor(REQUESTS, DURATION),),
    )
    repair_pb2_grpc.add_RepairServiceServicer_to_server(RepairService(), server)

    if ENABLE_GRPC_REFLECTION:
        reflection.enable_server_reflection(
            (
                repair_pb2.DESCRIPTOR.services_by_name["RepairService"].full_name,
                reflection.SERVICE_NAME,
            ),
            server,
        )

    add_secure_port(server, f"[::]:{PORT}")
    logger.info("repair-service: gRPC на :%d", PORT)

    server.start()
    server.wait_for_termination()


if __name__ == "__main__":
    serve()
