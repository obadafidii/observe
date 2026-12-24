"""Sends one push to the address in the first argument, for `run.py`."""

from std.sys import argv

from observe import Gauge, Pusher, Registry


def main() raises:
    var registry = Registry()
    # More than one TLS record, to test those too.
    for i in range(1000):
        Gauge(String("g", i), "x" * 60, registry=registry).set(Float64(i))
    var pusher = Pusher(String(argv()[1]), job="tls", registry=registry)
    pusher.basic_auth("user", "pass")
    try:
        pusher.push()
        print("ok")
    except error:
        print(error)
