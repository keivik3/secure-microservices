import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


notifications = []


class Handler(BaseHTTPRequestHandler):
    def send_json(self, status, payload):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/health":
            return self.send_json(200, {"status": "ok"})
        if self.path == "/notifications":
            return self.send_json(200, {"count": len(notifications), "items": notifications})
        self.send_json(404, {"error": "not found"})

    def do_POST(self):
        if self.path != "/alerts":
            return self.send_json(404, {"error": "not found"})
        length = int(self.headers.get("Content-Length", "0"))
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except json.JSONDecodeError:
            return self.send_json(400, {"error": "invalid json"})
        notifications.append(payload)
        del notifications[:-100]
        print(json.dumps({
            "level": "CRITICAL",
            "security_event": "alert_notification_delivered",
            "message": "Graylog security alert notification delivered",
        }), flush=True)
        self.send_json(202, {"accepted": True})

    def log_message(self, _format, *_args):
        return


ThreadingHTTPServer(("0.0.0.0", 8080), Handler).serve_forever()
