# =============================================================================
# test_capture.mojo -- what is kept of a hook's output: the last bytes of each
# stream, and the last line of standard output read as `StepReport.read()` reads
# it, within its bound.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/capture.rs. `Report::read` is komira's
# `StepReport.read()`. All the Rust tests are ported.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import StepReport

from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.capture import (
    CUT_MARK,
    LAST_LINE_MAX,
    RING_BYTES,
    Ring,
    STDERR_TAIL_BYTES,
    STDERR_TAIL_LINE,
    STDERR_TAIL_LINES,
)


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _ring_of(bytes: List[UInt8]) -> Ring:
    var ring = Ring()
    ring.push(Span(bytes))
    return ring^


def _rep(text: String, n: Int) -> String:
    """`text` `n` times."""
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _assert_bytes(got: List[UInt8], want: List[UInt8], what: String) raises:
    """Fails unless `got` and `want` are the same bytes."""
    assert_equal(len(got), len(want), what)
    for i in range(len(got)):
        if got[i] != want[i]:
            raise Error(what + ": the bytes differ at " + String(i))


def _assert_strings(got: List[String], want: List[String]) raises:
    """Fails unless `got` and `want` are the same texts in the same order."""
    assert_equal(len(got), len(want), String(len(got)) + " lines")
    for i in range(len(got)):
        assert_equal(got[i], want[i], "line " + String(i))


# Proves the limits are as documented. Catches a change of the documented limits.
def test_the_limits_are_one_mib_kept_and_a_64_kib_line() raises:
    assert_equal(RING_BYTES, 1_048_576)
    assert_equal(LAST_LINE_MAX, 65_536)


# Proves the ring keeps the last bytes, loses none at the boundary and says it
# dropped some: writes of odd sizes cross the capacity several times, and after
# each the ring holds exactly the tail of everything written; then the same at the
# real capacity, with the last line found in what is kept. Catches a ring that keeps
# the first bytes instead of the last, loses bytes at the boundary, or says it
# dropped nothing when it did.
def test_the_last_line_is_found_across_ring_wraps() raises:
    var ring = Ring(10)
    var all = List[UInt8]()
    var sizes: List[Int] = [3, 7, 5, 11, 2, 9, 1, 13, 4]
    for n in range(len(sizes)):
        var chunk = List[UInt8]()
        for i in range(sizes[n]):
            chunk.append(UInt8(ord("a") + ((n * 7 + i) % 26)))
        ring.push(Span(chunk))
        all.extend(Span(chunk))
        var from_ = len(all) - 10 if len(all) > 10 else 0
        var tail = List[UInt8]()
        for i in range(from_, len(all)):
            tail.append(all[i])
        _assert_bytes(ring.bytes(), tail, "after " + String(len(all)) + " bytes")
        assert_equal(ring.cut(), len(all) > 10, "after " + String(len(all)) + " bytes")

    var big = Ring()
    var everything = List[UInt8]()
    var written = 0
    while len(everything) < 3 * RING_BYTES + 12_345:
        var chunk = List[UInt8]()
        # Chunks of an odd size, so no boundary falls on a line.
        while len(chunk) < 65_537:
            var piece = "line " + String(written) + "\n"
            chunk.extend(piece.as_bytes())
            written += 1
        chunk.resize(65_537, UInt8(0))
        big.push(Span(chunk))
        everything.extend(Span(chunk))
    # The last chunk ends inside a line; end it, then write the report.
    var report = _b('\n{"reason":"done"}\n')
    everything.extend(Span(report))
    big.push(Span(report))
    var want = List[UInt8]()
    for i in range(len(everything) - RING_BYTES, len(everything)):
        want.append(everything[i])
    _assert_bytes(big.bytes(), want, "the big ring")
    assert_true(big.cut())
    assert_equal(big.last_line().value(), '{"reason":"done"}')


# Proves the bound of the last line is exact: a line of exactly 64 KiB is read,
# one byte more is not (and its report is `{}`); the line feed and a carriage
# return before it are not counted. Catches an off-by-one at the bound of the last
# line.
def test_a_last_line_of_exactly_64_kib_is_read_and_one_byte_more_is_not() raises:
    for end in ["\n", "\r\n"]:
        var line = '{"pad":"' + _rep("x", LAST_LINE_MAX - 2 - 8) + '"}'
        assert_equal(line.byte_length(), LAST_LINE_MAX)
        var out = _b("log\n")
        out.extend(Span(line.as_bytes()))
        var ending = String(end)
        out.extend(ending.as_bytes())
        var got = _ring_of(out).last_line()
        assert_true(Bool(got), "a line of 64 KiB is read")
        assert_equal(got.value().byte_length(), LAST_LINE_MAX)
        assert_equal(got.value(), line)
    var longer = '{"pad":"' + _rep("x", LAST_LINE_MAX + 1 - 2 - 8) + '"}'
    assert_equal(longer.byte_length(), LAST_LINE_MAX + 1)
    var too_long = _b("log\n")
    too_long.extend(Span(longer.as_bytes()))
    too_long.append(UInt8(0x0A))
    var ring = _ring_of(too_long)
    assert_false(Bool(ring.last_line()))
    assert_equal(StepReport.read(""), StepReport())


def _check_sample(bytes: List[UInt8], want: Optional[String]) raises:
    """The last line of `bytes` is `want`, and its report is the report of the whole text."""
    var ring = _ring_of(bytes)
    assert_false(ring.cut())
    var got = ring.last_line()
    var whole = utf8_lossy(Span(bytes))
    if want:
        assert_true(Bool(got), whole)
        assert_equal(got.value(), want.value(), whole)
    else:
        assert_false(Bool(got), whole)
    var kept = String()
    if got:
        kept = got.value()
    assert_equal(StepReport.read(kept), StepReport.read(whole), whole)


# Proves the last line is read as the updater reads the whole output (blank lines
# after it, a carriage return, bytes that are not UTF-8, no line at all): for each
# sample the report of the kept line is the report of the whole text. Catches a last
# line read differently from how `StepReport.read()` reads the whole output.
def test_the_last_line_is_read_as_report_read_reads_the_output() raises:
    _check_sample(_b(""), None)
    _check_sample(_b("\n\n  \n\t\n"), None)
    _check_sample(_b('starting\n{"reason":"ok_now"}\n'), Optional[String]('{"reason":"ok_now"}'))
    _check_sample(_b('{"reason":"a"}\n\n   \n'), Optional[String]('{"reason":"a"}'))
    _check_sample(_b('{"reason":"b"}'), Optional[String]('{"reason":"b"}'))
    _check_sample(_b('x\n{"reason":"c"}\r\n'), Optional[String]('{"reason":"c"}'))
    # A carriage return with no line feed after it stays, as `str::lines` leaves it.
    _check_sample(_b('{"reason":"d"}\r'), Optional[String]('{"reason":"d"}\r'))
    var bad = _b("log\n")
    bad.append(UInt8(0xFF))
    var rest = String('{"reason":"e"}\n')
    bad.extend(rest.as_bytes())
    _check_sample(bad, Optional[String](chr(0xFFFD) + '{"reason":"e"}'))
    _check_sample(_b("one line, no report"), Optional[String]("one line, no report"))
    _check_sample(_b('{"retry_after_secs":5}\n\r\n'), Optional[String]('{"retry_after_secs":5}'))


# Proves a line whose beginning was dropped is not read as the report: once the
# ring has dropped bytes, its first kept line is not read, and a whole line after it
# is. Catches a line whose beginning was dropped being read as the report.
def test_a_last_line_cut_at_the_start_of_the_ring_is_not_read() raises:
    var ring = Ring(16)
    ring.push(Span(_b('{"reason":"long_lost_reason"}')))
    assert_true(ring.cut())
    assert_false(Bool(ring.last_line()))
    ring.push(Span(_b('\n{"a":1}\n\n')))
    _assert_bytes(ring.bytes(), _b('ason"}\n{"a":1}\n\n'), "the kept bytes")
    assert_equal(ring.last_line().value(), '{"a":1}')
    # A cut ring whose only line is blank has no line.
    var blank = Ring(4)
    blank.push(Span(_b("xxxxxx    ")))
    assert_false(Bool(blank.last_line()))


# Proves a ring of no capacity keeps nothing and the writer side of a ring (what a
# copy of a pipe uses) keeps what it is given: nothing kept and the cut told, a
# default ring is the ring of the limit, `write` says how many bytes it took, and
# `flush` changes nothing. Catches a ring of no capacity keeping anything, and the
# writer side not keeping what it was given.
def test_a_ring_is_a_writer_and_keeps_at_most_its_capacity() raises:
    var none = Ring(0)
    none.push(Span(_b("gone")))
    assert_equal(len(none.bytes()), 0)
    assert_true(none.cut())
    var empty_push = Ring(0)
    empty_push.push(Span(_b("")))
    assert_false(empty_push.cut())

    var ring = Ring()
    assert_true(ring == Ring(RING_BYTES))
    assert_equal(ring.capacity(), RING_BYTES)
    assert_equal(ring.write(Span(_b("abc"))), 3)
    ring.flush()
    _assert_bytes(ring.bytes(), _b("abc"), "after write")
    assert_false(ring.cut())
    assert_true(ring != Ring())
    var other = Ring()
    other.push(Span(_b("abd")))
    assert_true(ring != other)
    var cut_one = Ring(2)
    cut_one.push(Span(_b("abc")))
    var cut_two = Ring(2)
    cut_two.push(Span(_b("bc")))
    assert_true(cut_one != cut_two)
    assert_true(Ring(2) != Ring(3))


# Proves the bounds of the standard error an update reports are as documented.
# Catches a change of the documented bounds.
def test_the_reported_standard_error_is_20_lines_of_200_bytes_from_the_last_2_kib() raises:
    assert_equal(STDERR_TAIL_BYTES, 2048)
    assert_equal(STDERR_TAIL_LINES, 20)
    assert_equal(STDERR_TAIL_LINE, 200)
    assert_equal(CUT_MARK.byte_length(), 3)


# Proves blank lines, line ends and white space are not reported as text: nothing
# written, or only white space, is no line; a carriage return before a line feed,
# trailing blanks and blank lines are dropped; a line with no line feed at the end is
# kept. Catches blank lines, line ends or white space reported as text.
def test_blank_lines_and_line_ends_are_dropped_from_the_standard_error() raises:
    assert_equal(len(Ring().tail_lines()), 0)
    assert_equal(len(_ring_of(_b(" \n\r\n\t\n")).tail_lines()), 0)
    var want: List[String] = ["first", "second", "third"]
    _assert_strings(_ring_of(_b("first\r\n\r\n   \nsecond  \nthird")).tail_lines(), want)


# Proves the last lines are kept, not the first: of 25 short lines, the last 20.
# Catches the first lines kept instead of the last.
def test_the_last_20_lines_of_the_standard_error_are_kept() raises:
    var text = String()
    for n in range(25):
        text += "line " + String(n) + "\n"
    var want = List[String]()
    for n in range(5, 25):
        want.append("line " + String(n))
    _assert_strings(_ring_of(_b(text)).tail_lines(), want)


# Proves the end of a line cut by the 2 KiB bound is not reported as if it were a
# whole line: of 15 lines of 200 bytes, the last 2048 bytes begin 48 bytes before the
# end of the fifth, which is left out; the ten whole lines after it are kept. Catches
# the end of a line cut by the 2 KiB bound reported as a whole line.
def test_a_line_cut_by_the_byte_bound_is_left_out() raises:
    var text = String()
    var want = List[String]()
    for n in range(15):
        var line = ("0" if n < 10 else "") + String(n) + _rep("x", 197)
        text += line + "\n"
        if n >= 5:
            want.append(line)
    assert_equal(text.byte_length(), 3000)
    _assert_strings(_ring_of(_b(text)).tail_lines(), want)


# Proves a cut line that is all that is left is kept, so that a hook that wrote one
# long line reports something: a ring that dropped bytes and holds a single line, with
# or without its line feed, reports it. Catches a cut line dropped when it is all that
# is left.
def test_a_cut_line_that_is_the_only_one_is_kept() raises:
    var ring = Ring(10)
    ring.push(Span(_b("abcdefghijklmnop")))
    assert_true(ring.cut())
    var want: List[String] = ["ghijklmnop"]
    _assert_strings(ring.tail_lines(), want)
    var feed = Ring(10)
    feed.push(Span(_b("0123456789abc\n")))
    var want_feed: List[String] = ["456789abc"]
    _assert_strings(feed.tail_lines(), want_feed)


# Proves a long line is cut at a character with a mark: a line of 201 bytes is cut
# to 197 and the mark; one of 300 bytes of two-byte characters is cut at the
# character boundary before byte 197; a line of exactly 200 bytes is kept whole;
# bytes that are not UTF-8 are replaced, not dropped. Catches a long line reported
# whole, cut inside a character, or cut without a mark.
def test_a_long_line_is_cut_at_a_character_with_a_mark() raises:
    var exact = _rep("e", 200)
    var long = _rep("e", 201)
    var wide = _rep("é", 150)
    var bytes = _b(exact + "\n" + long + "\n" + wide + "\nbad ")
    bytes.append(UInt8(0xFF))
    var want: List[String] = [
        exact,
        _rep("e", 197) + "…",
        _rep("é", 98) + "…",
        "bad " + chr(0xFFFD),
    ]
    _assert_strings(_ring_of(bytes).tail_lines(), want)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
