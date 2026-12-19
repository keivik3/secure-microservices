import http from "k6/http";
import { check } from "k6";
import { Counter } from "k6/metrics";

const firstReplica = new Counter("backend_api_gateway_1");
const secondReplica = new Counter("backend_api_gateway_2");
const unexpectedBackend = new Counter("unexpected_backend");

export const options = {
  scenarios: {
    balanced_load: {
      executor: "constant-arrival-rate",
      rate: 20,
      timeUnit: "1s",
      duration: "10s",
      preAllocatedVUs: 10,
      maxVUs: 20,
    },
  },
  thresholds: {
    http_req_failed: ["rate<0.01"],
    http_req_duration: ["p(95)<1000"],
    http_reqs: ["count>=190"],
    backend_api_gateway_1: ["count>0"],
    backend_api_gateway_2: ["count>0"],
    unexpected_backend: ["count==0"],
  },
};

export default function () {
  const response = http.get("http://haproxy:8000/api/health");
  const backend = response.headers["X-Backend-Server"];

  check(response, { "HTTP 200": (result) => result.status === 200 });
  if (backend === "api-gateway-1") firstReplica.add(1);
  else if (backend === "api-gateway-2") secondReplica.add(1);
  else unexpectedBackend.add(1);
}
