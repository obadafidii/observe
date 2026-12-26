"""The logger."""

from std.collections import StringDict
from std.experimental.sync import Mutex
from std.ffi import _Global, c_int
from std.io import IOError
from std.memory import ArcPointer, OwnedPointer, Pointer
from std.os import abort

from .._exporter import Exporter
from .._json import write_json_string
from .._otlp import OtlpClient
from .._sys import unix_clock, write_fully
from ..errors import OtlpError
from ..traces.context import TraceContext
from ..value import FieldValue
from ._time import write_timestamp


enum LogLevel(Equatable, ImplicitlyCopyable, Writable):
    """How serious a log line is."""

    case debug
    """Details that help to find a bug."""
    case info
    """Something normal happened."""
    case warning
    """Something may need attention."""
    case error
    """Something failed."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the level's name.

        Args:
            writer: The object to write to.
        """
        match self:
            case .debug:
                writer.write("debug")
            case .info:
                writer.write("info")
            case .warning:
                writer.write("warning")
            case .error:
                writer.write("error")

    def _rank(self) -> Int:
        match self:
            case .debug:
                return 0
            case .info:
                return 1
            case .warning:
                return 2
            case .error:
                return 3

    def _severity(self) -> Int:
        """Returns the number that OTLP uses.

        OpenTelemetry gives each level four numbers, and asks for the lowest
        one when a logger doesn't tell finer levels apart:

        - https://opentelemetry.io/docs/specs/otel/logs/data-model/#field-severitynumber
        - https://opentelemetry.io/docs/specs/otel/logs/data-model/#mapping-of-severitynumber
        """
        match self:
            case .debug:
                return 5
            case .info:
                return 9
            case .warning:
                return 13
            case .error:
                return 17


enum LogStream(Equatable, ImplicitlyCopyable):
    """Where a logger without a file writes."""

    case stdout
    """The standard output."""
    case stderr
    """The standard error, for programs whose output is data."""
    case none
    """Nowhere, for a logger that only sends."""

    def _fd(self) -> c_int:
        match self:
            case .stdout:
                return 1
            case .stderr:
                return 2
            case .none:
                return -1


@fieldwise_init
struct _Field(Copyable):
    var name: String
    var value: FieldValue


comptime _LockPtr = Pointer[Mutex[Bool], MutUntrackedOrigin]


def _new_lock() -> _LockPtr:
    # SAFETY: This is never freed, since other threads can still be logging
    # while the program exits.
    return (
        OwnedPointer(Mutex(False))  # The value is unused.
        .unsafe_take_allocation()
        .unsafe_leak()
    )


comptime _Lock = _Global["observe_log_lock", _new_lock]
"""Held while writing a line, so that lines from different threads never mix.
Loggers can share an output without knowing it, so there's one for all."""


def _get_lock() -> _LockPtr:
    try:
        return _Lock.get_or_create_ptr()[]
    except:
        abort("observe: cannot create the log lock")


struct Logger(Copyable):
    """Writes structured logs, as one JSON object per line.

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
    """

    var _lock: _LockPtr
    """Looked up only once, because the table of globals is gone while the
    program exits."""
    var _service: String
    var _level: LogLevel
    var _fd: c_int
    """Where to write lines, or -1."""
    var _file: Optional[ArcPointer[FileHandle]]
    """Keeps the file behind `_fd` open."""
    var _exporter: Optional[Exporter]
    """Sends to a collector."""
    var _trace: Optional[TraceContext]
    var _fields: List[_Field]

    def __init__(
        out self,
        service: String,
        *,
        level: LogLevel = .info,
        stream: LogStream = .stdout,
    ):
        """Creates a logger that writes to the standard output or error.

        Args:
            service: The name of your service. Use the name of its job in
                Prometheus, so that a `Dashboard` finds the logs.
            level: The least serious level to write.
            stream: Where to write.
        """
        self._lock = _get_lock()
        self._service = service
        self._level = level
        self._fd = stream._fd()
        self._file = None
        self._exporter = None
        self._trace = None
        self._fields = []

    def __init__(
        out self, service: String, *, path: String, level: LogLevel = .info
    ) raises IOError:
        """Creates a logger that adds to the end of a file.

        Args:
            service: The name of your service. Use the name of its job in
                Prometheus, so that a `Dashboard` finds the logs.
            path: The file, which is created if it doesn't exist.
            level: The least serious level to write.

        Raises:
            If the file can't be opened.
        """
        var file = open(path, "a")
        self._lock = _get_lock()
        self._service = service
        self._level = level
        self._fd = file._get_raw_fd()._raw()
        self._file = ArcPointer(file^)
        self._exporter = None
        self._trace = None
        self._fields = []

    @staticmethod
    def otlp(
        service: String,
        *,
        endpoint: String = "",
        headers: Dict[String, String] = {},
        level: LogLevel = .info,
        stream: LogStream = .none,
    ) raises OtlpError -> Self:
        """Creates a logger that sends to a collector or to Loki, as OTLP over
        HTTP.

        A thread sends the logs about once a second, so your code never waits
        for it. If they can't be sent, it tries again for half a minute and
        then drops them, and says so on the standard error. When the last
        copy of the logger is gone, it sends what's left, and waits for that
        for up to a second.

        Args:
            service: The name of your service. Use the same one as for its
                `Tracer` and its job in Prometheus.
            endpoint: The address of the collector. If it's empty, that's the
                environment variable `OTEL_EXPORTER_OTLP_ENDPOINT`, or else
                `http://localhost:4318`. For Loki itself, it's like
                `http://localhost:3100/otlp`.
            headers: Headers for each request, such as `Authorization`. If
                there are none, they come from the environment variable
                `OTEL_EXPORTER_OTLP_HEADERS`, as `name=value,name=value`.
            level: The least serious level to send.
            stream: Where to write the lines as well.

        Returns:
            The logger.

        Raises:
            If the endpoint or a header isn't valid, or the thread can't start.
        """
        var client = OtlpClient(.logs, service, endpoint, headers)
        var out = Self(service, level=level, stream=stream)
        out._exporter = Exporter(client^, service=service, noun="logs")
        return out^

    def flush(self, *, timeout: Float64 = 5) -> Bool:
        """Waits until every log is sent, for a logger from `otlp()`. Others
        write each line at once.

        Call it before `exit()`, which ends the program without giving the
        logger the time to send them.

        Args:
            timeout: The most seconds to wait.

        Returns:
            Whether they were all sent.
        """
        if case .some(exporter) = self._exporter:
            return exporter.flush(timeout)
        return True

    def with_trace(self, trace: TraceContext) -> Self:
        """Returns a logger that adds a trace to every line.

        Args:
            trace: The trace.

        Returns:
            A copy of this logger that adds `trace_id` and `span_id`.
        """
        var out = self.copy()
        out._trace = trace
        return out^

    def with_fields(self, var **fields: FieldValue) -> Self:
        """Returns a logger that adds fields to every line.

        Args:
            fields: The fields. They replace this logger's own fields of the
                same name.

        Returns:
            A copy of this logger with the fields.
        """
        var out = self.copy()
        out._fields = []
        for field in self._fields:
            if field.name not in fields:
                out._fields.append(field.copy())
        for entry in fields.items():
            out._fields.append(_Field(entry.key, entry.value.copy()))
        return out^

    def is_enabled(self, level: LogLevel) -> Bool:
        """Returns whether a level is written.

        Check it before working out a field that takes time.

        Args:
            level: The level.

        Returns:
            Whether the logger writes lines of that level.
        """
        return level._rank() >= self._level._rank()

    def debug(self, message: StringSpan, var **fields: FieldValue):
        """Logs details that help to find a bug.

        Args:
            message: What happened. Put what varies in fields, to be able to
                search for all lines with the same message.
            fields: More about it.
        """
        self._log(.debug, message, fields)

    def info(self, message: StringSpan, var **fields: FieldValue):
        """Logs that something normal happened.

        Args:
            message: What happened. Put what varies in fields, to be able to
                search for all lines with the same message.
            fields: More about it.
        """
        self._log(.info, message, fields)

    def warning(self, message: StringSpan, var **fields: FieldValue):
        """Logs something that may need attention.

        Args:
            message: What happened. Put what varies in fields, to be able to
                search for all lines with the same message.
            fields: More about it.
        """
        self._log(.warning, message, fields)

    def error(self, message: StringSpan, var **fields: FieldValue):
        """Logs that something failed.

        Args:
            message: What happened. Put what varies in fields, to be able to
                search for all lines with the same message.
            fields: More about it, such as `error=String(error)`.
        """
        self._log(.error, message, fields)

    def _log(
        self,
        level: LogLevel,
        message: StringSpan,
        fields: StringDict[FieldValue],
    ):
        if not self.is_enabled(level):
            return
        if case .some(exporter) = self._exporter:
            exporter.add(self._format_otlp(level, message, fields))
        if self._fd >= 0:
            var line = self._format(level, message, fields)
            var locked = self._lock[].lock()
            _ = write_fully(self._fd, line.as_bytes())
            _ = locked^

    def _format(
        self,
        level: LogLevel,
        message: StringSpan,
        fields: StringDict[FieldValue],
    ) -> String:
        """Returns a line of JSON, with its newline."""
        var out = String(capacity_bytes=256)
        out.write('{"time":"')
        var seconds, nanos = unix_clock()
        write_timestamp(out, seconds, nanos)
        out.write('","level":"', level, '","msg":')
        write_json_string(out, message)
        out.write(',"service":')
        write_json_string(out, self._service)
        if case .some(trace) = self._trace:
            out.write(',"trace_id":"', trace.trace_id())
            out.write('","span_id":"', trace.span_id(), '"')
        for field in self._fields:
            if field.name not in fields:
                _write_field(out, field.name, field.value)
        for entry in fields.items():
            _write_field(out, entry.key, entry.value)
        out.write("}\n")
        return out^

    def _format_otlp(
        self,
        level: LogLevel,
        message: StringSpan,
        fields: StringDict[FieldValue],
    ) -> String:
        """Returns a log record of OTLP JSON, whose 64-bit integers are
        strings."""
        var out = String(capacity_bytes=512)
        var seconds, nanos = unix_clock()
        out.write('{"timeUnixNano":"', seconds * 1_000_000_000 + nanos)
        out.write('","severityNumber":', level._severity())
        out.write(',"severityText":"', level, '"')
        if case .some(trace) = self._trace:
            out.write(',"traceId":"', trace.trace_id())
            out.write('","spanId":"', trace.span_id(), '"')
        out.write(',"body":{"stringValue":')
        write_json_string(out, message)
        out.write('},"attributes":[')
        var is_first = True
        for field in self._fields:
            if field.name not in fields:
                _write_attribute(out, field.name, field.value, is_first)
        for entry in fields.items():
            _write_attribute(out, entry.key, entry.value, is_first)
        out.write("]}")
        return out^


def _is_reserved(name: String) -> Bool:
    """Returns whether the logger itself writes a field of this name."""
    match name:
        case "time" | "level" | "msg" | "service" | "trace_id" | "span_id":
            return True
        case _:
            return False


def _write_attribute(
    mut out: String, name: String, value: FieldValue, mut is_first: Bool
):
    if not is_first:
        out.write(",")
    is_first = False
    out.write('{"key":')
    # The same names as in lines of JSON, to find them with the same queries.
    write_json_string(out, "fields." + name if _is_reserved(name) else name)
    out.write(',"value":')
    value._write_otlp(out)
    out.write("}")


def _write_field(mut out: String, name: String, value: FieldValue):
    out.write(",")
    # Two fields of the same name would be invalid.
    if _is_reserved(name):
        out.write('"fields.', name, '":')
    else:
        write_json_string(out, name)
        out.write(":")
    out.write(value._json)
