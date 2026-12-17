import logging
import os
import sys
from concurrent import futures

import grpc
from grpc_reflection.v1alpha import reflection
from keycloak import KeycloakAdmin, KeycloakOpenID
from keycloak.exceptions import KeycloakAuthenticationError, KeycloakError
from prometheus_client import Counter, Histogram, start_http_server

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.getenv("GEN_PATH", os.path.join(BASE_DIR, "..", "..", "gen")))

from proto.auth import auth_pb2, auth_pb2_grpc
from services.common.grpc_metrics import MetricsInterceptor
from services.common.grpc_tls import add_secure_port

logging.basicConfig(
    level=logging.INFO,
    format='{"ts": "%(asctime)s", "level": "%(levelname)s", "logger": "%(name)s", "msg": "%(message)s"}',
)
logger = logging.getLogger("auth.service")

PORT = int(os.getenv("PORT", "8081"))
METRICS_PORT = int(os.getenv("METRICS_PORT", "8012"))
KEYCLOAK_URL = os.getenv("KEYCLOAK_URL", "http://keycloak:8080")
KEYCLOAK_REALM = os.getenv("KEYCLOAK_REALM", "master")
KEYCLOAK_CLIENT_ID = os.getenv("KEYCLOAK_CLIENT_ID", "my_app")
KEYCLOAK_CLIENT_SECRET = os.getenv("KEYCLOAK_CLIENT_SECRET", "")
APP_ROLES = {
    "admin": "rail-admin",
    "operator": "rail-operator",
    "viewer": "rail-viewer",
}

REQUESTS = Counter(
    "auth_grpc_requests_total",
    "gRPC requests handled by Auth Service.",
    ("method", "status"),
)
DURATION = Histogram(
    "auth_grpc_request_duration_seconds",
    "Auth Service gRPC request duration in seconds.",
    ("method",),
)


if not KEYCLOAK_CLIENT_SECRET:
    logger.warning("KEYCLOAK_CLIENT_SECRET не задан — RegisterUser/ValidateToken не будут работать")

openid = KeycloakOpenID(
    server_url=KEYCLOAK_URL,
    client_id=KEYCLOAK_CLIENT_ID,
    realm_name=KEYCLOAK_REALM,
    client_secret_key=KEYCLOAK_CLIENT_SECRET,
)


def _admin() -> KeycloakAdmin:
    return KeycloakAdmin(
        server_url=KEYCLOAK_URL,
        realm_name=KEYCLOAK_REALM,
        user_realm_name="master",
        client_id=KEYCLOAK_CLIENT_ID,
        client_secret_key=KEYCLOAK_CLIENT_SECRET,
    )


def _abort(context, code, msg):
    logger.error("%s: %s", code, msg)
    context.abort(code, msg)


class AuthService(auth_pb2_grpc.AuthServiceServicer):

    def Login(self, request, context):
        try:
            token = openid.token(request.username, request.password)
        except KeycloakAuthenticationError:
            return _abort(context, grpc.StatusCode.UNAUTHENTICATED, "неверный логин или пароль")
        except KeycloakError as e:
            return _abort(context, grpc.StatusCode.UNAVAILABLE, f"Keycloak недоступен: {e}")
        logger.info("login ok: %s", request.username)
        return auth_pb2.TokenResponse(
            accessToken=token["access_token"],
            refreshToken=token.get("refresh_token", ""),
            expiresIn=int(token.get("expires_in", 0)),
        )

    def RegisterUser(self, request, context):
        if not request.username or not request.password:
            return _abort(context, grpc.StatusCode.INVALID_ARGUMENT,
                          "username и password обязательны")
        try:
            admin = _admin()
            user_id = admin.create_user({
                "username": request.username,
                "email": request.email,
                "enabled": True,
            })
            admin.set_user_password(user_id, request.password, temporary=False)
            admin.assign_realm_roles(user_id, [admin.get_realm_role(APP_ROLES["viewer"])])
        except KeycloakError as e:
            if e.response_code == 409:
                return _abort(context, grpc.StatusCode.ALREADY_EXISTS,
                              f"пользователь '{request.username}' уже существует")
            if e.response_code == 400:
                message = ("логин содержит недопустимые символы"
                           if "error-username-invalid-character" in str(e)
                           else "некорректные данные пользователя")
                return _abort(context, grpc.StatusCode.INVALID_ARGUMENT, message)
            return _abort(context, grpc.StatusCode.UNAVAILABLE, f"ошибка Keycloak: {e}")
        logger.info("пользователь создан: %s (%s)", request.username, user_id)
        try:
            token = openid.token(request.username, request.password)
        except KeycloakError as e:
            return _abort(context, grpc.StatusCode.INTERNAL, f"пользователь создан, но вход не удался: {e}")
        return auth_pb2.TokenResponse(
            accessToken=token["access_token"],
            refreshToken=token.get("refresh_token", ""),
            expiresIn=int(token.get("expires_in", 0)),
        )

    def ValidateToken(self, request, context):
        try:
            info = openid.introspect(request.accessToken)
        except KeycloakError as e:
            return _abort(context, grpc.StatusCode.UNAVAILABLE, f"Keycloak недоступен: {e}")
        if not info.get("active"):
            logger.info("токен неактивен")
            return auth_pb2.RoleResponse(role="guest", authorized=False)
        roles = set((info.get("realm_access") or {}).get("roles") or [])
        role = next((name for name, keycloak_role in APP_ROLES.items()
                     if keycloak_role in roles), "guest")
        logger.info("токен валиден, роль: %s", role)
        return auth_pb2.RoleResponse(role=role, authorized=role != "guest")

    def RefreshToken(self, request, context):
        if not request.refreshToken:
            return _abort(context, grpc.StatusCode.INVALID_ARGUMENT, "refreshToken обязателен")
        try:
            token = openid.refresh_token(request.refreshToken)
        except KeycloakAuthenticationError:
            return _abort(context, grpc.StatusCode.UNAUTHENTICATED, "refresh-токен недействителен")
        except KeycloakError as e:
            return _abort(context, grpc.StatusCode.UNAVAILABLE, f"Keycloak недоступен: {e}")
        logger.info("refresh ok")
        return auth_pb2.TokenResponse(
            accessToken=token["access_token"],
            refreshToken=token.get("refresh_token", ""),
            expiresIn=int(token.get("expires_in", 0)),
        )

    def SetUserRole(self, request, context):
        if request.role not in APP_ROLES:
            return _abort(context, grpc.StatusCode.INVALID_ARGUMENT,
                          f"недопустимая роль: {request.role}")
        try:
            admin = _admin()
            user_id = admin.get_user_id(request.username)
            if user_id is None:
                return _abort(context, grpc.StatusCode.NOT_FOUND,
                              f"пользователь '{request.username}' не найден")
            current_roles = [role for role in admin.get_realm_roles_of_user(user_id)
                             if role["name"] in APP_ROLES.values()]
            if current_roles:
                admin.delete_realm_roles_of_user(user_id, current_roles)
            admin.assign_realm_roles(user_id, [admin.get_realm_role(APP_ROLES[request.role])])
        except KeycloakError as error:
            return _abort(context, grpc.StatusCode.UNAVAILABLE,
                          f"ошибка Keycloak: {error}")
        logger.info("роль пользователя %s изменена на %s", request.username, request.role)
        return auth_pb2.SetUserRoleResponse(username=request.username, role=request.role)


def serve() -> None:
    server = grpc.server(
        futures.ThreadPoolExecutor(max_workers=10),
        interceptors=(MetricsInterceptor(REQUESTS, DURATION),),
    )
    auth_pb2_grpc.add_AuthServiceServicer_to_server(AuthService(), server)
    reflection.enable_server_reflection(
        (
            auth_pb2.DESCRIPTOR.services_by_name["AuthService"].full_name,
            reflection.SERVICE_NAME,
        ),
        server,
    )
    add_secure_port(server, f"[::]:{PORT}")
    logger.info("auth-service: gRPC на :%d, Keycloak: %s (realm %s)",
                PORT, KEYCLOAK_URL, KEYCLOAK_REALM)
    start_http_server(METRICS_PORT)
    logger.info("метрики Prometheus на :%d/metrics", METRICS_PORT)
    server.start()
    server.wait_for_termination()


if __name__ == "__main__":
    serve()
