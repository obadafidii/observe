"""The logger."""

from std.collections import StringDict
from std.experimental.sync import Mutex
from std.ffi import _Global, c_int
from std.io import IOError
from std.memory import ArcPointer, OwnedPointer, Pointer
from std.os import abort

from .._json import write_json_string
from .._sys import unix_clock, write_fully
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


enum LogStream(Equatable, ImplicitlyCopyable):
    """Where a logger without a file writes."""

    case stdout
    """The standard output."""
    case stderr
    """The standard error, for programs whose output is data."""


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


comptime _Lock = _Global["mojoorb_log_lock", _new_lock]
"""Held while writing a line, so that lines from different threads never mix.
Loggers can share an output without knowing it, so there's one for all."""


def _get_lock() -> _LockPtr:
    try:
        return _Lock.get_or_create_ptr()[]
    except:
        abort("mojoorb: cannot create the log lock")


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

    A collector such as Grafana Alloy sends the lines to Loki. Loggers are
    safe to use from any thread, and logging never raises: a line that can't
    be written, because the disk is full for example, is dropped.
    """

    var _lock: _LockPtr
    """Looked up only once, because the table of globals is gone while the
    program exits."""
    var _service: String
    var _level: LogLevel
    var _fd: c_int
    var _file: Optional[ArcPointer[FileHandle]]
    """Keeps the file behind `_fd` open."""
    var _trace: String
    """The trace's fields as JSON, or empty."""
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
        self._fd = 1 if stream == .stdout else 2
        self._file = None
        self._trace = ""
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
        self._trace = ""
        self._fields = []

    def with_trace(self, trace: TraceContext) -> Self:
        """Returns a logger that adds a trace to every line.

        Args:
            trace: The trace.

        Returns:
            A copy of this logger that adds `trace_id` and `span_id`.
        """
        var out = self.copy()
        out._trace = String(
            t',"trace_id":"{trace.trace_id()}","span_id":"{trace.span_id()}"'
        )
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
        out.write(self._trace)
        for field in self._fields:
            if field.name not in fields:
                _write_field(out, field.name, field.value)
        for entry in fields.items():
            _write_field(out, entry.key, entry.value)
        out.write("}\n")
        return out^


def _is_reserved(name: String) -> Bool:
    """Returns whether the logger itself writes a field of this name."""
    match name:
        case "time" | "level" | "msg" | "service" | "trace_id" | "span_id":
            return True
        case _:
            return False


def _write_field(mut out: String, name: String, value: FieldValue):
    out.write(",")
    # Two fields of the same name would be invalid.
    if _is_reserved(name):
        out.write('"fields.', name, '":')
    else:
        write_json_string(out, name)
        out.write(":")
    out.write(value._json)
