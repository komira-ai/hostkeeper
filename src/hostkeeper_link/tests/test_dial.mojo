# =============================================================================
# test_dial.mojo -- the bounds of a connection: the share of an address, the deadlines of a staged connection, the stream loops.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/dial.rs and shares.rs, re-expressed on `stream_io` (the Rust bounded a
# `TcpStream` with socket timeouts): a loop ends `TIMED_OUT` when its deadline is reached on the link's clock, which a test moves
# with `FakeClock.advance` and which the loop reads, so no wait is needed and no duration is asserted. Not ported: the black hole
# of shares.rs (a connect that never answers cannot be made on a loopback; the refused first address is test_mtls_link's), and the
# staged transport itself, which komira's connector replaces.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.runtime.runtime import PerCoreAsyncRuntime
from http_core.transport.kernel_tcp import KernelTcpConnector

from hostkeeper_steps.fakes import FakeClock
from hostkeeper_testkit.loopback import bind_loopback

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.dial import CALL_SECS, LOOKUP_SECS, dial_tls, failure_of, is_dial_failure
from hostkeeper_link.ports import LinkError, TrustFault
from hostkeeper_link.stream_io import Deadline, LinkRuntime, left_of, new_reactor, read_to_end, share_of, write_all


def _refused() -> Int:
    """ECONNREFUSED on this platform: 111 on Linux, 61 on a Mac."""
    comptime if CompilationTarget.is_macos():
        return 61
    else:
        return 111


# Proves the share of an address is an equal part of the call's seconds and never under one second. Catches a share of zero
# that would dial with no time, or a share bigger than the whole.
def test_the_share_of_an_address_is_an_equal_part_and_at_least_a_second() raises:
    assert_equal(share_of(10, 1), UInt64(10))
    assert_equal(share_of(10, 2), UInt64(5))
    assert_equal(share_of(10, 3), UInt64(3))
    assert_equal(share_of(10, 100), UInt64(1))
    assert_equal(share_of(0, 4), UInt64(1))
    assert_equal(share_of(10, 0), UInt64(10))


# Proves a staged connection holds its share until its handshake and its whole bound after, and the share is never more than the
# whole. Catches a handshake allowed the request's time, or a request cut at the share.
def test_a_staged_connection_holds_its_share_until_the_handshake_and_its_bound_after() raises:
    var deadline = Deadline.staged(100, 3, 10)
    assert_equal(deadline.at(False), UInt64(103))
    assert_equal(deadline.at(True), UInt64(110))
    var capped = Deadline.staged(100, 30, 10)
    assert_equal(capped.at(False), UInt64(110))
    assert_equal(CALL_SECS, UInt64(10))
    assert_equal(LOOKUP_SECS, UInt64(5))


# Proves the seconds left are counted on the injected clock and end at zero when the deadline is reached or passed. Catches a
# clock of the wall.
def test_the_seconds_left_follow_the_injected_clock() raises:
    var clock = FakeClock()
    var deadline = clock.mono_secs() + 10
    assert_equal(left_of(clock, deadline), UInt64(10))
    clock.advance(4)
    assert_equal(left_of(clock, deadline), UInt64(6))
    clock.advance(6)
    assert_equal(left_of(clock, deadline), UInt64(0))
    clock.advance(1)
    assert_equal(left_of(clock, deadline), UInt64(0))


# Proves a read and a write whose deadline is reached on the clock end TIMED_OUT before they touch the stream, and a write that
# is within its deadline is carried by a connection to a listening address. Catches a loop that waits for the descriptor past its
# bound, or a write that is not carried.
def test_a_call_ends_at_its_bound_on_the_clock() raises:
    var bound = bind_loopback()
    var reactor = new_reactor()
    var connector = KernelTcpConnector.new()
    var stream = connector.connect[LinkRuntime](reactor, UInt32(0x0100007F), UInt16(bound.port))
    var clock = FakeClock()
    var data = List[UInt8](length=64, fill=UInt8(7))
    write_all(stream, reactor, clock, clock.mono_secs() + 5, Span(data))
    var timed_out = False
    try:
        _ = read_to_end(stream, reactor, clock, clock.mono_secs(), 100)
    except e:
        timed_out = e == LinkError.transport(ErrorKind.TIMED_OUT)
    assert_true(timed_out)
    var write_out = False
    try:
        write_all(stream, reactor, clock, clock.mono_secs(), Span(data))
    except e:
        write_out = e == LinkError.transport(ErrorKind.TIMED_OUT)
    assert_true(write_out)
    _ = bound^


# Proves a failure of the dial is told from a failure of a call by its text, and a handshake that names a certificate is the
# server's certificate refused. Catches a refused certificate read as a transport error, or a call failure that goes on to the
# next address.
def test_a_dial_failure_is_told_by_its_text() raises:
    assert_true(is_dial_failure("TlsConnector.connect: handshake failed (s2n_errno=1, msg='x')"))
    assert_true(is_dial_failure("HttpError[CONNECT_FAILED]: refused"))
    assert_true(is_dial_failure("TcpStream.connect: failed (errno=111)"))
    assert_false(is_dial_failure("[grpc:13] boom"))
    assert_false(is_dial_failure("HttpError[TIMEOUT]"))
    assert_equal(
        failure_of("TlsConnector.connect: handshake failed (s2n_errno=1, msg='Certificate is untrusted')"),
        LinkError.untrusted(TrustFault.SERVER_CERTIFICATE),
    )
    assert_equal(
        failure_of("TcpStream.connect: failed (errno=" + String(_refused()) + ")"),
        LinkError.transport(ErrorKind.CONNECTION_REFUSED),
    )
    assert_equal(failure_of("HttpError[TIMEOUT]: slow"), LinkError.transport(ErrorKind.TIMED_OUT))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
