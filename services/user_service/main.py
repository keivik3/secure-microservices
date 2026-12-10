"""user_service — прослойка между central_server/gateway и auth_service.

Порт internal/user из Go-версии: сам ничего не хранит, все вызовы
делегирует в auth-service (там Keycloak). Нужен, чтобы цепочка вызова
была многослойной: gateway -> central -> user -> auth -> keycloak.

Реализованы 4 основных метода UserService (как в Go):
  CreateUser, LoginUser, ValidateUser, RefreshUserToken.
GetUserByID/UpdateUser/DeleteUser в proto-контракте есть, но в Go-версии
не реализованы (данные пользователей живут в Keycloak) — здесь так же:
gRPC вернёт UNIMPLEMENTED, и это осознанное решение.

Переменные окружения:
  PORT             — порт gRPC (по умолчанию 50053)
  METRICS_PORT     — порт метрик Prometheus (по умолчанию 8013)
  AUTH_SERVICE_URL — адрес auth-service (по умолчанию auth-service:8081)
  GEN_PATH         — путь к сгенерированному pb2-коду
"""

import logging
import os
import sys
import time
from concurrent import futures

import grpc
from grpc_reflection.v1alpha import reflection
from prometheus_client import Counter, Histogram, start_http_server

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.getenv("GEN_PATH", os.path.join(BASE_DIR, "..", "..", "gen")))

from proto.auth import auth_pb2 as auth_pb
from proto.auth import auth_pb2_grpc as auth_pbg
from proto.user import user_pb2, user_pb2_grpc
from services.common.grpc_tls import add_secure_port, secure_channel

logging.basicConfig(
    level=logging.INFO,
    format='{"ts": "%(asctime)s", "level": "%(levelname)s", "logger": "%(name)s", "msg": "%(message)s"}',
)
logger = logging.getLogger("user.service")

PORT = int(os.getenv("PORT", "50053"))
METRICS_PORT = int(os.getenv("METRICS_PORT", "8013"))
AUTH_SERVICE_URL = os.getenv("AUTH_SERVICE_URL", "auth-service:8081")

REQUESTS = Counter(
    "user_grpc_requests_total",
    "gRPC requests handled by User Service.",
    ("method", "status"),
)
DURATION = Histogram(
    "user_grpc_request_duration_seconds",
    "User Service gRPC request duration in seconds.",
    ("method",),
)


class MetricsInterceptor(grpc.ServerInterceptor):
    def intercept_service(self, continuation, handler_call_details):
        handler = continuation(handler_call_details)
        if handler is None or handler.unary_unary is None:
            return handler

        method = handler_call_details.method.rsplit("/", 1)[-1]

        def unary_unary(request, context):
            started = time.perf_counter()
            status = grpc.StatusCode.OK
            try:
                return handler.unary_unary(request, context)
            except grpc.RpcError as error:
                status = error.code()
                raise
            except Exception:
                status = grpc.StatusCode.INTERNAL
                raise
            finally:
                status = context.code() or status
                REQUESTS.labels(method, status.name).inc()
                DURATION.labels(method).observe(time.perf_counter() - started)

        return grpc.unary_unary_rpc_method_handler(
            unary_unary,
            request_deserializer=handler.request_deserializer,
            response_serializer=handler.response_serializer,
        )


class UserService(user_pb2_grpc.UserServiceServicer):

    def __init__(self, auth_client):
        self._auth = auth_client  # stub AuthService, как AuthClient в Go

    # ---------- CreateUser -> auth.RegisterUser ----------

    def CreateUser(self, request, context):
        if not request.password:
            context.abort(grpc.StatusCode.INVALID_ARGUMENT, "password не может быть пустым")
        resp = self._auth.RegisterUser(auth_pb.RegisterUserRequest(
            username=request.username,
            email=request.email,
            password=request.password,
        ))
        logger.info("пользователь создан через auth-service: %s", request.username)
        return user_pb2.CreateUserResponse(
            id=0,  # id выдаёт Keycloak, наружу не пробрасываем (как в Go)
            accessToken=resp.accessToken,
            expiresIn=resp.expiresIn,
            refreshToken=resp.refreshToken,
        )

    # ---------- LoginUser -> auth.Login ----------

    def LoginUser(self, request, context):
        resp = self._auth.Login(auth_pb.UserAuth(
            username=request.username,
            email=request.email,
            password=request.password,
        ))
        logger.info("login через auth-service: %s", request.username)
        return user_pb2.UserLoginResponse(
            accessToken=resp.accessToken,
            refreshToken=resp.refreshToken,
            expiresIn=resp.expiresIn,
        )

    # ---------- ValidateUser -> auth.ValidateToken ----------

    def ValidateUser(self, request, context):
        resp = self._auth.ValidateToken(auth_pb.TokenRequest(
            accessToken=request.accessToken,
        ))
        return user_pb2.RoleResponse(role=resp.role)

    # ---------- RefreshUserToken -> auth.RefreshToken ----------

    def RefreshUserToken(self, request, context):
        resp = self._auth.RefreshToken(auth_pb.RefreshTokenRequest(
            refreshToken=request.refreshToken,
        ))
        return user_pb2.RefreshUserTokenResponse(
            accessToken=resp.accessToken,
            refreshToken=resp.refreshToken,
            expiresIn=resp.expiresIn,
        )

    def SetUserRole(self, request, context):
        response = self._auth.SetUserRole(auth_pb.SetUserRoleRequest(
            username=request.username,
            role=request.role,
        ))
        return user_pb2.SetUserRoleResponse(
            username=response.username,
            role=response.role,
        )


def serve() -> None:
    channel = secure_channel(AUTH_SERVICE_URL)
    auth_client = auth_pbg.AuthServiceStub(channel)

    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=10),
        interceptors=(MetricsInterceptor(),),
    )
    user_pb2_grpc.add_UserServiceServicer_to_server(UserService(auth_client), server)
    reflection.enable_server_reflection(
        (
            user_pb2.DESCRIPTOR.services_by_name["UserService"].full_name,
            reflection.SERVICE_NAME,
        ),
        server,
    )
    add_secure_port(server, f"[::]:{PORT}")
    logger.info("user-service: gRPC на :%d, auth-service: %s", PORT, AUTH_SERVICE_URL)
    start_http_server(METRICS_PORT)
    logger.info("метрики Prometheus на :%d/metrics", METRICS_PORT)
    server.start()
    server.wait_for_termination()


if __name__ == "__main__":
    serve()
