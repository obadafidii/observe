"""The values that logs and spans can hold."""

from std.math import isfinite

from ._json import json_string


struct FieldValue(Copyable):
    """The value of a log field, or of an attribute of a span.

    Numbers, booleans and strings convert to it. For anything else, pass
    `String(value)`.
    """

    var _json: String

    @implicit
    def __init__(out self, value: Int):
        """Creates a number.

        Args:
            value: The number.
        """
        self._json = String(value)

    @implicit
    def __init__[dtype: DType](out self, value: Scalar[dtype]):
        """Creates a number or a boolean.

        Parameters:
            dtype: The type of the number.

        Args:
            value: The number. JSON has no NaN or infinity, so those become
                strings.
        """
        comptime if dtype == .bool:
            self._json = "true" if value else "false"
        elif dtype.is_floating_point():
            var text = String(value)
            self._json = text if isfinite(value) else json_string(text)
        else:
            self._json = String(value)

    @implicit
    def __init__(out self, value: Bool):
        """Creates a boolean.

        Args:
            value: The boolean.
        """
        self._json = "true" if value else "false"

    @implicit
    def __init__(out self, value: StringSpan):
        """Creates a string.

        Args:
            value: The string.
        """
        self._json = json_string(value)

    @implicit
    def __init__(out self, value: String):
        """Creates a string.

        Args:
            value: The string.
        """
        self._json = json_string(value)

    @implicit
    def __init__(out self, value: StringLiteral):
        """Creates a string.

        Args:
            value: The string.
        """
        self._json = json_string(value)

    def _write_otlp(self, mut out: String):
        """Appends the value as OTLP JSON, which names its type."""
        var first = self._json.as_bytes()[0]
        if first == Byte(ord('"')):
            out.write('{"stringValue":', self._json, "}")
        elif first == Byte(ord("t")) or first == Byte(ord("f")):
            out.write('{"boolValue":', self._json, "}")
        elif "." in self._json or "e" in self._json:
            out.write('{"doubleValue":', self._json, "}")
        elif self._json.byte_length() < 19:
            out.write('{"intValue":"', self._json, '"}')
        else:
            # It may not fit in the signed 64 bits that OTLP has.
            out.write('{"stringValue":"', self._json, '"}')
