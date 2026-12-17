import logging
import os
import sys
from concurrent import futures

import grpc
from grpc_reflection.v1alpha import reflection
from prometheus_client import Counter, Histogram, start_http_server

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.getenv("GEN_PATH", os.path.join(BASE_DIR, "..", "..", "gen")))

from proto.auth import auth_pb2 as auth_pb
from proto.auth import auth_pb2_grpc as auth_pbg
from proto.user import user_pb2, user_pb2_grpc
from services.common.grpc_metrics import MetricsInterceptor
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


def auth_call(method, request, context):
    try:
        return method(request)
    except grpc.RpcError as error:
        context.abort(error.code(), error.details() or "auth-service request failed")


class UserService(user_pb2_grpc.UserServiceServicer):

    def __init__(self, auth_client):
        self._auth = auth_client

    def CreateUser(self, request, context):
        if not request.password:
            context.abort(grpc.StatusCode.INVALID_ARGUMENT, "password не может быть пустым")
        resp = auth_call(self._auth.RegisterUser, auth_pb.RegisterUserRequest(
            username=request.username,
            email=request.email,
            password=request.password,
        ), context)
        logger.info("пользователь создан через auth-service: %s", request.username)
        return user_pb2.CreateUserResponse(
            id=0,
            accessToken=resp.accessToken,
            expiresIn=resp.expiresIn,
            refreshToken=resp.refreshToken,
        )

    def LoginUser(self, request, context):
        resp = auth_call(self._auth.Login, auth_pb.UserAuth(
            username=request.username,
            email=request.email,
            password=request.password,
        ), context)
        logger.info("login через auth-service: %s", request.username)
        return user_pb2.UserLoginResponse(
            accessToken=resp.accessToken,
            refreshToken=resp.refreshToken,
            expiresIn=resp.expiresIn,
        )

    def ValidateUser(self, request, context):
        resp = auth_call(self._auth.ValidateToken, auth_pb.TokenRequest(
            accessToken=request.accessToken,
        ), context)
        return user_pb2.RoleResponse(role=resp.role)

    def RefreshUserToken(self, request, context):
        resp = auth_call(self._auth.RefreshToken, auth_pb.RefreshTokenRequest(
            refreshToken=request.refreshToken,
        ), context)
        return user_pb2.RefreshUserTokenResponse(
            accessToken=resp.accessToken,
            refreshToken=resp.refreshToken,
            expiresIn=resp.expiresIn,
        )

    def SetUserRole(self, request, context):
        response = auth_call(self._auth.SetUserRole, auth_pb.SetUserRoleRequest(
            username=request.username,
            role=request.role,
        ), context)
        return user_pb2.SetUserRoleResponse(
            username=response.username,
            role=response.role,
        )


def serve() -> None:
    channel = secure_channel(AUTH_SERVICE_URL)
    auth_client = auth_pbg.AuthServiceStub(channel)

    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=10),
        interceptors=(MetricsInterceptor(REQUESTS, DURATION),),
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
