# =============================================================================
# test_stream_port.mojo -- `PollStream` as `DuplexConn`, its in-memory pair, keeps it (stream_port.mojo).
# =============================================================================
#
# No Rust test: the Rust streams are tokio's `AsyncRead` and `AsyncWrite`, which this port replaces with a stream that never waits.
# These tests prove the contract the console stream and the terminal are written against: a read says would-block, a count or the
# end; a write takes what fits; a close is the end of the stream to the peer once what was sent is read; every queue is bounded.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.stream_port import DuplexConn, POLL_WOULD_BLOCK, PollError


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for b in bytes:
        out += chr(Int(b))
    return out


def _write_fails(mut end: DuplexConn, text: String) -> String:
    """What a write of `text` raises; empty when it did not."""
    try:
        _ = end.try_write(Span(_bytes(text)))
    except e:
        return String(e)
    return String()


def _read_fails(mut end: DuplexConn, max: Int) -> String:
    """What a read of at most `max` raises; empty when it did not."""
    var sink = List[UInt8]()
    try:
        _ = end.try_read(sink, max)
    except e:
        return String(e)
    return String()


# Proves: a read on an end with nothing sent says would-block, not the end of the stream.
# Catches: an idle stream read as closed, which ends a console that is only quiet.
def test_a_read_with_nothing_sent_would_block() raises:
    var a = DuplexConn(16)
    var b = a.peer()
    var dst = List[UInt8]()
    assert_equal(a.try_read(dst, 8), POLL_WOULD_BLOCK)
    assert_equal(b.try_read(dst, 8), POLL_WOULD_BLOCK)
    assert_equal(len(dst), 0)
    assert_equal(a.capacity(), 16)
    assert_equal(b.capacity(), 16)


# Proves: bytes written on one end are read on the other in order, in both directions, and the reader appends to what it holds.
# Catches: a pair that loops back its own writes, drops a direction or reorders bytes.
def test_bytes_go_both_ways_in_order() raises:
    var a = DuplexConn(16)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("hello"))), 5)
    assert_equal(b.try_write(Span(_bytes("world!"))), 6)
    assert_equal(b.unread(), 5)
    var at_b = _bytes(">")
    assert_equal(b.try_read(at_b, 16), 5)
    assert_equal(_text(at_b), ">hello")
    var at_a = List[UInt8]()
    assert_equal(a.try_read(at_a, 16), 6)
    assert_equal(_text(at_a), "world!")
    assert_equal(a.try_read(at_a, 16), POLL_WOULD_BLOCK)
    assert_equal(a.unread(), 0)


# Proves: a read takes at most what it asked for and leaves the rest, in order, for the next.
# Catches: a reader handed more than its buffer, or the remainder lost.
def test_a_read_takes_at_most_max_and_leaves_the_rest() raises:
    var a = DuplexConn(16)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("abcdef"))), 6)
    var dst = List[UInt8]()
    assert_equal(b.try_read(dst, 4), 4)
    assert_equal(_text(dst), "abcd")
    assert_equal(b.unread(), 2)
    assert_equal(b.try_read(dst, 4), 2)
    assert_equal(_text(dst), "abcdef")


# Proves: a write that does not fit is taken in part, a full queue takes none, and a read makes room for the rest.
# Catches: a queue that grows past its capacity, or a write that reports bytes it did not take.
def test_a_write_takes_what_fits_and_room_returns_after_a_read() raises:
    var a = DuplexConn(4)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("abcdef"))), 4)
    assert_equal(a.try_write(Span(_bytes("gh"))), 0)
    assert_equal(b.unread(), 4)
    var dst = List[UInt8]()
    assert_equal(b.try_read(dst, 3), 3)
    assert_equal(a.try_write(Span(_bytes("ef"))), 2)
    assert_equal(b.try_read(dst, 16), 3)
    assert_equal(_text(dst), "abcdef")
    assert_equal(a.try_write(Span(_bytes(""))), 0)


# Proves: the two directions each hold `capacity` bytes on their own.
# Catches: one shared queue, where a full direction starves the other.
def test_each_direction_has_its_own_capacity() raises:
    var a = DuplexConn(2)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("xy"))), 2)
    assert_equal(b.try_write(Span(_bytes("uv"))), 2)
    assert_equal(a.unread(), 2)
    assert_equal(b.unread(), 2)


# Proves: a capacity below one is made one, so a pair can always carry a byte.
# Catches: a zero-capacity pair that would block forever.
def test_a_capacity_below_one_is_one() raises:
    var a = DuplexConn(0)
    assert_equal(a.capacity(), 1)
    assert_equal(a.try_write(Span(_bytes("xy"))), 1)


# Proves: closing an end is the end of the stream to the peer only after the bytes sent before it are read, and the closer's
# own reads and writes then raise.
# Catches: a close that drops bytes still in flight, or one the peer never sees.
def test_a_close_is_the_end_of_the_stream_after_the_bytes_sent_before_it() raises:
    var a = DuplexConn(16)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("bye"))), 3)
    a.close()
    var dst = List[UInt8]()
    assert_equal(b.try_read(dst, 16), 3)
    assert_equal(_text(dst), "bye")
    assert_equal(b.try_read(dst, 16), 0)
    assert_equal(b.try_read(dst, 16), 0)
    assert_equal(_write_fails(a, "x"), "the stream is closed")
    assert_equal(_read_fails(a, 1), "the stream is closed")


# Proves: a write to an end whose peer closed raises, and what the closer had not read is gone.
# Catches: writes that vanish into a closed peer without telling the writer.
def test_a_write_to_a_closed_peer_raises() raises:
    var a = DuplexConn(16)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("unread"))), 6)
    b.close()
    assert_equal(_write_fails(a, "x"), "the peer closed the stream")
    assert_equal(b.unread(), 0)
    var dst = List[UInt8]()
    assert_equal(a.try_read(dst, 4), 0)


# Proves: shutting down writing is the end of the stream to the peer, and the side that shut down still reads what the peer sends
# but cannot write again.
# Catches: a half-close that closes both ways, or one that lets the writer go on writing.
def test_a_shutdown_of_writing_ends_one_direction_only() raises:
    var a = DuplexConn(16)
    var b = a.peer()
    assert_equal(a.try_write(Span(_bytes("last"))), 4)
    a.shutdown_write()
    var dst = List[UInt8]()
    assert_equal(b.try_read(dst, 16), 4)
    assert_equal(b.try_read(dst, 16), 0)
    assert_equal(_write_fails(a, "x"), "the stream's writing was shut down")
    assert_equal(b.try_write(Span(_bytes("reply"))), 5)
    var back = List[UInt8]()
    assert_equal(a.try_read(back, 16), 5)
    assert_equal(_text(back), "reply")


# Proves: a read that asks for no byte raises, since 0 is the end of the stream.
# Catches: a zero-length read taken for the end of the stream.
def test_a_read_must_ask_for_a_byte() raises:
    var a = DuplexConn(16)
    assert_equal(_read_fails(a, 0), "a read must ask for at least one byte")


# Proves: a poll error is its text, and two with one text are equal.
# Catches: an error that does not say why.
def test_a_poll_error_is_its_text() raises:
    assert_equal(String(PollError("x")), "x")
    assert_true(PollError("x") == PollError("x"))
    assert_true(PollError("x") != PollError("y"))
    assert_false(PollError("x") != PollError("x"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
