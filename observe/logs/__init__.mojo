"""Structured logs: lines of JSON, or OTLP.

A `Logger` writes one JSON object per line, to the standard output, the
standard error or a file:

```mojo
from observe import Logger

var log = Logger("checkout")
log.info("order placed", order_id=42, total=9.99)
log.error("payment failed", order_id=42, error=String(error))
```

```json
{"time":"2026-12-24T00:21:00.123456Z","level":"info","msg":"order placed","service":"checkout","order_id":42,"total":9.99}
```

- The levels are `debug()`, `info()`, `warning()` and `error()`. Pass
  `level=.debug` to write them all; the default is `.info`.
- `with_fields(user=7)` returns a logger that adds a field to every line.
- Loggers are safe to use from any thread, and never raise. A line that can't
  be written is dropped.
- Don't log passwords, tokens or personal data. Nothing is removed for you.

## Send logs to Loki

There are two ways, and dashboards work with both:

- A collector reads the lines and sends them to Loki.
  [config.alloy](../examples/grafana/config.alloy) does that with Grafana
  Alloy. Logs that aren't sent yet survive a crash of your service.
- The logger sends them itself, as OTLP over HTTP:

  ```mojo
  var log = Logger.otlp("checkout")  # to localhost, or OTEL_EXPORTER_OTLP_ENDPOINT
  ```

  A thread does that once a second, so your code never waits for it. Pass
  `stream=.stdout` to write the lines as well. Loki itself takes OTLP too,
  without a collector: pass `endpoint="http://localhost:3100/otlp"`.

## Follow a request

`log.with_trace(context)` adds the ID of a [trace](traces.md) to every line, to
find all the logs of one request.
"""

from .logger import Logger, LogLevel, LogStream
