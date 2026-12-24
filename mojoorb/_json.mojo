"""A small JSON writer."""


def write_json_string(mut out: String, text: StringSpan):
    """Appends `text` to `out` as a JSON string, with its quotes."""
    comptime hex_digits = "0123456789abcdef"
    out.write('"')
    var bytes = text.as_bytes()
    var start = 0  # Of the text that isn't written yet.
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c >= 32 and c != ord('"') and c != ord("\\"):
            continue
        # Only ASCII is escaped, so this never splits a character.
        out.write(text[byte=start:i])
        start = i + 1
        match c:
            case == ord('"'):
                out.write('\\"')
            case == ord("\\"):
                out.write("\\\\")
            case == ord("\n"):
                out.write("\\n")
            case _:
                var high, low = divmod(c, 16)
                out.write(
                    "\\u00",
                    hex_digits[byte = high : high + 1],
                    hex_digits[byte = low : low + 1],
                )
    out.write(text[byte = start : len(bytes)], '"')


def json_string(text: StringSpan) -> String:
    """Returns `text` as a JSON string, with its quotes."""
    var out = String()
    write_json_string(out, text)
    return out^


struct JsonWriter(Movable):
    """Writes indented JSON, one value at a time.

    It adds commas and indentation, and trusts the caller to close what it
    opens.
    """

    var _out: String
    var _depth: Int
    var _is_empty: Bool

    def __init__(out self):
        self._out = String()
        self._depth = 0
        self._is_empty = True

    def into_string(deinit self) -> String:
        return self._out^

    def _start(mut self, key: StringSpan):
        if self._depth > 0:
            if not self._is_empty:
                self._out.write(",")
            self._out.write("\n", "  " * self._depth)
        if key.byte_length() > 0:
            self._out.write(json_string(key), ": ")
        self._is_empty = False

    def _open(mut self, key: StringSpan, bracket: StaticString):
        self._start(key)
        self._out.write(bracket)
        self._depth += 1
        self._is_empty = True

    def _close(mut self, bracket: StaticString):
        self._depth -= 1
        if not self._is_empty:
            self._out.write("\n", "  " * self._depth)
        self._out.write(bracket)
        self._is_empty = False

    def begin_object(mut self, key: StringSpan = ""):
        self._open(key, "{")

    def end_object(mut self):
        self._close("}")

    def begin_array(mut self, key: StringSpan = ""):
        self._open(key, "[")

    def end_array(mut self):
        self._close("]")

    def string(mut self, key: StringSpan, value: StringSpan):
        """Writes a string. In an array, `key` is empty."""
        self._start(key)
        self._out.write(json_string(value))

    def raw(mut self, key: StringSpan, value: Some[Writable]):
        """Writes a number, or anything that is already JSON."""
        self._start(key)
        self._out.write(value)

    def bool(mut self, key: StringSpan, value: Bool):
        self.raw(key, "true" if value else "false")
