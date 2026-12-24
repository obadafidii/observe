"""A flare server with metrics, logs and traces on every route.

Run it, send it some requests, then open http://localhost:9100/metrics:

    curl localhost:8080/
    curl localhost:8080/users/42
    curl localhost:8080/broken
"""

from std.time import sleep

from flare.http import HttpServer, Request, Response, Router, not_found, ok
from flare.net import SocketAddr
from observe import MetricsServer, Span

from telemetry import Telemetry


def home(req: Request, span: Span) raises -> Response:
    return ok("hello")


def get_user(req: Request, span: Span) raises -> Response:
    var id = req.param("id")
    span.set("user.id", id)
    # A step of its own in the trace.
    with span.child("SELECT user", kind=.client):
        sleep(0.005)
    return ok("user " + id)


def broken(req: Request, span: Span) raises -> Response:
    raise Error("the database is down")


def missing(req: Request, span: Span) raises -> Response:
    return not_found(req.url)


def main() raises:
    var telemetry = Telemetry("shop")

    var router = Router()
    router.get("/", telemetry.route("/", home))
    router.get("/users/:id", telemetry.route("/users/:id", get_user))
    router.get("/broken", telemetry.route("/broken", broken))
    # One name for every address that doesn't exist.
    router.fallback(telemetry.route("unmatched", missing))

    # On a port of its own, so the public can't read your metrics.
    var metrics = MetricsServer(port=9100)
    print("http://localhost:", metrics.port(), "/metrics", sep="")

    var server = HttpServer.bind(SocketAddr.localhost(8080))
    server.serve(router^, num_workers=4)
    metrics^.stop()
