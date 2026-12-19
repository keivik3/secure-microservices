import pathlib
import re
import subprocess
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
COMPOSE_FILES = (
    "docker-compose.yml",
    "compose.monitoring.yml",
    "compose.security.yml",
    "compose.ha.yml",
    "compose.load.yml",
)


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


def compose_source() -> str:
    return "\n".join(read(path) for path in COMPOSE_FILES)


class StaticContractsTest(unittest.TestCase):
    def test_public_ingress_allows_role_update(self):
        nginx = read("services/frontend/nginx.conf")
        self.assertIn("GET|HEAD|POST|DELETE", nginx)
        gateway = read("services/api_gateway/main.py")
        self.assertIn('@app.post("/api/admin/users/{username}/role")', gateway)
        self.assertNotIn('@app.put("/api/admin/users/{username}/role")', gateway)
        rbac_demo = read("scripts/demo_rbac.sh")
        self.assertIn('base="http://waf:8080"', rbac_demo)
        self.assertNotIn('"PUT"', rbac_demo)
        frontend = read("services/frontend/index.html") + read("services/frontend/app.js")
        self.assertNotIn("Создать viewer", frontend)
        self.assertNotIn("ролью viewer", frontend)

    def test_user_messages_hide_internal_details(self):
        gateway = read("services/api_gateway/main.py")
        for text in (
            "error.details()",
            "invalid {field}",
            "required role",
            "Bearer token required",
            "upstream service unavailable",
        ):
            self.assertNotIn(text, gateway)
        self.assertIn("RequestValidationError", gateway)
        self.assertIn("GRPC_ERRORS", gateway)

        frontend = read("services/frontend/index.html") + read("services/frontend/app.js")
        for text in ("RBAC", "inspector_demo", "HTTP ${response.status}", "Роль: ${state.role}"):
            self.assertNotIn(text, frontend)
        self.assertIn('viewer: "Читатель"', frontend)

    def test_grpc_services_do_not_use_plaintext_transport(self):
        for path in (
            "services/api_gateway/main.py",
            "services/user_service/main.py",
            "services/auth_service/main.py",
            "services/repair_service/main.py",
        ):
            source = read(path)
            self.assertNotIn("grpc.insecure_channel", source, path)
            self.assertNotIn("add_insecure_port", source, path)
        for path in (
            "services/auth_service/main.py",
            "services/user_service/main.py",
            "services/repair_service/main.py",
        ):
            source = read(path)
            self.assertIn("from services.common.grpc_metrics import GrpcInterceptor", source)
            self.assertIn("interceptors=(GrpcInterceptor(REQUESTS, DURATION),)", source)
            self.assertNotIn("class GrpcInterceptor", source)

    def test_user_service_preserves_auth_error_codes(self):
        source = read("services/user_service/main.py")
        self.assertNotIn("def auth_call", source)
        interceptor = read("services/common/grpc_metrics.py")
        self.assertIn("context.abort(status, error.details()", interceptor)
        self.assertIn("if context.code() is None:", interceptor)

    def test_gateway_connects_directly_to_domain_services(self):
        gateway = read("services/api_gateway/main.py")
        self.assertIn('REPAIR_SERVICE_URL = os.getenv', gateway)
        self.assertIn('USER_SERVICE_URL = os.getenv', gateway)
        self.assertIn("repair_channel = secure_channel(REPAIR_SERVICE_URL)", gateway)
        self.assertIn("user_channel = secure_channel(USER_SERVICE_URL)", gateway)
        self.assertNotIn("central-server", compose_source())
        self.assertNotIn("central-server", read("prometheus.yml"))
        self.assertNotIn("central_grpc", read("infrastructure/grafana/dashboards/application.json"))
        self.assertEqual([], list((ROOT / "services/central_server").glob("*")))

    def test_full_demo_covers_security_monitoring(self):
        demo = read("scripts/demo.sh")
        self.assertIn("sh scripts/demo_security_monitoring.sh", demo)
        self.assertIn('CONTAINER_ENGINE:-podman', demo)
        self.assertIn("stop_security_profile", demo)
        for stage in range(1, 11):
            self.assertIn(f"Этап {stage}/10", demo)
        self.assertNotRegex(demo, r"\d+/14")
        security_demo = read("scripts/demo_security_monitoring.sh")
        self.assertIn("event_processor_state", security_demo)
        self.assertIn("аутентификация готова", security_demo)
        self.assertIn("State.OOMKilled", security_demo)

    def test_graylog_has_enough_heap_for_web_ui(self):
        self.assertIn("GRAYLOG_SERVER_JAVA_OPTS: -Xms256m -Xmx256m", read("compose.security.yml"))

    def test_data_services_have_memory_bounds(self):
        compose = compose_source()
        self.assertGreaterEqual(compose.count("shared_buffers=64MB"), 2)
        self.assertEqual(compose.count("max_connections=30"), 1)
        self.assertNotIn("max_connections=30", read("compose.ha.yml"))
        self.assertIn(
            "vm_memory_high_watermark.absolute = 256MiB",
            read("infrastructure/rabbitmq/rabbitmq-ha.conf"),
        )
        self.assertIn("retries: 60", read("compose.ha.yml"))
        self.assertIn("retries: 90", read("compose.ha.yml"))
        self.assertIn("start_period: 30s", read("compose.ha.yml"))

    def test_simple_start_and_stop(self):
        start = read("scripts/start.sh")
        for script in ("init_env.sh", "init_tls.sh", "keycloak-setup.sh"):
            self.assertIn(f"sh scripts/{script}", start)
        self.assertIn("COMPOSE_PROFILES=security-monitoring", start)
        self.assertNotIn("podman machine", start)
        self.assertIn("compose down --remove-orphans", start)
        self.assertIn("compose up -d --build", start)
        self.assertIn("graylog_setup.py", start)
        self.assertIn("retry 30 2 auth_ready", start)
        self.assertIn("container image prune -a -f", start)
        self.assertNotIn("container system prune", start)
        self.assertNotIn("--volumes", start)
        self.assertIn("compose restart graylog", start)
        self.assertIn("retry 60 3 graylog_ready", start)
        self.assertIn("WAF/API не готовы", start)
        stop = read("scripts/stop.sh")
        self.assertIn('container ps -q --filter', stop)
        self.assertIn("container stop $ids", stop)
        self.assertNotIn("compose.sh down", stop)
        readme = read("README.md")
        self.assertIn("sh scripts/start.sh docker", readme)
        self.assertIn("sh scripts/start.sh podman", readme)

    def test_full_demo_follows_methodical_order(self):
        demo = read("scripts/demo.sh")
        steps = (
            "sh scripts/demo_product.sh",
            "sh scripts/check_network.sh",
            "sh scripts/demo_backup_restore.sh",
            "sh scripts/demo_ha.sh",
            "sh scripts/demo_load_balancing.sh",
            "sh scripts/demo_rbac.sh",
            "sh scripts/demo_acl.sh",
            "sh scripts/demo_tls.sh",
            "sh scripts/demo_waf.sh",
            "sh scripts/demo_monitoring.sh",
            "sh scripts/demo_security_monitoring.sh",
        )
        positions = [demo.index(step) for step in steps]
        self.assertEqual(sorted(positions), positions)

    def test_defense_guide_covers_every_stage(self):
        guide = read("docs/DEFENSE.md")
        for stage in range(1, 11):
            self.assertRegex(guide, rf"(?m)^## Этап {stage}\. ")
        frontend = read("services/frontend/index.html")
        self.assertNotIn("http://127.0.0.1:9091", frontend)
        self.assertIn("https://127.0.0.1:9444/", frontend)

    def test_monitoring_has_waf_and_grafana_targets(self):
        prometheus = read("prometheus.yml")
        self.assertIn("job_name: waf", prometheus)
        self.assertIn("job_name: grafana", prometheus)
        self.assertIn("job_name: security-components", prometheus)
        compose = compose_source()
        self.assertIn('cluster.routing.allocation.disk.threshold_enabled: "false"', compose)
        self.assertNotIn("rslave", compose)

    def test_compose_profiles_are_split(self):
        base = read("docker-compose.yml")
        self.assertNotIn("  graylog:", base)
        self.assertNotIn("  postgres-standby:", base)
        self.assertNotIn("  load-test:", base)
        self.assertNotIn("  prometheus:", base)
        self.assertIn("  prometheus:", read("compose.monitoring.yml"))
        self.assertIn("  graylog:", read("compose.security.yml"))
        self.assertIn("  postgres-standby:", read("compose.ha.yml"))
        self.assertIn("  rabbitmq-2:", read("compose.ha.yml"))
        self.assertNotIn('profiles: ["ha-demo"]', read("compose.ha.yml"))
        self.assertIn("  load-test:", read("compose.load.yml"))
        runtime = read("scripts/lib/runtime.sh")
        for path in COMPOSE_FILES:
            self.assertIn(f"-f {path}", runtime)

    def test_data_plane_rejects_plaintext(self):
        compose = read("docker-compose.yml")
        self.assertNotIn("enabled_plugins", compose)
        self.assertFalse((ROOT / "infrastructure/rabbitmq/enabled_plugins").exists())
        self.assertIn("hostnossl all", read("infrastructure/postgres/pg_hba.conf"))
        self.assertIn('--tls-port', compose)
        rabbitmq = read("infrastructure/rabbitmq/rabbitmq-ha.conf")
        self.assertIn("listeners.tcp = none", rabbitmq)
        self.assertIn("cluster_formation", rabbitmq)
        self.assertIn("-m 600", read("infrastructure/rabbitmq/entrypoint.sh"))

    def test_postgres_failover_is_automatic(self):
        demo = read("scripts/demo_ha.sh")
        standby = read("infrastructure/postgres/standby-entrypoint.sh")
        self.assertNotIn("pg_ctl -D /var/lib/postgresql/data promote", demo)
        self.assertIn("promote -w", standby)
        self.assertIn("pg_control_system()", standby)
        self.assertIn("pg_controldata", standby)

    def test_load_demo_waits_for_both_backends(self):
        demo = read("scripts/demo_load_balancing.sh")
        self.assertIn("balancer_ready", demo)
        self.assertIn("--no-deps load-test", demo)
        self.assertIn('http_reqs: ["count>=190"]', read("tests/load/load-test.js"))

    def test_graylog_demo_recreates_event_definitions(self):
        setup = read("scripts/graylog_setup.py")
        self.assertIn('request(f"/events/definitions/{existing[\'id\']}", "DELETE")', setup)

    def test_application_uses_ha_data_services(self):
        compose = read("docker-compose.yml")
        self.assertIn("POSTGRES_HOSTS: postgres,postgres-standby", compose)
        self.assertEqual(2, compose.count("RABBITMQ_HOSTS: rabbitmq,rabbitmq-2,rabbitmq-3"))
        events = read("services/repair_service/events.py")
        notifications = read("services/notification_service/main.py")
        self.assertIn('arguments={"x-queue-type": "quorum"}', events)
        self.assertIn('arguments={"x-queue-type": "quorum"}', notifications)
        self.assertIn("confirm_delivery()", events)
        self.assertNotIn("ha-client", compose_source())

    def test_reliability_targets_are_documented(self):
        reliability = read("docs/reliability.md")
        for term in ("SLO", "MTTR", "MTBF", "RPO", "RTO"):
            self.assertIn(term, reliability)

    def test_swagger_enabled_in_compose(self):
        compose = read("docker-compose.yml")
        self.assertIn('ENABLE_DOCS: "true"', compose)
        for port in ("3000", "8080", "9000", "9091", "15672", "18080"):
            self.assertNotIn(f'127.0.0.1:{port}:', compose)

    def test_redis_is_bounded_and_authenticated(self):
        compose = read("docker-compose.yml")
        self.assertIn("--maxmemory-policy", compose)
        self.assertIn("allkeys-lru", compose)
        self.assertIn("REDIS_PASSWORD", compose)

    def test_env_example_covers_required_compose_secrets(self):
        required = set(re.findall(r"\$\{([A-Z_]+):\?", compose_source()))
        example = {
            line.split("=", 1)[0]
            for line in read(".env.example").splitlines()
            if line and not line.startswith("#")
        }
        self.assertEqual(set(), required - example)

    def test_no_tracked_bytecode(self):
        tracked = subprocess.check_output(
            ["git", "ls-files"], cwd=ROOT, text=True,
        ).splitlines()
        bytecode = [path for path in tracked if "__pycache__" in path or path.endswith(".pyc")]
        self.assertEqual([], bytecode)


if __name__ == "__main__":
    unittest.main()
