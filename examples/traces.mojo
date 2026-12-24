"""One trace, which shows where the time went in a request.

It needs Tempo or a collector on port 4318. `examples/grafana` has one:

    docker compose -f examples/grafana/docker-compose.yml up
    pixi run mojo run -I . examples/traces.mojo

Then open http://localhost:3000/explore, choose Tempo, and paste the ID.
"""

from std.time import sleep

from observe import Span, Tracer


def load_cart(request: Span) raises:
    # A step inside the request. `client` says that it waits for something
    # else, a database here.
    with request.child("SELECT cart", kind=.client) as query:
        sleep(0.02)
        query.set("rows", 3)


def main() raises:
    var tracer = Tracer("checkout")

    # The `traceparent` header of a real request would continue its trace.
    with tracer.span("POST /orders", traceparent="") as request:
        load_cart(request)
        with request.child("render"):
            sleep(0.01)
        request.set("order.id", 42)
        print("trace", request.context().trace_id())

    if not tracer.flush():
        print("nothing takes traces at port 4318")
