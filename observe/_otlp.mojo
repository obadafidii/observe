"""What traces, metrics and logs have in common when they're sent as OTLP over
HTTP: where to, on whose behalf, and what the answer means.

- The protocol: https://opentelemetry.io/docs/specs/otlp/#otlphttp
- The environment variables:
  https://opentelemetry.io/docs/specs/otel/protocol/exporter/#configuration-options
"""

from std.ffi import _Global
from std.os import abort, getenv

from ._http import HttpEndpoint, HttpError
from ._json import write_json_string
from ._sys import random_words
from .errors import OtlpError


enum Signal(Equatable, ImplicitlyCopyable):
    case traces
    case metrics
    case logs

    def path(self) -> StaticString:
        """Returns the default path.

        https://opentelemetry.io/docs/specs/otlp/#otlphttp-request
        """
        match self:
            case .traces:
                return "/v1/traces"
            case .metrics:
                return "/v1/metrics"
            case .logs:
                return "/v1/logs"

    def _variable(self, name: StaticString) -> String:
        """Returns the environment variable for this signal alone."""
        match self:
            case .traces:
                return String("OTEL_EXPORTER_OTLP_TRACES_", name)
            case .metrics:
                return String("OTEL_EXPORTER_OTLP_METRICS_", name)
            case .logs:
                return String("OTEL_EXPORTER_OTLP_LOGS_", name)

    def _opening(self) -> StaticString:
        """Returns what comes before the resource."""
        match self:
            case .traces:
                return '{"resourceSpans":[{"resource":'
            case .metrics:
                return '{"resourceMetrics":[{"resource":'
            case .logs:
                return '{"resourceLogs":[{"resource":'

    def _middle(self) -> StaticString:
        """Returns what comes between the resource and the items."""
        match self:
            case .traces:
                return ',"scopeSpans":[{"scope":{"name":"observe"},"spans":['
            case .metrics:
                return (
                    ',"scopeMetrics":[{"scope":{"name":"observe"},"metrics":['
                )
            case .logs:
                return (
                    ',"scopeLogs":[{"scope":{"name":"observe"},"logRecords":['
                )


@fieldwise_init
struct SendResult(Copyable):
    var is_sent: Bool
    var can_retry: Bool
    var error: String
    """What went wrong. It can be set even if the items were sent, when the
    server left some out."""


struct OtlpClient(Copyable):
    """Sends one kind of signal for one service."""

    var _endpoint: HttpEndpoint
    var _path: String
    var _start: String
    """The body until the first item."""

    def __init__(
        out self,
        signal: Signal,
        service: String,
        endpoint: String,
        headers: Dict[String, String],
    ) raises OtlpError:
        """Creates a client. What isn't given comes from OpenTelemetry's
        environment variables.

        Raises:
            If the address or a header isn't valid.
        """
        var url = endpoint
        self._path = signal.path()
        if url.byte_length() == 0:
            url = getenv(signal._variable("ENDPOINT"))
            if url.byte_length() > 0:
                # This one is used as it is, without `/v1/traces`:
                # https://opentelemetry.io/docs/specs/otel/protocol/exporter/#endpoint-urls-for-otlphttp
                self._path = ""
        if url.byte_length() == 0:
            url = getenv("OTEL_EXPORTER_OTLP_ENDPOINT")
        if url.byte_length() == 0:
            url = "http://localhost:4318"
        try:
            self._endpoint = HttpEndpoint(url)
        except error:
            raise OtlpError(.invalid_url, error.detail)
        try:
            _add_headers(self._endpoint, signal, headers)
        except error:
            raise OtlpError(.invalid_header, error.detail)
        self._start = String(
            signal._opening(), _resource(service), signal._middle()
        )

    def send(self, items: List[String]) -> SendResult:
        """Sends items, which are JSON already, once."""
        var body = String(capacity_bytes=1024)
        body.write(self._start)
        for i in range(len(items)):
            if i > 0:
                body.write(",")
            body.write(items[i])
        body.write("]}]}]}")
        try:
            var response = self._endpoint.send(
                "POST",
                self._path,
                body.as_bytes(),
                content_type="application/json",
            )
            match response.status:
                case 200 | 202 | 204:
                    return SendResult(True, False, _rejection(response.body))
                # https://opentelemetry.io/docs/specs/otlp/#retryable-response-codes
                case 408 | 429 | 502 | 503 | 504:
                    return SendResult(False, True, String(response.status))
                case _:
                    return SendResult(
                        False,
                        False,
                        String(t"{response.status} {response.body}"),
                    )
        except error:
            return SendResult(False, True, String(error))


def _add_headers(
    mut endpoint: HttpEndpoint, signal: Signal, headers: Dict[String, String]
) raises HttpError:
    if len(headers) > 0:
        for header in headers.items():
            endpoint.add_header(header.key, header.value)
        return
    var variable = signal._variable("HEADERS")
    if getenv(variable).byte_length() == 0:
        variable = "OTEL_EXPORTER_OTLP_HEADERS"
    for pair in _parse_pairs(getenv(variable)):
        guard case .some(value) = pair[1] else:
            raise HttpError(
                .invalid_header, variable + " has a header without a value"
            )
        endpoint.add_header(pair[0], value)


def _rejection(body: String) -> String:
    """Returns the body of an answer if it says that some items were left out,
    such as `{"partialSuccess":{"rejectedSpans":"2"}}`, or else nothing:
    https://opentelemetry.io/docs/specs/otlp/#partial-success-1
    """
    guard case .some(start) = body.find('"rejected') else:
        return ""
    var rest = body[byte=start:]
    guard case .some(colon) = rest.find(":") else:
        return ""
    var count = String(rest[byte = colon + 1 :].strip(' "'))
    return "" if count.startswith("0") else body


def _resource(service: String) -> String:
    """Returns who sends this, as OTLP JSON. The names of the attributes:

    - https://opentelemetry.io/docs/specs/semconv/resource/#service
    - https://opentelemetry.io/docs/specs/semconv/resource/#telemetry-sdk
    """
    var out = String('{"attributes":[')
    _write_attribute(out, "service.name", service)
    out.write(",")
    # Tells apart the instances of a service, and what each one counted.
    var instance = _instance_id()
    var extra = _parse_pairs(getenv("OTEL_RESOURCE_ATTRIBUTES"))
    for pair in extra:
        if pair[0] == "service.instance.id" and pair[1]:
            instance = pair[1].value()
    _write_attribute(out, "service.instance.id", instance)
    out.write(",")
    _write_attribute(out, "telemetry.sdk.language", "mojo")
    out.write(",")
    _write_attribute(out, "telemetry.sdk.name", "observe")
    for pair in extra:
        match pair[0]:
            case (
                ""
                | "service.name"
                | "service.instance.id"
                | "telemetry.sdk.language"
                | "telemetry.sdk.name"
            ):
                continue
            case _:
                pass
        if case .some(value) = pair[1]:
            out.write(",")
            _write_attribute(out, pair[0], value)
    out.write("]}")
    return out^


def _write_attribute(mut out: String, name: String, value: String):
    out.write('{"key":')
    write_json_string(out, name)
    out.write(',"value":{"stringValue":')
    write_json_string(out, value)
    out.write("}}")


def _new_instance_id() -> String:
    """Returns a random UUID, version 4:
    https://www.rfc-editor.org/rfc/rfc9562#section-5.4
    """
    comptime digits = "0123456789abcdef"
    var words = random_words[2]()
    # The version, 4, and the variant.
    words[0] = (words[0] & ~UInt64(0xF000)) | 0x4000
    words[1] = (words[1] & ~(UInt64(3) << 62)) | (UInt64(2) << 62)
    var out = String()
    for i in range(32):
        if i == 8 or i == 12 or i == 16 or i == 20:
            out.write("-")
        var digit = Int((words[i // 16] >> UInt64(60 - 4 * (i % 16))) & 15)
        out.write(digits[byte = digit : digit + 1])
    return out^


comptime _InstanceId = _Global["observe_instance_id", _new_instance_id]


def _instance_id() -> String:
    """Returns the ID of this process, the same for every signal."""
    try:
        return _InstanceId.get_or_create_ptr()[]
    except:
        abort("observe: cannot create the instance's ID")


def _parse_pairs(list: String) -> List[Tuple[String, Optional[String]]]:
    """Parses `name=value,name=value`, whose values are encoded like those in
    a URL. A name without a value has none.

    - https://opentelemetry.io/docs/specs/otel/protocol/exporter/#specifying-headers-via-environment-variables
    - https://opentelemetry.io/docs/specs/otel/resource/sdk/#specifying-resource-information-via-an-environment-variable
    """
    var out = List[Tuple[String, Optional[String]]]()
    for part in list.split(","):
        var pair = String(part.strip())
        if pair.byte_length() == 0:
            continue
        guard case .some(i) = pair.find("=") else:
            out.append((pair, Optional[String](None)))
            continue
        var name = String(pair[byte=:i].strip())
        var value = _percent_decode(String(pair[byte = i + 1 :].strip()))
        out.append((name^, Optional(value^)))
    return out^


def _percent_decode(text: String) -> String:
    """Decodes `%20` and the like, and leaves what isn't valid as it is."""
    var bytes = text.as_bytes()
    var out = List[Byte](capacity=len(bytes))
    var i = 0
    while i < len(bytes):
        if bytes[i] == Byte(ord("%")) and i + 2 < len(bytes):
            var high = _hex_digit(bytes[i + 1])
            var low = _hex_digit(bytes[i + 2])
            if high >= 0 and low >= 0:
                out.append(Byte(high * 16 + low))
                i += 3
                continue
        out.append(bytes[i])
        i += 1
    return String(from_utf8_lossy=out)


def _hex_digit(c: Byte) -> Int:
    """Returns the value of a hexadecimal digit, or -1."""
    if c >= Byte(ord("0")) and c <= Byte(ord("9")):
        return Int(c) - ord("0")
    if c >= Byte(ord("a")) and c <= Byte(ord("f")):
        return Int(c) - ord("a") + 10
    if c >= Byte(ord("A")) and c <= Byte(ord("F")):
        return Int(c) - ord("A") + 10
    return -1
