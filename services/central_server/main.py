"""central_server — центральный gRPC-агрегатор (порт cmd/server из Go-версии).

Единственная точка входа во внутренние сервисы для api-gateway:
  - re-экспортирует repair.RepairService  -> repair-service:50054
  - re-экспортирует user.UserService      -> user-service:50053
Сервисы регистрируются под РОДНЫМИ именами пакетов (repair.RepairService,
user.UserService), поэтому клиентам не нужен отдельный proto-контракт:
api-gateway просто меняет адрес на central-server:50051.

Безопасность и наблюдаемость:
  - rate limiter: token bucket (по умолчанию 5 запросов/сек с burst 5) —
    защита от DDoS, как ratelimiter.RateLimitInterceptor в Go;
  - Prometheus-метрики на :8010 (/metrics): счётчик запросов и гистограмма
    длительности по (service, method).

Переменные окружения:
  PORT               — gRPC-порт (по умолчанию 50051)
  METRICS_PORT       — порт метрик Prometheus (по умолчанию 8010)
  USER_SERVICE_URL   — user-service:50053
  REPAIR_SERVICE_URL — repair-service:50054
  RATE_LIMIT_RPS     — скорость наполнения bucket (по умолчанию 5)
  RATE_LIMIT_BURST   — размер bucket (по умолчанию 5)
  GEN_PATH           — путь к сгенерированному pb2-коду
"""

import logging
import os
import sys
import threading
import time
from concurrent import futures

import grpc
from grpc_reflection.v1alpha import reflection
from prometheus_client import Counter, Histogram, start_http_server

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.getenv("GEN_PATH", os.path.join(BASE_DIR, "..", "..", "gen")))

from proto.repair import repair_pb2_grpc
from proto.user import user_pb2_grpc
from services.common.grpc_tls import add_secure_port, secure_channel

logging.basicConfig(
    level=logging.INFO,
    format='{"ts": "%(asctime)s", "level": "%(levelname)s", "logger": "%(name)s", "msg": "%(message)s"}',
)
logger = logging.getLogger("central.server")

PORT = int(os.getenv("PORT", "50051"))
METRICS_PORT = int(os.getenv("METRICS_PORT", "8010"))
USER_SERVICE_URL = os.getenv("USER_SERVICE_URL", "user-service:50053")
REPAIR_SERVICE_URL = os.getenv("REPAIR_SERVICE_URL", "repair-service:50054")

REQUESTS = Counter(
    "central_grpc_requests_total",
    "gRPC requests proxied by central server.",
    ("service", "method"),
)
DURATION = Histogram(
    "central_grpc_request_duration_seconds",
    "gRPC request duration in seconds.",
    ("service", "method"),
)


# ---------------- Rate limiter (token bucket) ----------------

class TokenBucket:
    """Потокобезопасный token bucket: rate токенов/сек, burst — максимум."""

    def __init__(self, rate: float, burst: int):
        self._rate = rate
        self._capacity = burst
        self._tokens = float(burst)
        self._last = time.monotonic()
        self._lock = threading.Lock()

    def allow(self) -> bool:
        with self._lock:
            now = time.monotonic()
            self._tokens = min(self._capacity, self._tokens + (now - self._last) * self._rate)
            self._last = now
            if self._tokens >= 1.0:
                self._tokens -= 1.0
                return True
            return False


class RateLimitInterceptor(grpc.ServerInterceptor):
    """Отклоняет запросы сверх лимита кодом RESOURCE_EXHAUSTED."""

    def __init__(self, bucket: TokenBucket):
        self._bucket = bucket

    def intercept_service(self, continuation, handler_call_details):
        handler = continuation(handler_call_details)
        if handler is None or handler.unary_unary is None:
            return handler

        def unary_unary(request, context):
            if not self._bucket.allow():
                logger.warning("rate limit: %s", handler_call_details.method)
                context.abort(grpc.StatusCode.RESOURCE_EXHAUSTED,
                              "too many requests (rate limit)")
            return handler.unary_unary(request, context)

        return grpc.unary_unary_rpc_method_handler(
            unary_unary,
            request_deserializer=handler.request_deserializer,
            response_serializer=handler.response_serializer,
        )


# ---------------- Агрегатор ----------------

def _observe(service: str, method: str, started: float):
    REQUESTS.labels(service, method).inc()
    DURATION.labels(service, method).observe(time.perf_counter() - started)


class CentralServer(repair_pb2_grpc.RepairServiceServicer,
                    user_pb2_grpc.UserServiceServicer):
    """Проксирует вызовы в нижележащие сервисы, считая метрики.

    Ошибки нижележащих сервисов передаются дальше через context.abort
    с ИХ кодом и текстом — так коды статусов сохраняются по всей цепочке
    (простое «raise RpcError» в grpc-python превращается в UNKNOWN).
    """

    def __init__(self, repair_stub, user_stub):
        self._repair = repair_stub
        self._user = user_stub

    def _proxy(self, call, request, context, service: str, method: str):
        started = time.perf_counter()
        try:
            return call(request)
        except grpc.RpcError as e:
            context.abort(e.code(), e.details())
        finally:
            _observe(service, method, started)

    # ---------- repair.RepairService -> repair-service ----------

    def CreateTicket(self, request, context):
        return self._proxy(self._repair.CreateTicket, request, context, "repair", "CreateTicket")

    def GetTicket(self, request, context):
        return self._proxy(self._repair.GetTicket, request, context, "repair", "GetTicket")

    def ListTickets(self, request, context):
        return self._proxy(self._repair.ListTickets, request, context, "repair", "ListTickets")

    def ListTicketCards(self, request, context):
        return self._proxy(self._repair.ListTicketCards, request, context, "repair", "ListTicketCards")

    def UpdateTicketStatus(self, request, context):
        return self._proxy(self._repair.UpdateTicketStatus, request, context, "repair", "UpdateTicketStatus")

    def AssignTicket(self, request, context):
        return self._proxy(self._repair.AssignTicket, request, context, "repair", "AssignTicket")

    def DeleteTicket(self, request, context):
        return self._proxy(self._repair.DeleteTicket, request, context, "repair", "DeleteTicket")

    # ---------- user.UserService -> user-service ----------

    def CreateUser(self, request, context):
        return self._proxy(self._user.CreateUser, request, context, "user", "CreateUser")

    def LoginUser(self, request, context):
        return self._proxy(self._user.LoginUser, request, context, "user", "LoginUser")

    def ValidateUser(self, request, context):
        return self._proxy(self._user.ValidateUser, request, context, "user", "ValidateUser")

    def RefreshUserToken(self, request, context):
        return self._proxy(self._user.RefreshUserToken, request, context, "user", "RefreshUserToken")

    def SetUserRole(self, request, context):
        return self._proxy(self._user.SetUserRole, request, context, "user", "SetUserRole")


def serve() -> None:
    bucket = TokenBucket(
        rate=float(os.getenv("RATE_LIMIT_RPS", "5")),
        burst=int(os.getenv("RATE_LIMIT_BURST", "5")),
    )
    repair_stub = repair_pb2_grpc.RepairServiceStub(secure_channel(REPAIR_SERVICE_URL))
    user_stub = user_pb2_grpc.UserServiceStub(secure_channel(USER_SERVICE_URL))

    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=20),
        interceptors=(RateLimitInterceptor(bucket),),
    )
    central = CentralServer(repair_stub, user_stub)
    repair_pb2_grpc.add_RepairServiceServicer_to_server(central, server)
    user_pb2_grpc.add_UserServiceServicer_to_server(central, server)
    reflection.enable_server_reflection(
        (
            repair_pb2_grpc.REPAIR_SERVICE_NAME if hasattr(repair_pb2_grpc, "REPAIR_SERVICE_NAME")
            else "repair.RepairService",
            "user.UserService",
            reflection.SERVICE_NAME,
        ),
        server,
    )
    add_secure_port(server, f"[::]:{PORT}")
    logger.info("central-server: gRPC на :%d (limit %s rps), repair=%s, user=%s",
                PORT, os.getenv("RATE_LIMIT_RPS", "5"), REPAIR_SERVICE_URL, USER_SERVICE_URL)

    start_http_server(METRICS_PORT)  # /metrics для Prometheus
    logger.info("метрики Prometheus на :%d/metrics", METRICS_PORT)

    server.start()
    server.wait_for_termination()


if __name__ == "__main__":
    serve()
