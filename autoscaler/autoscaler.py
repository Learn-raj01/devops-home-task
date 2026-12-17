import json
import logging
import os
import sys
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from typing import Any, Dict, List, Optional

import docker
from docker.errors import APIError, NotFound
import requests


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        payload: Dict[str, Any] = {
            "ts": datetime.now(timezone.utc).isoformat(),
            "level": record.levelname.lower(),
            "msg": record.getMessage(),
        }
        if hasattr(record, "decision") and isinstance(record.decision, dict):
            payload.update(record.decision)
        return json.dumps(payload, separators=(",", ":"))


def setup_logger() -> logging.Logger:
    logger = logging.getLogger("autoscaler")
    logger.setLevel(logging.INFO)
    logger.handlers.clear()
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    logger.addHandler(handler)
    logger.propagate = False
    return logger


def env_int(name: str, default: int) -> int:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    return int(raw.strip())


def env_float(name: str, default: float) -> float:
    raw = os.getenv(name)
    if raw is None or raw.strip() == "":
        return default
    return float(raw.strip())


class MetricsState:
    def __init__(self, desired: int, running: int) -> None:
        self.lock = Lock()
        self.desired_replicas = desired
        self.running_replicas = running
        self.scale_out_count = 0
        self.scale_in_count = 0
        self.self_heal_count = 0
        self.last_metric_value = 0.0

    def update_state(
        self,
        desired: int,
        running: int,
        metric_value: float,
        scaled_out: bool = False,
        scaled_in: bool = False,
        self_healed: int = 0,
    ) -> None:
        with self.lock:
            self.desired_replicas = desired
            self.running_replicas = running
            self.last_metric_value = metric_value
            if scaled_out:
                self.scale_out_count += 1
            if scaled_in:
                self.scale_in_count += 1
            if self_healed > 0:
                self.self_heal_count += self_healed

    def render_prometheus(self) -> str:
        with self.lock:
            lines = [
                "# HELP autoscaler_desired_replicas Target number of app replicas.",
                "# TYPE autoscaler_desired_replicas gauge",
                f"autoscaler_desired_replicas {self.desired_replicas}",
                "# HELP autoscaler_running_replicas Current number of running app replicas.",
                "# TYPE autoscaler_running_replicas gauge",
                f"autoscaler_running_replicas {self.running_replicas}",
                "# HELP autoscaler_last_metric_value Latest observed scaling signal value.",
                "# TYPE autoscaler_last_metric_value gauge",
                f"autoscaler_last_metric_value {self.last_metric_value}",
                "# HELP autoscaler_scale_out_total Total scale-out actions.",
                "# TYPE autoscaler_scale_out_total counter",
                f"autoscaler_scale_out_total {self.scale_out_count}",
                "# HELP autoscaler_scale_in_total Total scale-in actions.",
                "# TYPE autoscaler_scale_in_total counter",
                f"autoscaler_scale_in_total {self.scale_in_count}",
                "# HELP autoscaler_self_heal_total Total replaced or missing replicas.",
                "# TYPE autoscaler_self_heal_total counter",
                f"autoscaler_self_heal_total {self.self_heal_count}",
            ]
        return "\n".join(lines) + "\n"


def start_metrics_server(port: int, state: MetricsState, logger: logging.Logger) -> None:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if self.path == "/metrics":
                body = state.render_prometheus().encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            elif self.path == "/health":
                body = b'{"status":"ok"}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            else:
                self.send_response(404)
                self.end_headers()

        def log_message(self, format: str, *args: Any) -> None:
            return

    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    logger.info("metrics_server_started", extra={"decision": {"port": port}})
    server.serve_forever()


class Autoscaler:
    def __init__(self, logger: logging.Logger) -> None:
        self.logger = logger
        self.prom_url = os.getenv("PROMETHEUS_URL", "http://prometheus:9090").rstrip("/")
        self.compose_project = os.getenv("COMPOSE_PROJECT_NAME", "devops-takehome")
        self.service_name = os.getenv("TARGET_SERVICE", "app")
        self.network_name = os.getenv("DOCKER_NETWORK", "platform_net")
        self.app_image = os.getenv("APP_IMAGE", "devops-app:0.1.0")
        self.app_version = os.getenv("APP_VERSION", "0.1.0")
        self.app_port = os.getenv("APP_PORT", "8080")

        self.min_replicas = env_int("MIN_REPLICAS", 2)
        self.max_replicas = env_int("MAX_REPLICAS", 6)
        self.poll_interval_sec = env_int("POLL_INTERVAL_SEC", 5)
        self.scale_out_windows = env_int("SCALE_OUT_WINDOWS", 2)
        self.scale_in_quiet_windows = env_int("SCALE_IN_QUIET_WINDOWS", 6)
        self.cooldown_sec = env_int("COOLDOWN_SEC", 20)
        self.stop_timeout_sec = env_int("STOP_TIMEOUT_SEC", 20)

        # Metric mode: "cpu_ratio" (0.0 to 1.0 per container) or "req_rate" (requests/sec per replica)
        self.metric_mode = os.getenv("SCALING_METRIC", "cpu_ratio").strip()
        self.scale_out_threshold = env_float("SCALE_OUT_THRESHOLD", 0.50)
        self.scale_in_threshold = env_float("SCALE_IN_THRESHOLD", 0.15)

        if self.min_replicas < 1:
            self.min_replicas = 1
        if self.max_replicas < self.min_replicas:
            self.max_replicas = self.min_replicas

        self.docker_client = docker.from_env()
        self.desired = self.min_replicas
        self.high_streak = 0
        self.low_streak = 0
        self.last_scale_time = 0.0
        self.metrics = MetricsState(self.desired, self.min_replicas)

    def _app_containers(self) -> List[Any]:
        filters = {
            "label": [
                f"com.docker.compose.project={self.compose_project}",
                f"com.docker.compose.service={self.service_name}",
            ]
        }
        containers = self.docker_client.containers.list(all=True, filters=filters)
        # Sort deterministically by container name/id
        return sorted(containers, key=lambda c: c.name or c.id)

    def _running_containers(self, containers: List[Any]) -> List[Any]:
        running = []
        for c in containers:
            try:
                c.reload()
                if c.status == "running":
                    running.append(c)
            except NotFound:
                continue
        return running

    def _build_container_spec(self, index: int) -> Dict[str, Any]:
        # Template container if at least one exists so labels/env/network stay consistent
        name = f"{self.compose_project}-{self.service_name}-auto-{int(time.time())}-{index}"
        labels = {
            "com.docker.compose.project": self.compose_project,
            "com.docker.compose.service": self.service_name,
            "managed-by": "autoscaler",
            "traefik.enable": "true",
            "traefik.http.routers.app.rule": "PathPrefix(`/`)",
            "traefik.http.routers.app.entrypoints": "web",
            f"traefik.http.services.app.loadbalancer.server.port": str(self.app_port),
            "traefik.http.services.app.loadbalancer.healthcheck.path": "/health",
            "traefik.http.services.app.loadbalancer.healthcheck.interval": "5s",
            "traefik.http.services.app.loadbalancer.healthcheck.timeout": "2s",
        }
        env = {
            "PORT": str(self.app_port),
            "APP_VERSION": self.app_version,
            "SHUTDOWN_TIMEOUT_SEC": os.getenv("SHUTDOWN_TIMEOUT_SEC", "15"),
            "MAX_WORK_MS": os.getenv("MAX_WORK_MS", "2000"),
        }
        return {
            "image": self.app_image,
            "name": name,
            "detach": True,
            "environment": env,
            "labels": labels,
            "network": self.network_name,
            "restart_policy": {"Name": "unless-stopped"},
        }

    def _start_replicas(self, count: int) -> int:
        started = 0
        for i in range(count):
            spec = self._build_container_spec(i)
            try:
                self.docker_client.containers.run(**spec)
                started += 1
            except APIError as exc:
                self.logger.error(
                    "start_replica_failed",
                    extra={"decision": {"error": str(exc), "image": self.app_image}},
                )
        return started

    def _stop_one_replica(self, running: List[Any]) -> bool:
        if not running:
            return False
        # Prefer stopping an autoscaler-created container first so original compose replicas stay predictable
        target = None
        for c in reversed(running):
            if (c.labels or {}).get("managed-by") == "autoscaler":
                target = c
                break
        if target is None:
            target = running[-1]

        try:
            target.stop(timeout=self.stop_timeout_sec)
            try:
                target.remove(v=True)
            except NotFound:
                pass
            return True
        except (NotFound, APIError) as exc:
            self.logger.error(
                "stop_replica_failed",
                extra={"decision": {"container": target.name, "error": str(exc)}},
            )
            return False

    def _query_prometheus(self, promql: str) -> Optional[float]:
        try:
            resp = requests.get(
                f"{self.prom_url}/api/v1/query",
                params={"query": promql},
                timeout=3,
            )
            resp.raise_for_status()
            data = resp.json()
            if data.get("status") != "success":
                return None
            result = data.get("data", {}).get("result", [])
            if not result:
                return None
            val_str = result[0].get("value", [None, None])[1]
            if val_str is None:
                return None
            val = float(val_str)
            if val != val or val in (float("inf"), float("-inf")):
                return None
            return val
        except Exception:
            return None

    def _get_metric_per_replica(self, running_count: int) -> Optional[float]:
        if running_count <= 0:
            return None
        if self.metric_mode == "req_rate":
            q = (
                f'sum(rate(app_http_requests_total{{path!="/metrics"}}[30s])) '
                f'/ {running_count}'
            )
            return self._query_prometheus(q)

        # Default: average CPU cores used per running app container over 30s
        q = (
            f'sum(rate(container_cpu_usage_seconds_total{{container_label_com_docker_compose_service="{self.service_name}",container_label_com_docker_compose_project="{self.compose_project}"}}[30s])) '
            f'/ {running_count}'
        )
        return self._query_prometheus(q)

    def _reconcile_running(self, running: List[Any], target: int) -> int:
        # Remove exited/dead containers with our labels so they don't pile up
        for c in self._app_containers():
            if c.status in ("exited", "dead"):
                try:
                    c.remove(v=True)
                except NotFound:
                    pass

        current = len(running)
        if current < target:
            return self._start_replicas(target - current)
        if current > target:
            stopped = 0
            while len(running) - stopped > target:
                if not self._stop_one_replica(running):
                    break
                stopped += 1
        return 0

    def tick(self) -> None:
        now = time.monotonic()
        all_containers = self._app_containers()
        running = self._running_containers(all_containers)
        running_count = len(running)

        # Self-heal immediately if running count is below desired (or below min_replicas)
        healed = 0
        effective_min = max(self.min_replicas, self.desired)
        if running_count < self.min_replicas:
            self.desired = max(self.desired, self.min_replicas)
            healed = self._start_replicas(self.min_replicas - running_count)
            running = self._running_containers(self._app_containers())
            running_count = len(running)
            self.last_scale_time = now
            self.logger.info(
                "autoscaler_decision",
                extra={
                    "decision": {
                        "action": "self_heal",
                        "reason": "running_below_min_replicas",
                        "desired_replicas": self.desired,
                        "running_replicas": running_count,
                        "restarted": healed,
                    }
                },
            )
            self.metrics.update_state(
                self.desired, running_count, self.metrics.last_metric_value, self_healed=healed
            )
            return

        if running_count < self.desired:
            healed = self._start_replicas(self.desired - running_count)
            running = self._running_containers(self._app_containers())
            running_count = len(running)
            self.last_scale_time = now
            self.logger.info(
                "autoscaler_decision",
                extra={
                    "decision": {
                        "action": "self_heal",
                        "reason": "running_below_desired_replicas",
                        "desired_replicas": self.desired,
                        "running_replicas": running_count,
                        "restarted": healed,
                    }
                },
            )
            self.metrics.update_state(
                self.desired, running_count, self.metrics.last_metric_value, self_healed=healed
            )
            return

        metric_val = self._get_metric_per_replica(running_count)
        if metric_val is None:
            self.logger.info(
                "autoscaler_decision",
                extra={
                    "decision": {
                        "action": "hold",
                        "reason": "metric_unavailable",
                        "desired_replicas": self.desired,
                        "running_replicas": running_count,
                    }
                },
            )
            self.metrics.update_state(self.desired, running_count, 0.0)
            return

        if metric_val >= self.scale_out_threshold:
            self.high_streak += 1
            self.low_streak = 0
        elif metric_val <= self.scale_in_threshold:
            self.low_streak += 1
            self.high_streak = 0
        else:
            self.high_streak = 0
            self.low_streak = 0

        in_cooldown = (now - self.last_scale_time) < self.cooldown_sec
        action = "hold"
        reason = "within_thresholds_or_waiting"
        scaled_out = False
        scaled_in = False

        if in_cooldown:
            reason = f"cooldown_active ({int(self.cooldown_sec - (now - self.last_scale_time))}s_remaining)"
        elif self.high_streak >= self.scale_out_windows and self.desired < self.max_replicas:
            self.desired = min(self.max_replicas, self.desired + 1)
            self.high_streak = 0
            self.low_streak = 0
            self.last_scale_time = now
            action = "scale_out"
            reason = f"metric_{metric_val:.4f}>={self.scale_out_threshold}"
            scaled_out = True
            self._reconcile_running(running, self.desired)
        elif self.low_streak >= self.scale_in_quiet_windows and self.desired > self.min_replicas:
            self.desired = max(self.min_replicas, self.desired - 1)
            self.low_streak = 0
            self.high_streak = 0
            self.last_scale_time = now
            action = "scale_in"
            reason = f"metric_{metric_val:.4f}<={self.scale_in_threshold}_quiet_{self.scale_in_quiet_windows}_windows"
            scaled_in = True
            self._reconcile_running(running, self.desired)
        elif running_count != self.desired:
            self._reconcile_running(running, self.desired)

        running = self._running_containers(self._app_containers())
        running_count = len(running)

        self.logger.info(
            "autoscaler_decision",
            extra={
                "decision": {
                    "action": action,
                    "reason": reason,
                    "metric_mode": self.metric_mode,
                    "metric_value": round(metric_val, 4),
                    "high_streak": self.high_streak,
                    "low_streak": self.low_streak,
                    "desired_replicas": self.desired,
                    "running_replicas": running_count,
                    "min_replicas": self.min_replicas,
                    "max_replicas": self.max_replicas,
                }
            },
        )
        self.metrics.update_state(
            self.desired,
            running_count,
            metric_val,
            scaled_out=scaled_out,
            scaled_in=scaled_in,
        )

    def run(self) -> None:
        self.logger.info(
            "autoscaler_starting",
            extra={
                "decision": {
                    "min_replicas": self.min_replicas,
                    "max_replicas": self.max_replicas,
                    "poll_interval_sec": self.poll_interval_sec,
                    "scale_out_windows": self.scale_out_windows,
                    "scale_in_quiet_windows": self.scale_in_quiet_windows,
                    "cooldown_sec": self.cooldown_sec,
                    "metric_mode": self.metric_mode,
                    "scale_out_threshold": self.scale_out_threshold,
                    "scale_in_threshold": self.scale_in_threshold,
                }
            },
        )
        while True:
            try:
                self.tick()
            except Exception as exc:
                self.logger.error(
                    "autoscaler_tick_error",
                    extra={"decision": {"error": str(exc)}},
                )
            time.sleep(self.poll_interval_sec)


def main() -> None:
    logger = setup_logger()
    metrics_port = env_int("AUTOSCALER_METRICS_PORT", 9100)
    scaler = Autoscaler(logger)
    from threading import Thread

    t = Thread(target=start_metrics_server, args=(metrics_port, scaler.metrics, logger), daemon=True)
    t.start()
    scaler.run()


if __name__ == "__main__":
    main()