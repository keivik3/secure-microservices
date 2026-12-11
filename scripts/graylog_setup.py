#!/usr/bin/env python3
import base64
import json
import os
import ssl
import time
import urllib.error
import urllib.request


BASE_URL = os.getenv("GRAYLOG_URL", "https://127.0.0.1:9447/api")
PASSWORD = os.environ["GRAYLOG_PASSWORD"]
CA_FILE = os.getenv("GRAYLOG_CA_FILE", ".tls/ca.crt")
SSL_CONTEXT = ssl.create_default_context(cafile=CA_FILE) if CA_FILE else None
ALL_MESSAGES = "000000000000000000000001"
ALL_EVENTS = "000000000000000000000002"


def request(path, method="GET", payload=None):
    body = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BASE_URL + path, data=body, method=method)
    credentials = base64.b64encode(f"admin:{PASSWORD}".encode()).decode()
    req.add_header("Authorization", "Basic " + credentials)
    req.add_header("Accept", "application/json")
    req.add_header("X-Requested-By", "security-monitoring-setup")
    if body is not None:
        req.add_header("Content-Type", "application/json")
    for attempt in range(10):
        try:
            with urllib.request.urlopen(req, timeout=30, context=SSL_CONTEXT) as response:
                data = response.read()
                return json.loads(data) if data else {}
        except urllib.error.HTTPError as error:
            details = error.read().decode(errors="replace")
            if error.code not in {502, 503, 504} or attempt == 9:
                raise RuntimeError(f"{method} {path}: HTTP {error.code}: {details}") from error
        except urllib.error.URLError:
            if attempt == 9:
                raise
        time.sleep(2)


def find(items, title):
    return next((item for item in items if item.get("title") == title), None)


def contains(actual, expected):
    if isinstance(expected, dict):
        return isinstance(actual, dict) and all(
            key in actual and contains(actual[key], value)
            for key, value in expected.items()
        )
    if isinstance(expected, list):
        return (
            isinstance(actual, list)
            and len(actual) == len(expected)
            and all(contains(left, right) for left, right in zip(actual, expected))
        )
    return actual == expected


def ensure_input():
    title = "Container logs GELF TCP"
    existing = find(request("/system/inputs").get("inputs", []), title)
    if existing:
        return existing["id"]
    response = request("/system/inputs", "POST", {
        "title": title,
        "type": "org.graylog2.inputs.gelf.tcp.GELFTCPInput",
        "global": True,
        "configuration": {
            "bind_address": "0.0.0.0",
            "port": 12201,
            "recv_buffer_size": 1048576,
            "number_worker_threads": 2,
            "tls_enable": False,
            "tcp_keepalive": True,
            "max_message_size": 2097152,
            "use_null_delimiter": True,
            "decompress_size_limit": 8388608,
        },
    })
    return response["id"]


def ensure_url_allowlist():
    config = request("/system/urlallowlist")
    value = "http://security-alert-receiver:8080/alerts"
    if any(entry.get("value") == value for entry in config.get("entries", [])):
        return
    config.setdefault("entries", []).append({
        "id": "security-alert-receiver",
        "title": "Security alert receiver",
        "value": value,
        "type": "literal",
    })
    request("/system/urlallowlist", "PUT", config)


def ensure_notification():
    title = "Security alert webhook"
    items = request("/events/notifications?page=1&per_page=100").get("notifications", [])
    existing = find(items, title)
    if existing:
        return existing["id"]
    response = request("/events/notifications", "POST", {
        "entity": {
            "title": title,
            "description": "Delivers critical security alerts to the local receiver",
            "config": {
                "type": "http-notification-v2",
                "url": "http://security-alert-receiver:8080/alerts",
                "method": "POST",
                "content_type": "JSON",
                "time_zone": "UTC",
                "headers": None,
                "body_template": None,
                "skip_tls_verification": False,
            },
        },
        "share_request": {},
    })
    return response["id"]


def event_payload(title, description, priority, query, threshold, tags, notification_id=None):
    notifications = []
    if notification_id:
        notifications.append({
            "notification_id": notification_id,
            "notification_parameters": None,
        })
    return {
        "entity": {
            "title": title,
            "description": description,
            "priority": priority,
            "alert": bool(notification_id),
            "config": {
                "type": "aggregation-v1",
                "query": query,
                "query_parameters": [],
                "streams": [ALL_MESSAGES],
                "stream_categories": [],
                "filters": [],
                "group_by": [],
                "series": [{"type": "count", "id": "count", "field": None}],
                "conditions": {
                    "expression": {
                        "expr": ">=",
                        "left": {"expr": "number-ref", "ref": "count"},
                        "right": {"expr": "number", "value": threshold},
                    }
                },
                "search_within_ms": 30000,
                "execute_every_ms": 5000,
                "use_cron_scheduling": False,
                "event_limit": 100,
            },
            "field_spec": {},
            "key_spec": [],
            "notification_settings": {"grace_period_ms": 30000, "backlog_size": 10},
            "notifications": notifications,
            "storage": [{"type": "persist-to-streams-v1", "streams": [ALL_EVENTS]}],
            "tags": tags,
            "state": "ENABLED",
        },
        "share_request": {},
    }


def ensure_event(title, payload):
    items = request("/events/definitions?page=1&per_page=100").get("event_definitions", [])
    existing = find(items, title)
    if existing:
        entity = payload["entity"]
        if contains(existing, entity):
            return existing["id"]
        entity["id"] = existing["id"]
        request(f"/events/definitions/{existing['id']}", "PUT", entity)
        return existing["id"]
    return request("/events/definitions", "POST", payload)["id"]


input_id = ensure_input()
ensure_url_allowlist()
notification_id = ensure_notification()
alert_id = ensure_event("Component unavailable", event_payload(
    "Component unavailable",
    "A component probe reported that a service is unavailable",
    5,
    "security_event:component_unavailable",
    1,
    ["security", "alert", "availability"],
    notification_id,
))
warning_id = ensure_event("Repeated failed logins", event_payload(
    "Repeated failed logins",
    "At least three failed authentication requests in 30 seconds",
    3,
    'service:auth-service AND message:"StatusCode.UNAUTHENTICATED"',
    3,
    ["security", "warning", "authentication"],
))

print(json.dumps({
    "input_id": input_id,
    "notification_id": notification_id,
    "alert_definition_id": alert_id,
    "warning_definition_id": warning_id,
}))
