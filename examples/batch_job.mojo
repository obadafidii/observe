"""A pretend backup job, which pushes its result to the Pushgateway at
http://localhost:9091, or at the address in the first argument."""

from std.sys import argv
from std.time import sleep

from observe import Gauge, Pusher, Registry


def main() raises:
    var url = String(argv()[1]) if len(argv()) > 1 else "http://localhost:9091"
    var registry = Registry()
    var duration = Gauge(
        "backup_duration_seconds", "How long it took.", registry=registry
    )
    var finished = Gauge(
        "backup_last_success_timestamp_seconds",
        "When it last succeeded.",
        registry=registry,
    )

    with duration.time():
        sleep(0.2)
    finished.set_to_current_time()

    var pusher = Pusher(url, job="backup", registry=registry)
    pusher.group_by("instance", "db1")
    pusher.push()
    print("pushed to", url)
