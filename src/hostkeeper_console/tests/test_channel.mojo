# =============================================================================
# test_channel.mojo -- the bounded queue the bridge and the scripted serial port are built on (channel.mojo).
# =============================================================================
#
# Ports: nothing by name; the Rust crate used tokio's mpsc channels, whose documented behaviour the bridge tests rely on
# (crates/hostkeeper-console/src/bridge_tests.rs). These tests pin the same behaviour of the queue that replaces them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.channel import (
    RECV_DISCONNECTED,
    RECV_EMPTY,
    RECV_OK,
    SEND_CLOSED,
    SEND_FULL,
    SEND_OK,
    channel,
)


def _msg(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


# Proves: a queue holds its capacity in messages, in order, refuses the next with FULL (and keeps the refused message out), and
# takes one more once one was received.
# Catches: a queue without a bound (memory without end behind a stuck reader), and messages merged or reordered.
def test_a_queue_is_bounded_and_ordered() raises:
    var ends = channel(2)
    var tx = ends[0].copy()
    var rx = ends[1].copy()
    assert_equal(tx.try_send(_msg("a")), SEND_OK)
    assert_equal(tx.try_send(_msg("b")), SEND_OK)
    assert_false(tx.has_room())
    assert_equal(tx.try_send(_msg("c")), SEND_FULL)
    assert_equal(rx.queued(), 2)
    var got = List[UInt8]()
    assert_equal(rx.try_recv(got), RECV_OK)
    assert_equal(String(unsafe_from_utf8=Span(got)), "a")
    assert_true(tx.has_room())
    assert_equal(tx.try_send(_msg("c")), SEND_OK)
    assert_equal(rx.try_recv(got), RECV_OK)
    assert_equal(String(unsafe_from_utf8=Span(got)), "b")
    assert_equal(rx.try_recv(got), RECV_OK)
    assert_equal(String(unsafe_from_utf8=Span(got)), "c")
    assert_equal(rx.try_recv(got), RECV_EMPTY)
    assert_false(rx.is_drained())


# Proves: a capacity below one is one message, as a channel of none cannot carry anything.
# Catches: a queue that refuses every send.
def test_a_capacity_below_one_is_one() raises:
    var ends = channel(0)
    assert_equal(ends[0].try_send(_msg("a")), SEND_OK)
    assert_equal(ends[0].try_send(_msg("b")), SEND_FULL)


# Proves: a closed sender lets the receiver read what is queued and then reports DISCONNECTED, and refuses later sends; a closed
# receiver drops what is queued, is seen by the sender, and refuses every send.
# Catches: a tab that closes and leaves the bridge waiting for ever, and bytes read after their reader went away.
def test_closing_either_end_is_seen_by_the_other() raises:
    var first = channel(2)
    assert_equal(first[0].try_send(_msg("a")), SEND_OK)
    first[0].close()
    assert_false(first[1].is_drained())
    var got = List[UInt8]()
    assert_equal(first[1].try_recv(got), RECV_OK)
    assert_true(first[1].is_drained())
    assert_equal(first[1].try_recv(got), RECV_DISCONNECTED)
    assert_equal(first[0].try_send(_msg("b")), SEND_CLOSED)
    assert_false(first[0].is_closed())

    var second = channel(2)
    assert_equal(second[0].try_send(_msg("a")), SEND_OK)
    second[1].close()
    assert_true(second[0].is_closed())
    assert_equal(second[1].queued(), 0)
    assert_equal(second[0].try_send(_msg("b")), SEND_CLOSED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
