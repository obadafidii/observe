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


def check(name, url, find, seconds=90, **parameters):
    """Waits until `find` finds something in the JSON that the URL answers."""
    if parameters:
        url += "?" + urllib.parse.urlencode(parameters)
    deadline = time.monotonic() + seconds
    while True:
        found = None
        try:
            with urllib.request.urlopen(url, timeout=10) as response:
                answer = response.read().decode()
            found = find(json.loads(answer))
        except urllib.error.HTTPError as error:
            answer = f"{error}: {error.read().decode(errors='replace')}"
        except OSError as error:
            answer = repr(error)
        except (KeyError, TypeError, ValueError):
            pass  # It isn't what `find` expects. The message below shows it.
        if found:
            print("pass", name, flush=True)
            return
        assert time.monotonic() < deadline, f"{name}: {url} answered: {answer}"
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
            if found := re.match(r"Your dashboard: (http://[^/]+)/d/([^/?]+)", line):
                break
        else:
            raise AssertionError("the demo ended")
        grafana, uid = found.groups()
        sources = f"{grafana}/api/datasources/proxy/uid"

        check(
            "the address shows the dashboard",
            f"{grafana}/api/dashboards/uid/{uid}",
            lambda answer: answer["dashboard"]["title"] == "Shop"
            and answer["dashboard"]["panels"],
            seconds=0,
        )
        check(
            "metrics arrive",
            f"{sources}/prometheus/api/v1/query",
            lambda answer: answer["data"]["result"],
            query='rate(http_request_duration_seconds_count{job="shop"}[1m]) > 0',
        )
        check(
            "logs arrive",
            f"{sources}/loki/loki/api/v1/query_range",
            lambda answer: answer["data"]["result"],
            query='{service_name="shop"}',
        )
        check(
            "traces arrive",
            f"{sources}/tempo/api/search",
            lambda answer: answer["traces"],
            q='{resource.service.name="shop"}',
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
