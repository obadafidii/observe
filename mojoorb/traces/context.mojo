"""Trace IDs, which connect metrics, logs and services."""

from .._sys import random_words
from ..metrics.family import Label


struct TraceContext(Equatable, ImplicitlyCopyable, Writable):
    """The trace that a piece of work belongs to, such as one request.

    Give the same one to your logs and exemplars, to get from a slow request
    to its logs:

    ```mojo
    var trace = TraceContext(traceparent=request_header)
    log.with_trace(trace).info("order placed")
    latency.observe(seconds, exemplar=trace.exemplar())
    ```

    It reads and writes the W3C `traceparent` header, so the ID can follow a
    request through services in other languages. To record how long the work
    took too, get one from a `Span`.
    """

    var _trace_high: UInt64
    var _trace_low: UInt64
    var _span: UInt64
    var _parent: UInt64
    """The span that this work is a part of, or 0."""
    var is_sampled: Bool
    """Whether to ask the services that this one calls to record the trace."""

    def __init__(out self, *, is_sampled: Bool = True):
        """Starts a new trace.

        Args:
            is_sampled: Whether to ask the services that this one calls to
                record the trace.
        """
        var words = random_words[3]()
        # An ID of only zeros means that there is none.
        self._trace_high = words[0]
        self._trace_low = max(words[1], 1)
        self._span = max(words[2], 1)
        self._parent = 0
        self.is_sampled = is_sampled

    def __init__(out self, *, traceparent: StringSpan):
        """Continues the caller's trace, or starts one if there is none.

        Args:
            traceparent: The request's `traceparent` header. An empty or
                invalid one starts a new trace, as the W3C asks.
        """
        self = Self()
        var bytes = traceparent.as_bytes()
        # version-trace-span-flags, where a later version can add more parts.
        if (
            len(bytes) < 55
            or bytes[2] != Byte(ord("-"))
            or bytes[35] != Byte(ord("-"))
            or bytes[52] != Byte(ord("-"))
        ):
            return
        guard case .some(version) = _parse_hex(bytes[0:2]) else:
            return
        guard case .some(high) = _parse_hex(bytes[3:19]) else:
            return
        guard case .some(low) = _parse_hex(bytes[19:35]) else:
            return
        guard case .some(caller) = _parse_hex(bytes[36:52]) else:
            return
        guard case .some(flags) = _parse_hex(bytes[53:55]) else:
            return
        if version == 0xFF or (version == 0 and len(bytes) != 55):
            return
        if len(bytes) > 55 and bytes[55] != Byte(ord("-")):
            return
        if (high == 0 and low == 0) or caller == 0:
            return
        # Keep the new span ID, since the header's belongs to the caller.
        self._trace_high = high
        self._trace_low = low
        self._parent = caller
        self.is_sampled = flags & 1 == 1

    def child(self) -> Self:
        """Returns a context for a step of this work.

        Returns:
            The same trace, with a new span ID.
        """
        var out = self
        out._parent = self._span
        out._span = max(random_words[1]()[0], 1)
        return out

    def trace_id(self) -> String:
        """Returns the ID that everything in the trace shares.

        Returns:
            32 hexadecimal digits.
        """
        var out = String()
        _write_hex(out, self._trace_high)
        _write_hex(out, self._trace_low)
        return out^

    def span_id(self) -> String:
        """Returns the ID of this piece of work.

        Returns:
            16 hexadecimal digits.
        """
        var out = String()
        _write_hex(out, self._span)
        return out^

    def traceparent(self) -> String:
        """Returns the header to send with requests to other services.

        Returns:
            The value of a `traceparent` header.
        """
        var flags = "01" if self.is_sampled else "00"
        return String(t"00-{self.trace_id()}-{self.span_id()}-{flags}")

    def exemplar(self) -> List[Label]:
        """Returns the labels of an exemplar that links to this trace.

        Returns:
            The `trace_id` and `span_id`.
        """
        return [
            Label("trace_id", self.trace_id()),
            Label("span_id", self.span_id()),
        ]

    def _is_below(self, share: Float64) -> Bool:
        """Returns whether this is among the given share of all traces, which
        is the same for every span of a trace."""
        # The low 53 bits are the most that a Float64 holds exactly.
        var position = self._trace_low & ((UInt64(1) << 53) - 1)
        return Float64(position) < share * 9007199254740992.0

    def write_to(self, mut writer: Some[Writer]):
        """Writes the `traceparent` header.

        Args:
            writer: The object to write to.
        """
        writer.write(self.traceparent())


def _parse_hex(digits: Span[Byte, _]) -> Optional[UInt64]:
    """Parses lowercase digits, the only ones that `traceparent` allows."""
    var out = UInt64(0)
    for c in digits:
        var digit: Byte
        if c >= Byte(ord("0")) and c <= Byte(ord("9")):
            digit = c - Byte(ord("0"))
        elif c >= Byte(ord("a")) and c <= Byte(ord("f")):
            digit = c - Byte(ord("a")) + 10
        else:
            return None
        out = (out << 4) | UInt64(digit)
    return out


def _write_hex(mut out: String, value: UInt64):
    """Appends 16 lowercase digits."""
    comptime digits = "0123456789abcdef"
    for i in range(16):
        var digit = Int((value >> UInt64(60 - 4 * i)) & 15)
        out.write(digits[byte = digit : digit + 1])
