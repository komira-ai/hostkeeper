# =============================================================================
# test_copy.mojo -- one stream copied into a writer, counted and hashed in the same pass, stopped at its cap.
#
# The port of the unit tests of crates/hostkeeper-pxe/src/copy.rs, with the same names: a_stream_within_its_cap_is_copied_and_measured,
# a_stream_over_its_cap_is_refused_after_one_byte_more, read_and_write_failures_are_told_apart. Every assertion of the Rust
# tests is here; the full-disk error of the Rust (`ErrorKind::StorageFull`) is the operating system's own ENOSPC (os error 28),
# whose text both sides compare.
#
# New in the Mojo port: the readers in small pieces (a source that gives one byte at a time is copied whole), the cap
# of the largest number, and the error texts of `CopyError`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_pxe.copy import BytesSink, BytesSource, CopyError, Measured, Source, copy
from hostkeeper_pxe.testing import BrokenReader, Failing, bytes_of, sha256_hex


struct _OneByte(Source, Movable):
    """A source that gives one byte at a time, whatever it is asked for."""

    var data: List[UInt8]
    var at: Int

    def __init__(out self, var data: List[UInt8]):
        self.data = data^
        self.at = 0

    def read(mut self, max: Int) raises IoError -> List[UInt8]:
        var out = List[UInt8]()
        if self.at < len(self.data):
            out.append(self.data[self.at])
            self.at += 1
        return out^


def _told(result: Optional[CopyError]) raises -> Tuple[String, String]:
    """The kind of a refusal and its text."""
    if not result:
        raise Error("the copy was not refused")
    var error = result.value().copy()
    var kind = String("write")
    if error.kind == CopyError.TOO_LARGE:
        kind = "too large"
    elif error.kind == CopyError.READ:
        kind = "read"
    return (kind, String(error))


def test_a_stream_within_its_cap_is_copied_and_measured() raises:
    """Proves a stream within its cap is copied whole and its size and SHA-256 are those of its bytes, that one exactly at the
    cap is too, and that an empty one is 0 bytes. Catches a copy that drops or repeats a chunk, a hash taken of something
    else than what was written, and an off-by-one at the cap."""
    var body = List[UInt8](length=200_000, fill=UInt8(7))
    for cap in [UInt64(200_000), UInt64(1_000_000)]:
        var out = BytesSink()
        var source = BytesSource(body.copy())
        var measured = copy(source, out, cap)
        assert_true(out.data == body)
        assert_true(measured == Measured(200_000, sha256_hex(body)))
    var out = BytesSink()
    var empty = BytesSource(List[UInt8]())
    var measured = copy(empty, out, 0)
    assert_equal(measured.bytes, UInt64(0))
    assert_equal(measured.sha256, sha256_hex(List[UInt8]()))
    assert_equal(measured.sha256, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")


def test_a_stream_over_its_cap_is_refused_after_one_byte_more() raises:
    """Proves a stream one byte over its cap is refused, and no more than that one byte is read. Catches a cap that is not
    enforced, and one that reads the whole stream first."""
    var body = List[UInt8](length=100, fill=UInt8(1))
    var out = BytesSink()
    var source = BytesSource(body^)
    var refused = Optional[CopyError]()
    try:
        _ = copy(source, out, 10)
    except e:
        refused = Optional[CopyError](e.copy())
    assert_true(Bool(refused))
    assert_equal(String(refused.value()), "more than 10 bytes")
    assert_equal(len(out.data), 11)


def test_read_and_write_failures_are_told_apart() raises:
    """Proves a read that fails is a read error and a write that fails is a write error, each with the error it came with,
    and that a flush that fails is a write error too. Catches a full disk reported as a network fault, and the reverse."""
    var out = BytesSink()
    var broken = BrokenReader(bytes_of("abc"), "the link dropped")
    var read = Optional[CopyError]()
    try:
        _ = copy(broken, out, 100)
    except e:
        read = Optional[CopyError](e.copy())
    var told = _told(read)
    assert_equal(told[0], "read")
    assert_equal(told[1], "the link dropped")
    var full = String(IoError.os(28))
    var write = Optional[CopyError]()
    var source = BytesSource(bytes_of("abc"))
    var failing = Failing.writes(IoError.os(28))
    try:
        _ = copy(source, failing, 100)
    except e:
        write = Optional[CopyError](e.copy())
    told = _told(write)
    assert_equal(told[0], "write")
    assert_equal(told[1], full)
    var flush = Optional[CopyError]()
    var again = BytesSource(bytes_of("abc"))
    var flushing = Failing.flushes(IoError.other("flush failed"))
    try:
        _ = copy(again, flushing, 100)
    except e:
        flush = Optional[CopyError](e.copy())
    told = _told(flush)
    assert_equal(told[0], "write")
    assert_equal(told[1], "flush failed")
    var large = Optional[CopyError]()
    var two = BytesSource(bytes_of("ab"))
    try:
        _ = copy(two, out, 1)
    except e:
        large = Optional[CopyError](e.copy())
    assert_equal(_told(large)[0], "too large")


def test_a_source_that_gives_one_byte_at_a_time_is_copied_whole() raises:
    """Proves a stream read in single bytes is copied whole and measured as its bytes. Catches a copy that takes a short
    read for the end of the stream."""
    var out = BytesSink()
    var source = _OneByte(bytes_of("one byte at a time"))
    var measured = copy(source, out, 100)
    assert_equal(measured.bytes, UInt64(18))
    assert_equal(measured.sha256, sha256_hex(bytes_of("one byte at a time")))
    assert_equal(len(out.data), 18)


def test_a_cap_of_the_largest_number_does_not_overflow() raises:
    """Proves a cap of the largest u64 is a cap, not a wrap to zero. Catches a limit of cap + 1 that overflows."""
    var out = BytesSink()
    var source = BytesSource(bytes_of("abc"))
    var measured = copy(source, out, 0xFFFFFFFFFFFFFFFF)
    assert_equal(measured.bytes, UInt64(3))


def test_the_measure_and_the_errors_write_their_text() raises:
    """Proves `Measured` and `CopyError` write what a log line needs. Catches a refusal that says nothing."""
    assert_equal(String(Measured(3, "ab")), "Measured(3, ab)")
    assert_true(Measured(3, "ab") != Measured(4, "ab"))
    assert_equal(String(CopyError.from_read(IoError.other("x"))), "x")
    assert_equal(String(CopyError.from_write(IoError.os(2))), "No such file or directory (os error 2)")
    assert_equal(String(CopyError.too_large(7)), "more than 7 bytes")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
