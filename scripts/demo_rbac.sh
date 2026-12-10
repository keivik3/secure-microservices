#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

. scripts/lib/runtime.sh
set -a
. ./.env
set +a

attempt=1
while [ "$attempt" -le 30 ]; do
    if compose exec -T api-gateway python -c \
        'import urllib.request; urllib.request.urlopen("http://127.0.0.1:8000/api/health", timeout=2)' \
        >/dev/null 2>&1; then
        break
    fi
    [ "$attempt" -lt 30 ] || fail "API Gateway не готов для RBAC-теста"
    sleep 1
    attempt=$((attempt + 1))
done

printf '%s' "$KEYCLOAK_ADMIN_PASSWORD" | compose exec -T api-gateway python -c '
import json
import time
import urllib.error
import urllib.request

BASE = "http://127.0.0.1:8000"

def request(path, method="GET", data=None, token=None, base=BASE):
    body = json.dumps(data).encode() if data is not None else None
    req = urllib.request.Request(base + path, data=body, method=method)
    if body is not None:
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        response = urllib.request.urlopen(req, timeout=25)
        return response.status, json.load(response)
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            payload = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            payload = {"detail": raw.decode(errors="replace")}
        return error.code, payload

admin_password = __import__("sys").stdin.read()
status, admin = request("/api/auth/login", "POST", {
    "username": "admin",
    "password": admin_password,
})
assert status == 200 and admin["role"] == "admin", (status, admin)
admin_token = admin["access_token"]
print("[PASS] admin вошёл с ролью admin")

username = "rbac_demo_" + str(int(time.time()))
password = "RbacDemo!123"
status, viewer = request("/api/auth/register", "POST", {
    "username": username,
    "email": username + "@example.test",
    "password": password,
})
assert status == 201 and viewer["role"] == "viewer", (status, viewer)
viewer_token = viewer["access_token"]

status, _ = request("/api/tickets", token=viewer_token)
assert status == 200, status
status, _ = request("/api/tickets", "POST", {
    "track_section": "RBAC viewer",
    "defect_type": "RAIL",
    "description": "viewer не может создавать",
    "priority": "LOW",
    "reporter": username,
}, viewer_token)
assert status == 403, status
print("[PASS] viewer может читать, но не может создавать")

status, _ = request(
    f"/api/admin/users/{username}/role", "POST", {"role": "operator"}, admin_token,
    base="http://waf:8080",
)
assert status == 200, status
print("[PASS] публичный ingress пропускает назначение роли через WAF/frontend/HAProxy")
status, operator = request("/api/auth/login", "POST", {"username": username, "password": password})
assert status == 200 and operator["role"] == "operator", (status, operator)
operator_token = operator["access_token"]

status, ticket = request("/api/tickets", "POST", {
    "track_section": "RBAC operator",
    "defect_type": "RAIL",
    "description": "operator создаёт заявку",
    "priority": "LOW",
    "reporter": username,
}, operator_token)
assert status == 201, (status, ticket)
ticket_id = ticket["id"]
status, _ = request(f"/api/tickets/{ticket_id}", "DELETE", token=operator_token)
assert status == 403, status
print("[PASS] operator может создавать, но не может удалять")

status, _ = request(f"/api/admin/users/{username}/role", "POST", {"role": "admin"}, admin_token)
assert status == 200, status
status, promoted = request("/api/auth/login", "POST", {"username": username, "password": password})
assert status == 200 and promoted["role"] == "admin", (status, promoted)
status, _ = request(f"/api/tickets/{ticket_id}", "DELETE", token=promoted["access_token"])
assert status == 200, status
print("[PASS] admin может назначать роли и удалять заявки")
'

echo
echo "Итог: RBAC viewer/operator/admin работает"
