# Logs

Lines of JSON, or OTLP.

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

## Reference

### `Logger`

Writes structured logs, as one JSON object per line.

```mojo
var log = Logger("checkout")
log.info("order placed", order_id=42, total=9.99)
```

That prints:

```json
{"time":"2026-12-24T00:21:00.123456Z","level":"info","msg":"order placed",
"service":"checkout","order_id":42,"total":9.99}
```

A collector such as Grafana Alloy sends the lines to Loki, or
`Logger.otlp()` sends them from here. Loggers are safe to use from any
thread, and logging never raises: a line that can't be written, because
the disk is full for example, is dropped.

#### `Logger()`

```mojo
Logger(service: String, *, level: LogLevel = .info, stream: LogStream = .stdout)
```

Creates a logger that writes to the standard output or error.

- `service`: The name of your service. Use the name of its job in Prometheus, so that a `Dashboard` finds the logs.
- `level`: The least serious level to write.
- `stream`: Where to write.

```mojo
Logger(service: String, *, path: String, level: LogLevel = .info)
```

Creates a logger that adds to the end of a file.

- `service`: The name of your service. Use the name of its job in Prometheus, so that a `Dashboard` finds the logs.
- `path`: The file, which is created if it doesn't exist.
- `level`: The least serious level to write.

**Raises:** if the file can't be opened.

#### `otlp()`

```mojo
otlp(
    service: String,
    *,
    endpoint: String = "",
    headers: Dict[String, String] = {},
    level: LogLevel = .info,
    stream: LogStream = .none,
) -> Self
```

Creates a logger that sends to a collector or to Loki, as OTLP over HTTP.

A thread sends the logs about once a second, so your code never waits
for it. If they can't be sent, it tries again for half a minute and
then drops them, and says so on the standard error. When the last
copy of the logger is gone, it sends what's left, and waits for that
for up to a second.

- `service`: The name of your service. Use the same one as for its `Tracer` and its job in Prometheus.
- `endpoint`: The address of the collector. If it's empty, that's the environment variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else `http://localhost:4318`. For Loki itself, it's like `http://localhost:3100/otlp`.
- `headers`: Headers for each request, such as `Authorization`. If there are none, they come from the environment variable `OTEL_EXPORTER_OTLP_HEADERS`, as `name=value,name=value`.
- `level`: The least serious level to send.
- `stream`: Where to write the lines as well.

**Returns:** the logger.

**Raises:** if the endpoint or a header isn't valid, or the thread can't start.

#### `flush()`

```mojo
flush(*, timeout: Float64 = 5) -> Bool
```

Waits until every log is sent, for a logger from `otlp()`. Others write each line at once.

Call it before `exit()`, which ends the program without giving the
logger the time to send them.

- `timeout`: The most seconds to wait.

**Returns:** whether they were all sent.

#### `with_trace()`

```mojo
with_trace(trace: TraceContext) -> Self
```

Returns a logger that adds a trace to every line.

- `trace`: The trace.

#### `with_fields()`

```mojo
with_fields(*, var **fields: FieldValue) -> Self
```

Returns a logger that adds fields to every line.

- `**fields`: The fields. They replace this logger's own fields of the same name.

#### `is_enabled()`

```mojo
is_enabled(level: LogLevel) -> Bool
```

Returns whether a level is written.

Check it before working out a field that takes time.

- `level`: The level.

#### `debug()`

```mojo
debug(message: StringSpan, *, var **fields: FieldValue)
```

Logs details that help to find a bug.

- `message`: What happened. Put what varies in fields, to be able to search for all lines with the same message.
- `**fields`: More about it.

#### `info()`

```mojo
info(message: StringSpan, *, var **fields: FieldValue)
```

Logs that something normal happened.

- `message`: What happened. Put what varies in fields, to be able to search for all lines with the same message.
- `**fields`: More about it.

#### `warning()`

```mojo
warning(message: StringSpan, *, var **fields: FieldValue)
```

Logs something that may need attention.

- `message`: What happened. Put what varies in fields, to be able to search for all lines with the same message.
- `**fields`: More about it.

#### `error()`

```mojo
error(message: StringSpan, *, var **fields: FieldValue)
```

Logs that something failed.

- `message`: What happened. Put what varies in fields, to be able to search for all lines with the same message.
- `**fields`: More about it, such as `error=String(error)`.

### `LogLevel`

How serious a log line is.

- `.debug`: Details that help to find a bug.
- `.info`: Something normal happened.
- `.warning`: Something may need attention.
- `.error`: Something failed.

### `LogStream`

Where a logger without a file writes.

- `.stdout`: The standard output.
- `.stderr`: The standard error, for programs whose output is data.
- `.none`: Nowhere, for a logger that only sends.

### `FieldValue`

The value of a log field, or of an attribute of a span.

Numbers, booleans and strings convert to it. For anything else, pass
`String(value)`.

---

Generated from the code by [generate.py](generate.py). To change this page, change the docstrings and run it again.
