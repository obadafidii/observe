"""Saves generated files, and checks that they're current."""

from std.os.path import exists

from .errors import FileError


def save_text(path: String, text: String, *, overwrite: Bool) raises FileError:
    """Writes a file, unless that would replace other content."""
    if case .some(old) = _read(path):
        if old == text:
            return
        if not overwrite:
            raise FileError(.would_overwrite, path, _difference(old, text))
    try:
        with open(path, "w") as file:
            file.write_all(text.as_bytes())
    except error:
        raise FileError(.io, path, String(error))


def check_text(path: String, text: String) raises FileError:
    """Raises unless the file has exactly this content."""
    guard case .some(old) = _read(path) else:
        raise FileError(.missing, path, "")
    if old != text:
        raise FileError(.out_of_date, path, _difference(old, text))


def _read(path: String) raises FileError -> Optional[String]:
    """Returns the content of a file, or `None` if it doesn't exist."""
    if not exists(path):
        return None
    try:
        with open(path, "r") as file:
            return file.read()
    except error:
        raise FileError(.io, path, String(error))


def _difference(old: String, new: String) -> String:
    """Says where two different texts start to differ."""
    var line = 1
    var a = old.as_bytes()
    var b = new.as_bytes()
    for i in range(min(len(a), len(b))):
        if a[i] != b[i]:
            break
        if a[i] == Byte(ord("\n")):
            line += 1
    return String(t"from line {line}")
