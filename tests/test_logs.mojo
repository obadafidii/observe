from std.ffi import c_int, external_call
from std.memory import Pointer
from std.os import remove
from std.os.path import exists
from std.testing import (
    TestSuite,
    assert_equal,
    assert_false,
    assert_raises,
    assert_true,
)

from mojoorb import Logger, TraceContext
from mojoorb.logs._time import write_timestamp

comptime path = "/tmp/mojoorb_test_logs.log"


def _logger() raises -> Logger:
    if exists(path):
        remove(path)
    return Logger("shop", path=path)


def _lines() raises -> List[String]:
    with open(path, "r") as file:
        var out = List[String]()
        for line in file.read().splitlines():
            out.append(String(line))
        return out^


def _after_service(line: String) raises -> String:
    """Returns the fields of a line that come after the fixed ones."""
    guard case .some(start) = line.find('"service":"shop"') else:
        raise Error("no service in ", line)
    return String(line[byte = start + 16 : line.byte_length()])


def _timestamp(seconds: Int, nanos: Int = 0) -> String:
    var out = String()
    write_timestamp(out, seconds, nanos)
    return out^


def test_timestamps() raises:
    # Expected values are from `date -u -d @seconds`.
    assert_equal(_timestamp(0), "1970-01-01T00:00:00.000000Z")
    assert_equal(_timestamp(951782399), "2000-02-28T23:59:59.000000Z")
    assert_equal(_timestamp(951782400), "2000-02-29T00:00:00.000000Z")
    assert_equal(_timestamp(951868800), "2000-03-01T00:00:00.000000Z")
    assert_equal(
        _timestamp(1798068639, 334742999), "2026-12-23T23:30:39.334742Z"
    )
    assert_equal(_timestamp(4107542400), "2100-03-01T00:00:00.000000Z")


def test_values() raises:
    var log = _logger()
    var small: UInt8 = 7
    log.info(
        'say "hi"\n',
        int=-1,
        byte=small,
        float=2.5,
        nan=Float64(0) / Float64(0),
        yes=True,
        less=1 > 2,
        text="é\\",
        owned=String("\x01"),
    )
    var line = _lines()[0]
    assert_true('"level":"info","msg":"say \\"hi\\"\\n"' in line, line)
    assert_equal(
        _after_service(line),
        (
            ',"int":-1,"byte":7,"float":2.5,"nan":"nan","yes":true,'
            '"less":false,"text":"é\\\\","owned":"\\u0001"}'
        ),
    )


def test_levels() raises:
    _ = _logger()
    var log = Logger("shop", path=path, level=.warning)
    assert_false(log.is_enabled(.info))
    assert_true(log.is_enabled(.error))
    log.debug("a")
    log.info("b")
    log.warning("c")
    log.error("d")
    var lines = _lines()
    assert_equal(len(lines), 2)
    assert_true('"level":"warning","msg":"c"' in lines[0])
    assert_true('"level":"error","msg":"d"' in lines[1])


def test_names_never_repeat() raises:
    var log = _logger()
    var child = log.with_fields(user=1, page=2).with_fields(user=3)
    child.info("a", page=4, level="mine", trace_id="x")
    child.info("b")
    log.info("c")
    var lines = _lines()
    assert_equal(
        _after_service(lines[0]),
        ',"user":3,"page":4,"fields.level":"mine","fields.trace_id":"x"}',
    )
    assert_equal(_after_service(lines[1]), ',"page":2,"user":3}')
    assert_equal(_after_service(lines[2]), "}")


def test_trace() raises:
    var trace = TraceContext()
    _logger().with_trace(trace).info("a")
    assert_equal(
        _after_service(_lines()[0]),
        String(
            t',"trace_id":"{trace.trace_id()}","span_id":"{trace.span_id()}"}}'
        ),
    )


def test_files_are_kept_and_must_open() raises:
    _logger().info("a")
    Logger("shop", path=path).info("b")
    assert_equal(len(_lines()), 2)
    with assert_raises():
        _ = Logger("shop", path="/tmp")


comptime Raw = Pointer[NoneType, MutUntrackedOrigin]
comptime thread_count = 8
comptime rounds = 500


def _work(raw: Raw) abi("C") -> Optional[Raw]:
    # SAFETY: The test uses the logger again after it joins the threads.
    ref log = raw.unsafe_bitcast[Logger]()[]
    # Longer than a pipe writes at once, so mixed lines would show.
    var long = "x" * 5000
    for i in range(rounds):
        log.info(long, round=i)
    return None


def test_threads_never_mix_lines() raises:
    var log = _logger()
    var threads = Array[Int, thread_count](fill=0)
    for i in range(thread_count):
        var status = external_call["pthread_create", c_int](
            Pointer(to=threads[i]), Int(0), _work, Pointer(to=log)
        )
        assert_equal(status, 0)
    for thread in threads:
        _ = external_call["pthread_join", c_int](thread, Int(0))
    _ = log^
    var lines = _lines()
    assert_equal(len(lines), thread_count * rounds)
    for line in lines:
        assert_true(line.startswith('{"time":') and line.endswith("}"))
        assert_equal(line.count('"msg"'), 1)
    remove(path)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
