import os
import sys
import logging
import time

import grpc
from fastapi import Depends, FastAPI, HTTPException, Query
from fastapi.responses import RedirectResponse, Response
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from google.protobuf.json_format import MessageToDict
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest
from pydantic import BaseModel, Field

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.getenv("GEN_PATH", os.path.join(BASE_DIR, "..", "..", "gen")))

from proto.repair import repair_pb2 as pb
from proto.repair import repair_pb2_grpc as pbg
from proto.user import user_pb2 as user_pb
from proto.user import user_pb2_grpc as user_pbg
from services.common.grpc_tls import secure_channel

REPAIR_SERVICE_URL = os.getenv("REPAIR_SERVICE_URL", "repair-service:50054")
USER_SERVICE_URL = os.getenv("USER_SERVICE_URL", "user-service:50053")
ENABLE_DOCS = os.getenv("ENABLE_DOCS", "false").lower() == "true"

repair_channel = secure_channel(REPAIR_SERVICE_URL)
user_channel = secure_channel(USER_SERVICE_URL)
client = pbg.RepairServiceStub(repair_channel)
user_client = user_pbg.UserServiceStub(user_channel)
logger = logging.getLogger("api.gateway")
bearer = HTTPBearer(auto_error=False)
app = FastAPI(
    title="Rail Repair API Gateway",
    docs_url="/docs" if ENABLE_DOCS else None,
    redoc_url="/redoc" if ENABLE_DOCS else None,
    openapi_url="/openapi.json" if ENABLE_DOCS else None,
)

HTTP_REQUESTS = Counter(
    "api_gateway_http_requests_total",
    "HTTP requests handled by the API Gateway.",
    ("method", "route", "status"),
)
HTTP_DURATION = Histogram(
    "api_gateway_http_request_duration_seconds",
    "HTTP request duration in seconds.",
    ("method", "route"),
)


@app.middleware("http")
async def observe_http(request, call_next):
    if request.url.path == "/metrics":
        return await call_next(request)
    started = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        route = request.scope.get("route")
        route_name = getattr(route, "path", request.url.path)
        HTTP_REQUESTS.labels(request.method, route_name, str(status)).inc()
        HTTP_DURATION.labels(request.method, route_name).observe(time.perf_counter() - started)


@app.get("/metrics", include_in_schema=False)
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


class TicketCreate(BaseModel):
    track_section: str = Field(min_length=1, max_length=200)
    defect_type: str
    description: str = Field(min_length=1, max_length=2000)
    priority: str
    reporter: str = Field(min_length=1, max_length=100)


class AssignTicket(BaseModel):
    crew: str = Field(min_length=1, max_length=200)
    planned_date: str = Field(default="", max_length=30)


class UpdateStatus(BaseModel):
    status: str
    comment: str = Field(default="", max_length=2000)


class RegisterUser(BaseModel):
    username: str = Field(min_length=3, max_length=100)
    email: str = Field(min_length=3, max_length=200)
    password: str = Field(min_length=8, max_length=200)


class LoginUser(BaseModel):
    username: str = Field(min_length=1, max_length=100)
    password: str = Field(min_length=1, max_length=200)


class SetRole(BaseModel):
    role: str


@app.get("/", include_in_schema=False)
def root():
    if ENABLE_DOCS:
        return RedirectResponse("/docs")
    return {"status": "ok"}


def validate_text(value: str, field: str) -> str:
    value = value.strip()
    if not value:
        raise HTTPException(status_code=400, detail=f"invalid {field}")
    return value


def enum_value(enum_type, value: str, field: str) -> int:
    try:
        return enum_type.Value(value.upper())
    except ValueError as error:
        allowed = [name for name in enum_type.keys() if not name.endswith("UNSPECIFIED")]
        raise HTTPException(400, f"invalid {field}; allowed: {allowed}") from error


def grpc_call(method, request):
    try:
        return method(request, timeout=20)
    except grpc.RpcError as error:
        status = {
            grpc.StatusCode.INVALID_ARGUMENT: 400,
            grpc.StatusCode.UNAUTHENTICATED: 401,
            grpc.StatusCode.PERMISSION_DENIED: 403,
            grpc.StatusCode.NOT_FOUND: 404,
            grpc.StatusCode.ALREADY_EXISTS: 409,
            grpc.StatusCode.FAILED_PRECONDITION: 409,
        }.get(error.code())
        if status is not None:
            raise HTTPException(status, error.details() or "request rejected") from error
        logger.warning("upstream RPC failed: code=%s details=%s", error.code(), error.details())
        raise HTTPException(503, "upstream service unavailable") from error


def message_json(message) -> dict:
    return MessageToDict(message, preserving_proto_field_name=True)


def list_request(status: str, priority: str, track_section: str,
                 page: int, page_size: int) -> pb.ListTicketsRequest:
    return pb.ListTicketsRequest(
        status=enum_value(pb.Status, status, "status") if status else 0,
        priority=enum_value(pb.Priority, priority, "priority") if priority else 0,
        track_section=validate_text(track_section, "track_section") if track_section else "",
        page=page,
        page_size=page_size,
    )


def role_for_token(access_token: str) -> str:
    response = grpc_call(user_client.ValidateUser, user_pb.TokenRequest(accessToken=access_token))
    if response.role not in {"viewer", "operator", "admin"}:
        raise HTTPException(403, "user has no application role")
    return response.role


def current_role(
    credentials: HTTPAuthorizationCredentials = Depends(bearer),
) -> str:
    if credentials is None:
        raise HTTPException(401, "Bearer token required", headers={"WWW-Authenticate": "Bearer"})
    return role_for_token(credentials.credentials)


def require_roles(*allowed_roles):
    def check(role: str = Depends(current_role)) -> str:
        if role not in allowed_roles:
            raise HTTPException(403, f"required role: {', '.join(allowed_roles)}")
        return role
    return check


def auth_json(response, role: str) -> dict:
    return {
        "access_token": response.accessToken,
        "refresh_token": response.refreshToken,
        "expires_in": response.expiresIn,
        "role": role,
    }


@app.get("/api/health")
def health():
    try:
        for channel in (repair_channel, user_channel):
            grpc.channel_ready_future(channel).result(timeout=2)
    except grpc.FutureTimeoutError as error:
        raise HTTPException(503, "upstream service unavailable") from error
    return {"status": "ok"}


@app.post("/api/auth/register", status_code=201)
def register_user(body: RegisterUser):
    response = grpc_call(user_client.CreateUser, user_pb.CreateUserRequest(
        username=validate_text(body.username, "username"),
        email=validate_text(body.email, "email"),
        password=body.password,
    ))
    return auth_json(response, role_for_token(response.accessToken))


@app.post("/api/auth/login")
def login_user(body: LoginUser):
    response = grpc_call(user_client.LoginUser, user_pb.UserLoginRequest(
        username=validate_text(body.username, "username"),
        password=body.password,
    ))
    return auth_json(response, role_for_token(response.accessToken))


@app.get("/api/auth/me")
def auth_me(role: str = Depends(current_role)):
    return {"role": role}


@app.post("/api/admin/users/{username}/role")
def set_user_role(username: str, body: SetRole, _role: str = Depends(require_roles("admin"))):
    response = grpc_call(user_client.SetUserRole, user_pb.SetUserRoleRequest(
        username=validate_text(username, "username"),
        role=body.role,
    ))
    return {"username": response.username, "role": response.role}


@app.post("/api/tickets", status_code=201)
def create_ticket(body: TicketCreate, _role: str = Depends(require_roles("operator", "admin"))):
    response = grpc_call(client.CreateTicket, pb.CreateTicketRequest(
        track_section=validate_text(body.track_section, "track_section"),
        defect_type=enum_value(pb.DefectType, body.defect_type, "defect_type"),
        description=validate_text(body.description, "description"),
        priority=enum_value(pb.Priority, body.priority, "priority"),
        reporter=validate_text(body.reporter, "reporter"),
    ))
    return message_json(response.ticket)


@app.get("/api/tickets")
def list_tickets(
    status: str = Query(""),
    priority: str = Query(""),
    track_section: str = Query("", max_length=200),
    page: int = Query(1, ge=1),
    page_size: int = Query(20, ge=1, le=100),
    _role: str = Depends(require_roles("viewer", "operator", "admin")),
):
    response = grpc_call(client.ListTickets, list_request(
        status, priority, track_section, page, page_size,
    ))
    return {
        "tickets": [message_json(ticket) for ticket in response.tickets],
        "total": response.total,
    }


@app.get("/api/ticket-cards")
def list_ticket_cards(
    status: str = Query(""),
    priority: str = Query(""),
    track_section: str = Query("", max_length=200),
    page: int = Query(1, ge=1),
    page_size: int = Query(20, ge=1, le=100),
    _role: str = Depends(require_roles("viewer", "operator", "admin")),
):
    response = grpc_call(client.ListTicketCards, list_request(
        status, priority, track_section, page, page_size,
    ))
    return {
        "tickets": [message_json(card) for card in response.cards],
        "total": response.total,
    }


@app.get("/api/tickets/{ticket_id}")
def get_ticket(ticket_id: int, _role: str = Depends(require_roles("viewer", "operator", "admin"))):
    response = grpc_call(client.GetTicket, pb.GetTicketRequest(id=ticket_id))
    return message_json(response.ticket)


@app.post("/api/tickets/{ticket_id}/assign")
def assign_ticket(ticket_id: int, body: AssignTicket,
                  _role: str = Depends(require_roles("operator", "admin"))):
    response = grpc_call(client.AssignTicket, pb.AssignTicketRequest(
        id=ticket_id,
        crew=validate_text(body.crew, "crew"),
        planned_date=validate_text(body.planned_date, "planned_date") if body.planned_date else "",
    ))
    return message_json(response.ticket)


@app.post("/api/tickets/{ticket_id}/status")
def update_status(ticket_id: int, body: UpdateStatus,
                  _role: str = Depends(require_roles("operator", "admin"))):
    response = grpc_call(client.UpdateTicketStatus, pb.UpdateTicketStatusRequest(
        id=ticket_id,
        status=enum_value(pb.Status, body.status, "status"),
        comment=validate_text(body.comment, "comment") if body.comment else "",
    ))
    return message_json(response.ticket)


@app.delete("/api/tickets/{ticket_id}")
def delete_ticket(ticket_id: int, _role: str = Depends(require_roles("admin"))):
    response = grpc_call(client.DeleteTicket, pb.DeleteTicketRequest(id=ticket_id))
    return {"success": response.success}
