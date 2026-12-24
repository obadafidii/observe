"""Checks observe against real servers: Prometheus, Loki, Alloy, Tempo,
Grafana, a Pushgateway and an OpenTelemetry Collector.

    python tests/servers/run.py              starts them with Docker
    python tests/servers/run.py --running    uses servers that already run

It runs the examples' web service, then follows its data the way a person
does: from a dashboard to a request's trace and its logs.
"""

import base64
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT / "tests"))
from certificates import make_certificates  # noqa: E402

DEMO = ROOT / "examples/grafana"
CERTIFICATES = ROOT / "tests/servers/certificates"
BUILD = ROOT / "tests/servers/build"
COMPOSE = [
    "docker", "compose",
    "-f", str(DEMO / "docker-compose.yml"),
    "-f", str(ROOT / "tests/servers/docker-compose.yml"),
]  # fmt: skip

# By default, through Grafana, which tests its data sources too.
GRAFANA = os.environ.get("GRAFANA_URL", "http://localhost:3000")
PROXY = GRAFANA + "/api/datasources/proxy/uid/"
PROMETHEUS = os.environ.get("PROMETHEUS_URL", PROXY + "prometheus")
LOKI = os.environ.get("LOKI_URL", PROXY + "loki")
TEMPO = os.environ.get("TEMPO_URL", PROXY + "tempo")
PUSHGATEWAY = "http://localhost:9091"
WINDOW = 120


def get(url, **parameters):
    if parameters:
        url += "?" + urllib.parse.urlencode(parameters)
    request = urllib.request.Request(url, headers={"Accept": "application/json"})
    with urllib.request.urlopen(request, timeout=10) as response:
        return json.load(response)


def wait_for(name, check, seconds=90):
    """Repeats a check until it returns something, and returns that."""
    deadline = time.monotonic() + seconds
    problem = "it returned nothing"
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                print("pass", name, flush=True)
                return result
            problem = "it returned nothing"
        except urllib.error.HTTPError as error:
            problem = f"{error}: {error.read()[:300]!r}"
        except (OSError, KeyError, ValueError) as error:
            problem = repr(error)
        time.sleep(1)
    raise SystemExit(f"FAILED {name}: {problem}")


def query_panels(file, job):
    """Returns each query of a generated dashboard, as Grafana sends it."""
    dashboard = json.loads(file.read_text())
    for panel in dashboard["panels"]:
        for target in panel.get("targets", []):
            query = target["expr"]
            for name, value in (
                ("$__rate_interval", "20s"),
                ("$__auto", "30s"),
                ("$job", job),
                ("$instance", ".+"),
                ("$search", ""),
            ):
                query = query.replace(name, value)
            yield panel["title"], target["datasource"]["type"], query


def run_query(kind, query):
    now = time.time()
    if kind == "loki":
        return get(
            LOKI + "/loki/api/v1/query_range",
            query=query,
            start=int((now - WINDOW) * 1e9),
            end=int(now * 1e9),
            step=30,
        )["data"]["result"]
    return get(PROMETHEUS + "/api/v1/query", query=query)["data"]["result"]


def check_rules():
    groups = get(PROMETHEUS + "/api/v1/rules")["data"]["groups"]
    rules = [rule for group in groups for rule in group["rules"]]
    bad = [rule["name"] for rule in rules if rule["health"] == "err"]
    if bad:
        raise SystemExit(f"FAILED alerts: {bad} can't be evaluated")
    return rules and all(rule["health"] == "ok" for rule in rules)


def find_dot(metric="shop_http_request_duration_seconds_bucket"):
    """Returns a request that a dashboard shows as a dot, once it had the time
    to reach every server."""
    now = time.time()
    series = get(
        PROMETHEUS + "/api/v1/query_exemplars",
        query=metric,
        start=now - WINDOW,
        end=now - 15,
    )["data"]
    dots = [dot for one in series for dot in one["exemplars"]]
    return max(dots, key=lambda dot: dot["timestamp"], default=None)


def get_spans(trace_id):
    trace = get(f"{TEMPO}/api/v2/traces/{trace_id}").get("trace", {})
    return [
        span
        for resource in trace.get("resourceSpans", [])
        for scope in resource["scopeSpans"]
        for span in scope["spans"]
    ]


def check_sending():
    """Follows a service that isn't scraped, but sends to the collector."""
    for title, kind, query in query_panels(BUILD / "sending.json", "sending"):
        wait_for(f"sent: {title!r} shows data", lambda: run_query(kind, query))
    rules = (BUILD / "sending.rules.yml").read_text()
    for line in rules.splitlines():
        if line.strip().startswith("expr: "):
            query = json.loads(line.split("expr: ", 1)[1])
            assert run_query("prometheus", query) is not None
            if "absent" in query:
                assert not run_query("prometheus", query), query
    levels = {
        series["metric"]["detected_level"]
        for series in run_query(
            "loki",
            "sum by (detected_level)"
            ' (count_over_time({service_name="sending"} [30s]))',
        )
    }
    assert levels == {"info", "warn"}, levels
    for metric in ("send_request_duration_seconds_bucket", "send_query_duration_seconds"):
        dot = wait_for(f"sent: {metric} has dots", lambda: find_dot(metric))
        trace_id = dot["labels"]["trace_id"]
        spans = wait_for("sent: a dot leads to its trace", lambda: get_spans(trace_id))
        assert spans[0]["events"][0]["name"] == "checked", spans
        # The header of the span itself, so that it's its own neighbor.
        assert spans[0]["links"][0]["spanId"] == spans[0]["spanId"], spans
        assert spans[0]["links"][0]["traceId"] == spans[0]["traceId"], spans
        wait_for(
            "sent: a dot leads to its logs",
            lambda: run_query(
                "loki", f'{{service_name=~".+"}} | trace_id="{trace_id}"'
            ),
        )


def check():
    if "GRAFANA_URL" in os.environ or "PROMETHEUS_URL" not in os.environ:
        wait_for("Grafana starts", lambda: get(GRAFANA + "/api/health"))
        wait_for(
            "Grafana loads the dashboard",
            lambda: get(GRAFANA + "/api/dashboards/uid/observe-demo-shop"),
        )
    wait_for(
        "Prometheus scrapes the service",
        lambda: run_query("prometheus", 'up{job="demo"} == 1'),
    )
    for title, kind, query in query_panels(DEMO / "dashboards/demo.json", "demo"):
        wait_for(f"{title!r} shows data", lambda: run_query(kind, query))
    wait_for("the alerts can be evaluated", check_rules)

    dot = wait_for("the dashboard has dots", find_dot)
    trace_id = dot["labels"]["trace_id"]
    spans = wait_for("a dot leads to its trace", lambda: get_spans(trace_id))
    names = {span["name"] for span in spans}
    ids = {base64.b64decode(span["spanId"]).hex() for span in spans}
    assert "render" in names, names
    assert dot["labels"]["span_id"] in ids, (dot, ids)
    wait_for(
        "a dot leads to its logs",
        lambda: run_query("loki", f'{{service_name="demo"}} | trace_id="{trace_id}"'),
    )

    check_sending()

    subprocess.run([BUILD / "batch_job", PUSHGATEWAY], check=True)
    metrics = PUSHGATEWAY + "/api/v1/metrics"
    groups = wait_for("the Pushgateway has the job", lambda: get(metrics)["data"])
    assert groups[0]["labels"] == {"job": "backup", "instance": "db1"}, groups
    assert groups[0]["push_time_seconds"], groups
    assert "backup_duration_seconds" in groups[0], groups

    # The collector gets this over https, and passes it on to Tempo.
    environment = {**os.environ, "SSL_CERT_FILE": str(CERTIFICATES / "ca.pem")}
    trace_id = wait_for(
        "the collector takes traces over https",
        lambda: subprocess.run(
            [BUILD / "send"], env=environment, stdout=subprocess.PIPE, text=True
        ).stdout.strip(),
    )
    spans = wait_for("they arrive whole", lambda: get_spans(trace_id))
    assert [span["name"] for span in spans] == ["over https"], spans


def main():
    BUILD.mkdir(exist_ok=True)
    for source in ("examples/http_server", "examples/batch_job", "tests/servers/send",
                   "tests/servers/sending"):
        subprocess.run(
            ["mojo", "build", "-I", ".", f"{source}.mojo",
             "-o", str(BUILD / Path(source).name)],
            cwd=ROOT, check=True,
        )  # fmt: skip
    subprocess.run([BUILD / "sending", "generate", BUILD], check=True)
    is_running = "--running" in sys.argv
    if not is_running:
        CERTIFICATES.mkdir(exist_ok=True)
        make_certificates(CERTIFICATES)
        for file in CERTIFICATES.iterdir():
            file.chmod(0o644)  # The collector's user isn't this one.

    # First, since it creates the folder of the logs.
    service = subprocess.Popen(
        [BUILD / "http_server"], cwd=ROOT, stdout=subprocess.DEVNULL
    )
    environment = {**os.environ, "SSL_CERT_FILE": str(CERTIFICATES / "ca.pem")}
    sending = subprocess.Popen([BUILD / "sending"], env=environment)
    is_good = False
    try:
        if not is_running:
            subprocess.run([*COMPOSE, "up", "--detach", "--quiet-pull"], check=True)
        check()
        assert service.poll() is None, "the service crashed"
        assert sending.poll() is None, "the service that sends crashed"
        is_good = True
    finally:
        service.kill()
        sending.kill()
        if not is_running:
            if not is_good:
                subprocess.run([*COMPOSE, "logs", "--tail", "40"])
            subprocess.run([*COMPOSE, "down", "--volumes"])


if __name__ == "__main__":
    main()
