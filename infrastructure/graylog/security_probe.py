import json
import os
import socket
import time


def parse_targets(value):
    targets = []
    for item in value.split(","):
        service, address = item.split("=", 1)
        host, port = address.rsplit(":", 1)
        targets.append((service, host, int(port)))
    return targets


targets = parse_targets(os.environ["SECURITY_PROBE_TARGETS"])
interval = int(os.getenv("SECURITY_PROBE_INTERVAL", "5"))
states = {}

while True:
    for service, host, port in targets:
        try:
            with socket.create_connection((host, port), timeout=2):
                available = True
        except OSError:
            available = False

        if states.get(service, True) and not available:
            print(json.dumps({
                "level": "CRITICAL",
                "security_event": "component_unavailable",
                "service": service,
                "message": f"SECURITY_ALERT component unavailable: {service}",
            }), flush=True)
        elif states.get(service) is False and available:
            print(json.dumps({
                "level": "INFO",
                "security_event": "component_recovered",
                "service": service,
                "message": f"Component recovered: {service}",
            }), flush=True)
        states[service] = available
    time.sleep(interval)
