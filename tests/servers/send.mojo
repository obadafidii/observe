"""Sends a trace to the collector over https, and prints its ID."""

from observe import Tracer


def main() raises:
    comptime url = "https://localhost:4319"
    var tracer = Tracer(
        "tls-test", endpoint=url, headers={"Authorization": "Bearer test-token"}
    )
    var span = tracer.span("over https")
    span.end()
    if not tracer.flush(timeout=10):
        raise Error("the collector didn't take the trace")

    var stranger = Tracer(
        "tls-test", endpoint=url, headers={"Authorization": "Bearer wrong"}
    )
    stranger.span("without the token").end()
    _ = stranger.flush(timeout=10)
    if stranger.dropped_spans() != 1:
        raise Error("the collector took a trace with the wrong token")
    print(span.context().trace_id())
