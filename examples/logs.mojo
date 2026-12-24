"""Logs as lines of JSON, for a collector to send to Loki.

    pixi run mojo run -I . examples/logs.mojo
"""

from observe import Logger, TraceContext


def main() raises:
    var log = Logger("checkout")
    log.info("service started", port=8080)
    # Not written, unless you pass `level=.debug`.
    log.debug("cache warmed", entries=512)

    # Every line of one request has its trace ID and its user.
    var request_log = log.with_trace(TraceContext()).with_fields(user="ada")
    request_log.info("order placed", order_id=42, total=9.99, gift=True)
    try:
        raise Error("card declined")
    except error:
        request_log.error("payment failed", error=String(error))
