# =============================================================================
# test_tunnel_bytes.mojo -- the tunnel carries bytes both ways (ssh_tunnel.mojo, ssh_host_port.mojo, ssh_access.mojo).
# =============================================================================
#
# The gate of step H13: a tunnel relays what the client sends to the host's sshd and what the host sends to the client, in order, and
# a client's close ends its input only. `test_the_tunnel_carries_bytes_both_ways` runs the relay against a real host end on loopback: a
# listener of this process on 127.0.0.1, port 0, stands for the host's sshd, and the relay dials it with its own TCP dialer; a scripted
# client (open, data, close) is fed to the tunnel as the decoded frames the h2 serve will hand it. Nothing sleeps and nothing is timed:
# the test steps the relay and the host end round after round until the condition it waits for holds, within a budget of rounds.
# The same script runs over the in-memory host port (`DuplexConn`), which holds 64 bytes a direction so that writes go in parts.
#
# Ports (crates/hostkeeper-coordinator/src/ssh_tunnel_tests.rs):
#   `bytes_go_both_ways_and_a_client_close_ends_its_input_only` -> test_the_tunnel_carries_bytes_both_ways (on a real socket) and
#   test_the_tunnel_carries_bytes_both_ways_over_the_in_memory_host (the same script on the in-memory host).
# Added (no Rust twin; the Rust has the limit in `a_client_that_ends_or_breaks_the_protocol_ends_its_tunnel`, which is in test_ssh_tunnel):
#   test_a_frame_of_sixteen_kib_goes_whole_and_one_byte_more_is_refused, and the host's side of the boundary in the same test.
# The h2 serve of `ssh_tunnel_serve_tests.rs` is step H14's (komira's gRPC server has no bidirectional stream): the frames are what the
# serve decodes and encodes.
#
# Differences from the Rust: the client's frames are offered to the tunnel and its answers taken from it, instead of being the two ends
# of a stream; the host end of the real test is a non-blocking socket read and written by the test in its rounds, where the Rust's
# is a task.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.runtime.tcp_stream import TcpListener
from libc.owned_fd import OwnedFd

from hostkeeper_coordinator_fleet.stream_port import DuplexConn, PollStream
from hostkeeper_proto.ssh import TunnelFrame

from hostkeeper_coordinator_ssh.ssh_book import Cause
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer, TcpHost
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, operator_caller
from hostkeeper_coordinator_ssh.ssh_tunnel import MAX_FRAME, close_frame, data_frame
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST, TunnelRig, rig_limits

comptime BUDGET: Int = 20000
"""The most rounds a condition is waited for: a round steps the relay and the host end once each."""


struct Seen(Movable):
    """What each end of the tunnel saw, in order."""

    var at_host: List[UInt8]
    """The bytes the host end read."""
    var host_eof: Bool
    """The host end read the end of its stream."""
    var at_client: List[UInt8]
    """The bytes of the data frames the client took."""
    var kinds: List[String]
    """The frames the client took: `opened`, `data` and `close:<cause>`."""
    var sizes: List[Int]
    """The sizes of the data frames the client took."""
    var login_user: String

    def __init__(out self):
        self.at_host = List[UInt8]()
        self.host_eof = False
        self.at_client = List[UInt8]()
        self.kinds = List[String]()
        self.sizes = List[Int]()
        self.login_user = String()


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _round[H: PollStream](mut rig: TunnelRig, mut host: H, mut seen: Seen, id: UInt64) raises:
    """One round: the relay is stepped, the host end reads what came, and the client takes the frames that are queued."""
    _ = rig.tunnels.value().run(NOW, 4)
    if not seen.host_eof:
        var got = host.try_read(seen.at_host, 4096)
        if got == 0:
            seen.host_eof = True
    while True:
        var frame = rig.tunnels.value().take(id)
        if not frame:
            break
        var f = frame.take()
        if f._oneof0_case == 4:
            seen.kinds.append("opened")
            seen.login_user = f.opened.value().login_user.copy()
        elif f._oneof0_case == 2:
            seen.kinds.append("data")
            seen.sizes.append(len(f.data.value()))
            for i in range(len(f.data.value())):
                seen.at_client.append(f.data.value()[i])
        elif f._oneof0_case == 3:
            seen.kinds.append("close:" + f.close.value().cause)


def _until_host_has[H: PollStream](mut rig: TunnelRig, mut host: H, mut seen: Seen, id: UInt64, count: Int) raises:
    for _ in range(BUDGET):
        if len(seen.at_host) >= count:
            return
        _round(rig, host, seen, id)
    assert_true(len(seen.at_host) >= count, "the host did not get its bytes within the budget")


def _until_client_has[H: PollStream](mut rig: TunnelRig, mut host: H, mut seen: Seen, id: UInt64, count: Int) raises:
    for _ in range(BUDGET):
        if len(seen.at_client) >= count:
            return
        _round(rig, host, seen, id)
    assert_true(len(seen.at_client) >= count, "the client did not get its bytes within the budget")


def _until_host_eof[H: PollStream](mut rig: TunnelRig, mut host: H, mut seen: Seen, id: UInt64) raises:
    for _ in range(BUDGET):
        if seen.host_eof:
            return
        _round(rig, host, seen, id)
    assert_true(seen.host_eof, "the host did not read the end of its stream within the budget")


def _until_ended[H: PollStream](mut rig: TunnelRig, mut host: H, mut seen: Seen, id: UInt64) raises:
    for _ in range(BUDGET):
        if len(seen.kinds) > 0 and seen.kinds[len(seen.kinds) - 1].startswith("close:"):
            return
        _round(rig, host, seen, id)
    assert_true(False, "the tunnel did not end within the budget")


def _send[
    H: PollStream
](mut rig: TunnelRig, mut host: H, mut seen: Seen, id: UInt64, frame: TunnelFrame) raises:
    """Offers the client's frame: taken when the relay would read the client, so the rounds go on until then."""
    for _ in range(BUDGET):
        if rig.tunnels.value().offer_frame(id, frame.copy()):
            return
        _round(rig, host, seen, id)
    assert_true(False, "the tunnel did not read the client within the budget")


def _host_writes[H: PollStream](mut host: H, bytes: List[UInt8]) raises:
    """The host end writes all of `bytes` (the room of its stream may take them in parts)."""
    var sent = 0
    for _ in range(BUDGET):
        if sent >= len(bytes):
            break
        sent += host.try_write(Span(bytes)[sent:])
    assert_equal(sent, len(bytes))


def _joined(*parts: String) -> List[UInt8]:
    var out = List[UInt8]()
    for part in parts:
        for b in String(part).as_bytes():
            out.append(b)
    return out^


def _script[H: PollStream](mut rig: TunnelRig, mut host: H, id: UInt64, serial: UInt64) raises:
    """The exchange of the gate, over whichever host end `host` is."""
    var seen = Seen()
    var greeting = "SSH-2.0-host\r\n"
    var first = "SSH-2.0-client\r\n"
    var second = "a second frame of the client, longer than the room of the in-memory stream"
    var third = "last words"
    var reply = "reply: the host got three frames\r\n"
    var late = "late bytes, after the client's close"

    # The first answer is `opened`, with the account to log in as.
    _round(rig, host, seen, id)
    assert_equal(seen.kinds[0], "opened")
    assert_equal(seen.login_user, "root")

    # The host speaks first, as sshd does; its bytes reach the client.
    _host_writes(host, _joined(greeting))
    _until_client_has(rig, host, seen, id, greeting.byte_length())
    assert_equal(seen.at_client, _joined(greeting))

    # Every client byte reaches the host, in order.
    _send(rig, host, seen, id, data_frame(_joined(first)))
    _send(rig, host, seen, id, data_frame(_joined(second)))
    _send(rig, host, seen, id, data_frame(_joined(third)))
    var sent = _joined(first, second, third)
    _until_host_has(rig, host, seen, id, len(sent))
    assert_equal(seen.at_host, sent)

    # Every host byte reaches the client, in order.
    _host_writes(host, _joined(reply))
    _until_client_has(rig, host, seen, id, greeting.byte_length() + reply.byte_length())
    assert_equal(seen.at_client, _joined(greeting, reply))

    # The client's close half-closes the host's socket: the host reads the end of its stream, the tunnel goes on, and what the host
    # says afterwards still reaches the client.
    _send(rig, host, seen, id, close_frame("eof"))
    _until_host_eof(rig, host, seen, id)
    assert_true(rig.tunnels.value().is_live(id))
    assert_false(Bool(rig.tunnels.value().ended(id)))
    assert_false(rig.tunnels.value().offer_frame(id, data_frame(_joined("more"))), "after a close the client is read no more")
    _host_writes(host, _joined(late))
    _until_client_has(rig, host, seen, id, greeting.byte_length() + reply.byte_length() + late.byte_length())
    assert_equal(seen.at_client, _joined(greeting, reply, late))

    # The host closes: the tunnel ends `host_closed`, the client is told, and the registry is empty.
    host.close()
    seen.host_eof = True
    _until_ended(rig, host, seen, id)
    assert_equal(seen.kinds[len(seen.kinds) - 1], "close:host_closed")
    assert_equal(seen.kinds[0], "opened")
    for i in range(1, len(seen.kinds) - 1):
        assert_equal(seen.kinds[i], "data")
    assert_equal(rig.tunnels.value().count(), 0)
    assert_equal(rig.tunnels.value().slots(), 0)
    assert_false(rig.tunnels.value().is_live(id))

    # The book holds the open and the close, with the bytes each way.
    var up = len(sent)
    var down = greeting.byte_length() + reply.byte_length() + late.byte_length()
    var lines = rig.book_lines()
    assert_equal(len(lines), 2)
    assert_equal(
        lines[0],
        "operator|ssh_tunnel_open|node-07|{\"tunnel\":" + String(id) + ",\"serial\":" + String(serial) + ",\"address\":\"127.0.0.1\",\"instance\":\"inst-a\"}",
    )
    assert_equal(
        lines[1],
        "operator|ssh_tunnel_close|node-07|{\"tunnel\":"
        + String(id)
        + ",\"cause\":\"host_closed\",\"bytes_up\":"
        + String(up)
        + ",\"bytes_down\":"
        + String(down)
        + ",\"seconds_open\":0}",
    )
    assert_equal(len(rig.book.tunnel_ids()), 0)


# Proves: over a real socket, a tunnel opened through the whole call (operator, certificate, book, dial) answers `opened` first, relays every
# client byte to a listener on loopback in order, relays every byte the listener writes to the client in order, half-closes the host's
# socket at the client's close while the host's later bytes still arrive, ends `host_closed` when the host closes, and leaves the book
# its open and its close with the bytes each way.
# Catches: bytes lost, doubled or reordered by a partial write or read; a client close that ends the whole tunnel; a host that is never
# told the client is done; a close without its byte counts.
def test_the_tunnel_carries_bytes_both_ways() raises:
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(8))
    var port = listener.local_port()
    var rig = TunnelRig("bytes_tcp", rig_limits(port), Dialer())
    rig.hear(String(HOST), "127.0.0.1")
    var serial = rig.certificate("operator", String(HOST), 3600)
    var id = rig.open(operator_caller(), String(HOST), serial)
    var accepted = Int32(-1)
    for _ in range(BUDGET):
        var taken = listener.try_accept()
        if taken.is_ready():
            accepted = Int32(Int(taken.value()))
            break
    assert_true(accepted >= 0, "the relay's dial did not reach the listener")
    var host = TcpHost(OwnedFd(accepted))
    _script(rig, host, id, serial)


# Proves: the same exchange over the in-memory host port, whose streams hold 64 bytes a direction, so every write of the relay and of the
# host goes in parts.
# Catches: a relay that drops the rest of a frame its host took in part, or reads the client again before the last frame is written.
def test_the_tunnel_carries_bytes_both_ways_over_the_in_memory_host() raises:
    var dialer = Dialer.scripted()
    var conn = DuplexConn(64)
    var host = conn.peer()
    dialer.push(conn^)
    var rig = TunnelRig("bytes_memory", rig_limits(22), dialer.copy())
    rig.hear(String(HOST), "127.0.0.1")
    var serial = rig.certificate("operator", String(HOST), 3600)
    var id = rig.open(operator_caller(), String(HOST), serial)
    assert_equal(len(dialer.dialed()), 1)
    assert_equal(dialer.dialed()[0], "127.0.0.1:22")
    _script(rig, host, id, serial)


# Proves: a client frame of exactly 16 KiB is relayed whole, a host's write of 16 KiB and 5 bytes reaches the client as a frame of 16 KiB
# and one of 5, and a client frame of one byte more ends the tunnel `error`, with the close told to the client and written to the book.
# Catches: a frame limit off by one either way, a host read that is not cut at the frame size, and an over-long frame that is relayed.
def test_a_frame_of_sixteen_kib_goes_whole_and_one_byte_more_is_refused() raises:
    var dialer = Dialer.scripted()
    var conn = DuplexConn(40_000)
    var host = conn.peer()
    dialer.push(conn^)
    var rig = TunnelRig("bytes_frame", rig_limits(22), dialer.copy())
    rig.hear(String(HOST), "127.0.0.1")
    var serial = rig.certificate("operator", String(HOST), 3600)
    var id = rig.open(operator_caller(), String(HOST), serial)
    var seen = Seen()
    var whole = List[UInt8](length=MAX_FRAME, fill=7)
    _send(rig, host, seen, id, data_frame(whole))
    _until_host_has(rig, host, seen, id, MAX_FRAME)
    assert_equal(seen.at_host, whole)
    _host_writes(host, List[UInt8](length=MAX_FRAME + 5, fill=9))
    _until_client_has(rig, host, seen, id, MAX_FRAME + 5)
    assert_equal(len(seen.sizes), 2)
    assert_equal(seen.sizes[0], MAX_FRAME)
    assert_equal(seen.sizes[1], 5)
    _send(rig, host, seen, id, data_frame(List[UInt8](length=MAX_FRAME + 1, fill=1)))
    _until_ended(rig, host, seen, id)
    assert_equal(seen.kinds[len(seen.kinds) - 1], "close:error")
    assert_equal(len(seen.at_host), MAX_FRAME)
    var lines = rig.book_lines()
    assert_equal(
        lines[1],
        "operator|ssh_tunnel_close|node-07|{\"tunnel\":"
        + String(id)
        + ",\"cause\":\"error\",\"bytes_up\":"
        + String(MAX_FRAME)
        + ",\"bytes_down\":"
        + String(MAX_FRAME + 5)
        + ",\"seconds_open\":0}",
    )


# Proves: a host that resets the connection (it closes with bytes of the client's unread) ends the tunnel `error`, told to the client and
# written to the book (the close line carries the cause `error`), as a host that closes cleanly ends it `host_closed`. The reset is the
# kernel's: the host's end is closed while the bytes the relay wrote to it are still unread, and a close with unread bytes sends a reset,
# never an end of stream, so the relay's next read raises and the cause is exactly `error`.
# Catches: a socket error taken for an end of stream, or one that leaves the tunnel held.
def test_a_host_that_resets_the_connection_ends_the_tunnel_with_an_error() raises:
    var listener = TcpListener.bind_loopback(UInt16(0), Int32(8))
    var rig = TunnelRig("bytes_reset", rig_limits(listener.local_port()), Dialer())
    rig.hear(String(HOST), "127.0.0.1")
    var serial = rig.certificate("operator", String(HOST), 3600)
    var id = rig.open(operator_caller(), String(HOST), serial)
    var accepted = Int32(-1)
    for _ in range(BUDGET):
        var taken = listener.try_accept()
        if taken.is_ready():
            accepted = Int32(Int(taken.value()))
            break
    assert_true(accepted >= 0)
    var host = TcpHost(OwnedFd(accepted))
    assert_true(rig.tunnels.value().offer_frame(id, data_frame(_joined("bytes the host never reads"))))
    for _ in range(BUDGET):
        _ = rig.tunnels.value().run(NOW, 4)
        if rig.tunnels.value().bytes_up(id) > 0:
            break
    assert_true(rig.tunnels.value().bytes_up(id) > 0)
    host.close()
    var last = String()
    for _ in range(BUDGET):
        _ = rig.tunnels.value().run(NOW, 4)
        var frame = rig.tunnels.value().take(id)
        if frame and frame.value()._oneof0_case == 3:
            last = frame.value().close.value().cause.copy()
        if rig.tunnels.value().count() == 0 and not frame:
            break
    assert_equal(last, "error")
    assert_equal(rig.tunnels.value().count(), 0)
    assert_equal(len(rig.book.tunnel_ids()), 0)
    var lines = rig.book_lines()
    assert_equal(len(lines), 2)
    assert_true("|ssh_tunnel_close|node-07|" in lines[1])
    assert_true("\"cause\":\"error\"" in lines[1])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
