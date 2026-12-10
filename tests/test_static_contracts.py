import pathlib
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]


def read(path: str) -> str:
    return (ROOT / path).read_text(encoding="utf-8")


class StaticContractsTest(unittest.TestCase):
    def test_public_ingress_allows_role_update(self):
        nginx = read("services/frontend/nginx.conf")
        self.assertIn("GET|HEAD|POST|DELETE", nginx)
        self.assertIn('@app.post("/api/admin/users/{username}/role")', read("services/api_gateway/main.py"))
        self.assertIn('base="http://waf:8080"', read("scripts/demo_rbac.sh"))

    def test_grpc_services_do_not_use_plaintext_transport(self):
        for path in (
            "services/api_gateway/main.py",
            "services/central_server/main.py",
            "services/user_service/main.py",
            "services/auth_service/main.py",
            "services/repair_service/main.py",
        ):
            source = read(path)
            self.assertNotIn("grpc.insecure_channel", source, path)
            self.assertNotIn("add_insecure_port", source, path)

    def test_full_demo_covers_security_monitoring(self):
        demo = read("scripts/demo.sh")
        self.assertIn("sh scripts/demo_security_monitoring.sh", demo)
        self.assertIn('CONTAINER_ENGINE:-podman', demo)

    def test_monitoring_has_waf_and_grafana_targets(self):
        prometheus = read("prometheus.yml")
        self.assertIn("job_name: waf", prometheus)
        self.assertIn("job_name: grafana", prometheus)

    def test_reliability_targets_are_documented(self):
        reliability = read("docs/reliability.md")
        for term in ("SLO", "MTTR", "MTBF", "RPO", "RTO"):
            self.assertIn(term, reliability)

    def test_swagger_enabled_in_compose(self):
        compose = read("docker-compose.yml")
        self.assertIn('ENABLE_DOCS: "true"', compose)
        for port in ("3000", "8080", "9000", "9091", "15672", "18080"):
            self.assertNotIn(f'127.0.0.1:{port}:', compose)

    def test_no_tracked_bytecode(self):
        bytecode = [p for p in ROOT.rglob("*.pyc") if ".git" not in p.parts]
        self.assertEqual([], bytecode)


if __name__ == "__main__":
    unittest.main()
