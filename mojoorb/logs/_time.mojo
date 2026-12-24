"""Formats timestamps, which the standard library can't do yet."""


def write_timestamp(mut out: String, seconds: Int, nanos: Int):
    """Appends a Unix time in UTC, such as `2026-12-24T00:21:00.123456Z`."""
    var days, second = divmod(seconds, 86400)
    var year, month, day = _civil_date(days)
    out.write(year, "-")
    _write_padded(out, month, 2)
    out.write("-")
    _write_padded(out, day, 2)
    out.write("T")
    _write_padded(out, second // 3600, 2)
    out.write(":")
    _write_padded(out, second // 60 % 60, 2)
    out.write(":")
    _write_padded(out, second % 60, 2)
    out.write(".")
    _write_padded(out, nanos // 1000, 6)
    out.write("Z")


def _civil_date(days: Int) -> Tuple[Int, Int, Int]:
    """Returns the year, month and day that are `days` after 1970-01-01.

    This is the algorithm at
    https://howardhinnant.github.io/date_algorithms.html#civil_from_days. It
    starts years in March, so that a leap day comes last.
    """
    var era, day_of_era = divmod(days + 719468, 146097)
    var year_of_era = (
        day_of_era
        - day_of_era // 1460
        + day_of_era // 36524
        - day_of_era // 146096
    ) // 365
    var day_of_year = day_of_era - (
        365 * year_of_era + year_of_era // 4 - year_of_era // 100
    )
    var shifted_month = (5 * day_of_year + 2) // 153
    var day = day_of_year - (153 * shifted_month + 2) // 5 + 1
    var month = shifted_month + 3 if shifted_month < 10 else shifted_month - 9
    var year = year_of_era + era * 400 + (1 if month <= 2 else 0)
    return year, month, day


def _write_padded(mut out: String, value: Int, width: Int):
    var digits = String(value)
    out.write("0" * (width - digits.byte_length()), digits)
