# =============================================================================
# test_ssh_host_port.mojo -- the real connection to a host's sshd, and its failures (ssh_host_port.mojo).
# =============================================================================
#
# Proves that the dialer and the TCP host port keep what `a_host_that_cannot_be_dialled_gives_no_connection` of
# crates/hostkeeper-coordinator/src/ssh_tunnel_poll_tests.rs pins (a host that cannot be reached gives no connection), and what the
# byte-carrying test (test_tunnel_bytes) does not reach: each way a dial or a socket fails. Everything is on the loopback of this
# process, on ports the kernel gives.
# Not here: a dial that times out (it needs an address that drops packets, which no hermetic test has), and the write half of a socket
# whose peer went away (the kernel's timing, not the port's).
# Differences from the Rust: the dial is one call that returns none, where the Rust's is a future that times out.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.runtime.tcp_stream import TcpListener
from libc.owned_fd import OwnedFd

from hostkeeper_coordinator_fleet.stream_port import DuplexConn, PollStream

from hostkeeper_coordinator_ssh.ssh_host_port import Dialer, HostConn, TcpHost


# Catches: a dial that does not reach a listener that is there, or one that reads the answer of the listener that is not.
def test_a_listener_is_reached_and_a_closed_port_gives_no_connection() raises:
    """Proves: the real dialer gets a connection to a listener on loopback, gives none for a port nothing listens on, for text that is
    no IP address and for an IPv6 address nothing listens on; a real dialer has dialled nothing it can list."""
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(4))
    var port = listener.local_port()
    var dialer = Dialer()
    var reached = dialer.dial("127.0.0.1", port, 5000)
    assert_true(Bool(reached))
    assert_equal(len(dialer.dialed()), 0)
    _ = reached^
    _ = listener^
    assert_false(Bool(dialer.dial("127.0.0.1", port, 5000)))
    assert_false(Bool(dialer.dial("not an address", port, 5000)))
    assert_false(Bool(dialer.dial("::1", port, 5000)))


# Catches: a scripted dialer that hands out a connection it was not given, or forgets what it was asked.
def test_a_scripted_dialer_gives_its_connections_in_order_and_records_each_dial() raises:
    """Proves: the scripted dialer answers each dial with the next connection it holds, none when it holds none, and lists every
    `address:port` it was asked for."""
    var dialer = Dialer.scripted()
    dialer.push(DuplexConn(8))
    assert_true(Bool(dialer.dial("192.0.2.7", 22, 100)))
    assert_false(Bool(dialer.dial("192.0.2.8", 2222, 100)))
    var asked = dialer.dialed()
    assert_equal(len(asked), 2)
    assert_equal(asked[0], "192.0.2.7:22")
    assert_equal(asked[1], "192.0.2.8:2222")


def _raises_on_read(mut host: TcpHost, max: Int) -> String:
    var into = List[UInt8]()
    try:
        _ = host.try_read(into, max)
    except why:
        return String(why)
    return String("")


def _raises_on_write(mut host: TcpHost) -> String:
    var one = List[UInt8](length=1, fill=1)
    try:
        _ = host.try_write(Span(one))
    except why:
        return String(why)
    return String("")


# Catches: a socket that fails taken for one that would block, and a closed port that still answers.
def test_a_socket_that_fails_raises_and_a_closed_one_says_so() raises:
    """Proves: a read of no bytes and any read or write after `close` raise; a shutdown after `close` does nothing; `fd` is the descriptor, then -1."""
    var bad = TcpHost(OwnedFd(Int32(-1)))
    assert_equal(bad.fd(), Int32(-1))
    assert_equal(_raises_on_read(bad, 0), "a read must ask for at least one byte")
    bad.shutdown_write()
    bad.close()
    assert_equal(bad.fd(), Int32(-1))
    assert_equal(_raises_on_read(bad, 16), "the stream is closed")
    assert_equal(_raises_on_write(bad), "the stream is closed")
    bad.shutdown_write()
    var shut = TcpHost(OwnedFd(Int32(-1)))
    var conn = HostConn(shut^)
    conn.shutdown_write()
    conn.close()
    var into = List[UInt8]()
    var closed = False
    try:
        _ = conn.try_read(into, 4)
    except:
        closed = True
    assert_true(closed)
    var one = List[UInt8](length=1, fill=1)
    var wrote = False
    try:
        _ = conn.try_write(Span(one))
    except:
        wrote = True
    assert_true(wrote)


def _accept(listener: TcpListener) raises -> TcpHost:
    """The connection the listener has waiting, as a host port (the test's own end)."""
    for _ in range(100_000):
        var taken = listener.try_accept()
        if taken.is_ready():
            return TcpHost(OwnedFd(Int32(Int(taken.value()))))
    raise Error("no connection was waiting at the listener")


# Catches: a socket that would block taken for one that failed or closed, a reset taken for an end of stream, and a shutdown that
# fails lost.
def test_a_full_socket_takes_nothing_and_a_reset_one_fails() raises:
    """Proves: a write to a socket whose peer reads nothing takes bytes until the kernel's buffers are full and then takes 0 (it would
    block); after the peer closed with bytes unread, a read raises (the reset) and a write raises; after a shutdown the next read raises (when the
    system refused the shutdown of a reset socket) or reads the end of the stream; `fd` is -1 once closed."""
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(4))
    var dialer = Dialer()
    var got = dialer.dial("127.0.0.1", listener.local_port(), 5000)
    var dialed = got.take()
    var theirs = _accept(listener)
    var chunk = List[UInt8](length=65_536, fill=9)
    var stalled = False
    for _ in range(100_000):
        if dialed.try_write(Span(chunk)) == 0:
            stalled = True
            break
    assert_true(stalled)
    theirs.close()
    assert_equal(theirs.fd(), Int32(-1))
    var into = List[UInt8]()
    var reset = False
    try:
        for _ in range(100_000):
            _ = dialed.try_read(into, 4096)
    except:
        reset = True
    assert_true(reset)
    var wrote = False
    try:
        for _ in range(100_000):
            _ = dialed.try_write(Span(chunk))
    except:
        wrote = True
    assert_true(wrote)
    dialed.shutdown_write()
    var refused_after = False
    var ended = False
    try:
        for _ in range(100_000):
            var got = dialed.try_read(into, 4096)
            if got == 0:
                ended = True
                break
    except:
        refused_after = True
    assert_true(refused_after or ended)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
