"""Runs `examples/demo` against the real Grafana, and checks what people see.
It needs Docker."""

import json
import os
import re
import signal
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def containers():
    return set(
        subprocess.run(
            ["docker", "ps", "--all", "--quiet"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.split()
    )


def get(url, **parameters):
    if parameters:
        url += "?" + urllib.parse.urlencode(parameters)
    with urllib.request.urlopen(url, timeout=10) as response:
        return json.load(response)


def wait_for(name, find, seconds=90):
    deadline = time.monotonic() + seconds
    while True:
        try:
            found = find()
        except urllib.error.URLError as error:
            found, problem = None, error
        else:
            problem = found
        if found:
            print("pass", name, flush=True)
            return
        assert time.monotonic() < deadline, f"{name}: {problem}"
        time.sleep(1)


def main():
    before = containers()
    demo = subprocess.Popen(
        ["bash", "examples/demo/run.sh"],
        cwd=ROOT,
        env={**os.environ, "CI": "true"},
        stdout=subprocess.PIPE,
        text=True,
    )
    try:
        for line in demo.stdout:
            print(line, end="", flush=True)
            if found := re.match(r"Your dashboard: (http://[^/]+)/", line):
                break
        else:
            raise AssertionError("the demo ended")
        grafana = found[1]
        sources = f"{grafana}/api/datasources/proxy/uid"

        home = get(f"{grafana}/api/dashboards/home")
        assert home["dashboard"]["title"] == "Shop", home
        print("pass Grafana opens on the dashboard")
        wait_for(
            "metrics arrive",
            lambda: get(
                f"{sources}/prometheus/api/v1/query",
                query='rate(http_request_duration_seconds_count{job="shop"}[1m]) > 0',
            )["data"]["result"],
        )
        wait_for(
            "logs arrive",
            lambda: get(
                f"{sources}/loki/loki/api/v1/query_range",
                query='{service_name="shop"}',
            )["data"]["result"],
        )
        wait_for(
            "traces arrive",
            lambda: get(
                f"{sources}/tempo/api/search",
                q='{resource.service.name="shop"}',
            ).get("traces"),
        )
        demo.send_signal(signal.SIGINT)
        assert demo.wait(30) == 0, demo.returncode
        assert containers() == before, "the container is still there"
        print("pass Ctrl+C cleans up")
    finally:
        if demo.poll() is None:
            demo.terminate()
            demo.wait(30)


main()
