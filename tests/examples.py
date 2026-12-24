"""Runs the examples, and checks what they do.

python tests/examples.py          all but flare's
python tests/examples.py flare    only flare's, which needs flare
"""

import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
requests = []


class Handler(http.server.BaseHTTPRequestHandler):
    """Stands in for a collector and a Pushgateway."""

    def do_POST(self):
        size = int(self.headers["Content-Length"])
        requests.append((self.path, self.rfile.read(size)))
        self.send_response(200)
        self.end_headers()

    do_PUT = do_POST

    def log_message(self, *args):
        pass


def build(example, folder, *flags):
    program = f"{folder}/{Path(example).stem}"
    subprocess.run(
        ["mojo", "build", "-I", ".", *flags, f"examples/{example}.mojo", "-o", program],
        cwd=ROOT,
        check=True,
    )
    return program


def get(url, seconds=10):
    """Waits for a server, and returns its status and answer."""
    deadline = time.monotonic() + seconds
    while True:
        try:
            with urllib.request.urlopen(url, timeout=5) as response:
                return response.status, response.read().decode()
        except urllib.error.HTTPError as error:
            return error.code, error.read().decode()
        except OSError:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.1)


def spans():
    return [
        span
        for path, body in requests
        if path == "/v1/traces"
        for span in json.loads(body)["resourceSpans"][0]["scopeSpans"][0]["spans"]
    ]


def check_small_ones(folder, collector):
    environment = {**os.environ, "OTEL_EXPORTER_OTLP_ENDPOINT": collector}

    def run(example, *args):
        return subprocess.run(
            [build(example, folder), *args], cwd=folder, env=environment,
            check=True, capture_output=True, text=True, timeout=60,
        ).stdout  # fmt: skip

    lines = [json.loads(line) for line in run("logs").splitlines()]
    assert [line["level"] for line in lines] == ["info", "info", "error"], lines
    assert lines[1]["trace_id"] == lines[2]["trace_id"], lines
    print("pass logs")

    run("dashboards")
    dashboard = json.loads(Path(folder, "checkout.json").read_text())
    assert len(dashboard["panels"]) > 5, dashboard
    assert "http_request_duration_seconds" in Path(
        folder, "checkout.rules.yml"
    ).read_text()
    print("pass dashboards")

    output = run("traces")
    assert [span["name"] for span in spans()] == [
        "SELECT cart", "render", "POST /orders",
    ], spans()  # fmt: skip
    assert output.strip() == "trace " + spans()[0]["traceId"], output
    print("pass traces")

    requests.clear()
    lines = [json.loads(line) for line in run("otlp").splitlines()]
    assert [line["number"] for line in lines] == [1, 2, 3, 4, 5], lines
    assert len(spans()) == 10, spans()
    sent = {path: json.loads(body) for path, body in requests}
    metrics = sent["/v1/metrics"]["resourceMetrics"][0]["scopeMetrics"][0]
    values = {m["name"]: m for m in metrics["metrics"]}
    assert values["orders_total"]["sum"]["dataPoints"][0]["asDouble"] == 5, values
    logs = sent["/v1/logs"]["resourceLogs"][0]["scopeLogs"][0]["logRecords"]
    assert logs[-1]["traceId"] == lines[-1]["trace_id"], logs
    print("pass otlp")

    run("batch_job", collector)
    assert requests[-1][0] == "/metrics/job/backup/instance/db1", requests[-1]
    print("pass batch_job")

    server = subprocess.Popen([build("metrics", folder)])
    try:
        get("http://localhost:9100/metrics")
        time.sleep(0.5)
        _, page = get("http://localhost:9100/metrics")
    finally:
        server.kill()
        server.wait()
    for part in ('jobs_total{result="ok"}', "jobs_waiting ", 'kind="upload"'):
        assert part in page, page
    print("pass metrics")


def check_flare(folder, collector):
    program = build("flare/server", folder, "-I", "examples/flare")
    environment = {**os.environ, "OTEL_EXPORTER_OTLP_ENDPOINT": collector}
    server = subprocess.Popen(
        [program], env=environment, stdout=subprocess.PIPE, text=True
    )
    try:
        base = "http://localhost:8080"
        assert get(base + "/") == (200, "hello")
        assert get(base + "/users/42") == (200, "user 42")
        assert get(base + "/broken")[0] == 500
        assert get(base + "/nowhere")[0] == 404
        _, page = get("http://localhost:9100/metrics")
        time.sleep(3)
    finally:
        server.kill()
    logs = server.communicate()[0].splitlines()
    for route, status in (
        ("/", 200), ("/users/:id", 200), ("/broken", 500), ("unmatched", 404),
    ):  # fmt: skip
        labels = f'method="GET",route="{route}",status="{status}"'
        assert f"http_requests_total{{{labels}}} 1\n" in page, page
    names = sorted(span["name"] for span in spans())
    assert names == [
        "GET /", "GET /broken", "GET /users/:id", "GET unmatched", "SELECT user",
    ], names  # fmt: skip
    records = [json.loads(line) for line in logs if line.startswith("{")]
    assert len(records) == 4, logs
    print("pass flare")


def main():
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    collector = f"http://127.0.0.1:{server.server_port}"
    with tempfile.TemporaryDirectory() as folder:
        if sys.argv[1:] == ["flare"]:
            check_flare(folder, collector)
        else:
            check_small_ones(folder, collector)


if __name__ == "__main__":
    main()
