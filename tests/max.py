"""Checks the dashboard for MAX.

    python tests/max.py names    every metric in it exists in MAX
    python tests/max.py          shows it in a real Grafana, which needs Docker

The files in tests/max are what MAX 26.7 and 26.8 serve, with the names,
labels and buckets of their own code but made-up requests.
"""

import http.server
import json
import re
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FOLDER = ROOT / "max"
GPU = {
    "DCGM_FI_DEV_GPU_UTIL": 93,
    "DCGM_FI_DEV_FB_USED": 70000,
    "DCGM_FI_DEV_FB_FREE": 10000,
    "DCGM_FI_DEV_POWER_USAGE": 512.5,
    "DCGM_FI_DEV_GPU_TEMP": 61,
}


def check_names():
    text = (FOLDER / "dashboard.json").read_text()
    text += (FOLDER / "alerts.yml").read_text()
    used = set(re.findall(r"\b(max_\w+|maxserve_\w+)\{", text))
    assert len(used) > 30, used
    served = set()
    for version in ("26.7", "26.8"):
        lines = (ROOT / f"tests/max/{version}.txt").read_text().splitlines()
        served |= {re.match(r"\w+", x)[0] for x in lines if x[0] != "#"}
    missing = used - served
    # 26.8 added this one.
    missing.discard("maxserve_time_to_first_token_by_prompt_length_milliseconds_bucket")
    assert not missing, f"MAX has no {sorted(missing)}"
    print(f"pass all {len(used)} names exist in MAX")


def serve(port, write):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; version=0.0.4")
            self.end_headers()
            self.wfile.write(write().encode())

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("", port), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()


def growing(text, start=time.monotonic()):
    """Returns the metrics with counters that have grown since the start."""
    factor = 1 + (time.monotonic() - start) / 10
    out = []
    for line in text.splitlines():
        series, _, value = line.rpartition(" ")
        if re.match(r"\w+_(total|bucket|count|sum)\b", line):
            line = f"{series} {int(float(value) * factor)}"
        out.append(line)
    return "\n".join(out) + "\n"


def write_gpu():
    labels = 'gpu="0",modelName="NVIDIA H100",Hostname="node"'
    return "".join(f"{name}{{{labels}}} {value}\n" for name, value in GPU.items())


def get(url, **parameters):
    if parameters:
        url += "?" + urllib.parse.urlencode(parameters)
    with urllib.request.urlopen(url, timeout=10) as response:
        return json.load(response)


def wait_for(name, find, seconds=120):
    deadline = time.monotonic() + seconds
    while True:
        try:
            found = problem = find()
        except (OSError, KeyError) as error:
            found, problem = None, repr(error)
        if found:
            print("pass", name, flush=True)
            return found
        assert time.monotonic() < deadline, f"{name}: {problem}"
        time.sleep(1)


def check_grafana(compose):
    port = subprocess.run(
        [*compose, "port", "grafana", "3000"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    grafana = f"http://{port}"
    dashboard = wait_for(
        "Grafana has the dashboard",
        lambda: get(f"{grafana}/api/dashboards/uid/observe-max")["dashboard"],
    )

    def query(expr):
        for name, value in {
            "$job": "max",
            "$instance": ".+",
            "$gpu_host": ".+",
            "$__rate_interval": "1m",
        }.items():
            expr = expr.replace(name, value)
        return get(
            f"{grafana}/api/datasources/proxy/uid/prometheus/api/v1/query",
            query=expr,
        )["data"]["result"]

    for panel in dashboard["panels"]:
        for target in panel.get("targets", []):
            if "gpu_id" in target["legendFormat"]:
                continue  # AMD's.
            wait_for(
                f"{panel['title']!r} shows data {target['legendFormat']}",
                lambda: query(target["expr"]),
            )


def main():
    check_names()
    if "names" in sys.argv:
        return
    text = (ROOT / "tests/max/26.8.txt").read_text()
    serve(8001, lambda: growing(text))
    serve(9400, write_gpu)
    compose = ["docker", "compose", "-f", str(FOLDER / "docker-compose.yml")]
    try:
        subprocess.run([*compose, "up", "-d"], check=True)
        check_grafana(compose)
    except BaseException:
        subprocess.run([*compose, "logs", "--tail", "40"])
        raise
    finally:
        subprocess.run([*compose, "down", "--volumes"], check=True)


main()
