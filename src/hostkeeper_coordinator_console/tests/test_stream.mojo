# =============================================================================
# test_stream.mojo -- the console's stream over a WebSocket, on a scripted ipmitool and a fake dial: the bytes both ways, how a
# stream ends (the device, the client, an operator, a failure to reach the device), what the client is told and what is written
# (stream.mojo, device.mojo, attach.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/stream_tests.rs): bytes_cross_the_bridge_both_ways_unchanged,
# sol_deactivates_when_the_browser_leaves, a_foreign_sol_holder_is_bmc_sol_busy_and_is_not_deactivated,
# a_failure_after_the_upgrade_is_a_close_code_and_reason, an_operators_close_ends_the_stream_with_its_code,
# a_client_that_breaks_the_protocol_is_closed_with_its_code.
#
# Not ported: a_device_or_operator_gone_by_the_attach_closes_the_stream, a_deactivation_that_cannot_be_made_still_ends_the_session,
# a_client_that_reads_nothing_is_cut_at_the_grace and the_stream_is_bridged_from_the_first_byte_unread are ported in
# test_stream_end.mojo; an_upgraded_connection_leaves_the_patience_timer_and_counts_against_the_session_cap runs the real listener
# over TLS and is the lane's (step H14).
#
# Differences from the Rust: no tasks and no sockets: the test steps the stream (`run`) and reads the client's end of an in-memory
# connection. Time is the coordinator's manual clock.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ
from hostkeeper_console.ipmi import SOL_ESCAPE, ShellError
from hostkeeper_console.scripted import Seen, SolHost, one, three, two
from hostkeeper_console.sol import PAYLOAD_STATUS, SOL_DEACTIVATE, SOL_INFO
from hostkeeper_proto.console import CloseConsoleRequest, ListConsoleSessionsRequest

from hostkeeper_coordinator_console.sessions import console_close, console_list
from hostkeeper_coordinator_console.testing import Fixture, MAC, MAC_ADDRESS, NODE, NODE_BMC_ANSWER, caller, session_id
from hostkeeper_coordinator_console.testing_stream import Attachment, Client, Frame, PEER, attach, bytes_of, masked, run

comptime BANNER = "[SOL Session operational.  Use \xff? for help]\n"
comptime INFO = "Volatile Bit Rate (kbps)        : 115.2\nNon-Volatile Bit Rate (kbps)    : 115.2\n"
comptime NO_SESSION = "Error: Unable to establish IPMI v2 / RMCP+ session\n"


def _serial(f: Fixture) -> SolHost:
    """Scripts the activating session of `node-02` and the deactivating one after it."""
    var host = f.tool.sol_session(three(String(NODE_BMC_ANSWER), " 01 00 00\n", INFO))
    f.tool.session(two(String(NODE_BMC_ANSWER), ""))
    return host^


def _asked(f: Fixture) -> List[String]:
    var out = List[String]()
    var seen = f.tool.seen()
    for i in range(len(seen)):
        if seen[i].kind == Seen.OPEN:
            out.append(String("open escape=", "some" if seen[i].escape else "none"))
        elif seen[i].kind == Seen.ASK:
            out.append(seen[i].command)
        else:
            out.append("closed")
    return out^


def _contains(items: List[String], wanted: String) -> Bool:
    for i in range(len(items)):
        if items[i] == wanted:
            return True
    return False


def _last_line(f: Fixture) raises -> String:
    var lines = f.lines()
    return lines[len(lines) - 1]


def _without_ended(line: String) -> String:
    """The line with its `ended_unix` detail left out."""
    var kept = List[String]()
    var parts = line.split("; ")
    for i in range(len(parts)):
        if not String(parts[i]).startswith("ended_unix="):
            kept.append(String(parts[i]))
    return String("; ").join(kept)


def _close_of(mut client: Client) raises -> Frame:
    """The last frame the client reads, which must be a close."""
    var frames = client.frames()
    var last = frames[len(frames) - 1].copy()
    assert_equal(Int(last.opcode), 8)
    return last^


def _expect_close(mut client: Client, code: Int, cause: String) raises:
    var close = _close_of(client)
    assert_equal(close.close_code(), code)
    assert_equal(close.close_reason(), cause)


def _detail(kind: String, cause: String, secs: Int, to_device: Int, to_client: Int) -> String:
    return String(
        "session=", session_id(1), "; kind=", kind, "; opened_by=alice; cause=", cause, "; peer=", PEER, "; secs=", secs,
        "; to_device=", to_device, "; to_client=", to_client,
    )


def _reason_of(line: String) -> String:
    """The reason of a line `by | action | node | reason`."""
    var parts = line.split(" | ")
    return String(parts[3])


# Proves: a Mac's bytes cross the bridge both ways unchanged (binary and text frames to the device, the device's bytes in binary
# frames), the session lists as attached, the dial was made at the Mac's address, and when the device ends the client is closed with
# 1000 `device_closed` and the close line counts the bytes each way.
# Catches: a byte changed in the bridge, a session that is not marked attached, and a close line that loses a count.
def test_bytes_cross_the_bridge_both_ways_unchanged() raises:
    var f = Fixture("stream-screen")
    var mac = f.console.dial.expect_connection()
    var a = attach(f, "alice", String(MAC))
    var every = List[UInt8]()
    for i in range(256):
        every.append(UInt8(i))
    a.client.binary(every)
    a.client.text("RFB 003.008\n")
    _ = run(f, a, 20)
    var got = List[UInt8]()
    _ = mac.try_read(got, 4096)
    assert_equal(len(got), 268)
    for i in range(256):
        assert_equal(Int(got[i]), i)
    assert_equal(String(unsafe_from_utf8=Span(got)[256:]), "RFB 003.008\n")
    _ = mac.try_write(Span(every))
    _ = run(f, a, 20)
    var frames = a.client.frames()
    var total = 0
    for i in range(len(frames)):
        total += len(frames[i].payload)
    assert_equal(total, 256)
    assert_equal(len(f.console.dial.dialled()), 1)
    assert_equal(f.console.dial.dialled()[0], MAC_ADDRESS)
    var listed = console_list(f.console, f.rig.c, caller("alice"), ListConsoleSessionsRequest())
    assert_true(listed.sessions[0].attached)
    mac.close()
    assert_true(run(f, a))
    _expect_close(a.client, 1000, "device_closed")
    assert_equal(len(f.console.table.live), 0)
    assert_equal(_without_ended(_reason_of(_last_line(f))), _detail("screen", "device_closed", 0, 268, 256))


# Proves: a serial console's banner is not shown to the client, what the host says is, the escape byte the client types is
# dropped, and when the client closes the payload is deactivated after the tool's end; the close line names the operator and counts
# the seconds (from the attach to the close) and the bytes.
# Catches: an escape byte that reaches the tool, a session left active at the BMC, and a close line that names the coordinator.
def test_sol_deactivates_when_the_browser_leaves() raises:
    var f = Fixture("stream-serial")
    var host = _serial(f)
    var a = attach(f, "alice", String(NODE))
    var said = bytes_of(BANNER)
    var login = bytes_of("login: ")
    for i in range(len(login)):
        said.append(login[i])
    _ = host.say(Span(said))
    _ = run(f, a, 20)
    var shown = List[UInt8]()
    var frames = a.client.frames()
    for i in range(len(frames)):
        for j in range(len(frames[i].payload)):
            shown.append(frames[i].payload[j])
    assert_equal(String(unsafe_from_utf8=Span(shown)), "login: ")
    var typed = bytes_of("root")
    typed.append(0xFF)
    typed.append(13)
    a.client.binary(typed)
    _ = run(f, a, 20)
    var got = host.take_typed()
    assert_true(Bool(got))
    assert_equal(len(got.value()), 5)
    assert_equal(got.value()[4], 13)
    f.rig.at(2042)
    var close_payload = List[UInt8]()
    close_payload.append(3)
    close_payload.append(0xE8)
    a.client.send(masked(8, Span(close_payload)))
    assert_true(run(f, a))
    _expect_close(a.client, 1000, "client_left")
    assert_true(_contains(_asked(f), String(SOL_DEACTIVATE)))
    assert_true(_last_line(f).startswith("alice | console_close | node-02 |"))
    assert_equal(_without_ended(_reason_of(_last_line(f))), _detail("serial", "client_left", 42, 5, 7))
    assert_equal(f.tool.unused(), 0)


# Proves: a BMC whose payload another session holds closes the stream 4002 `bmc_sol_busy` and nothing is deactivated; a payload the
# BMC takes from the session ends it the same way, under the coordinator's name, and is not deactivated either.
# Catches: a foreign holder's session ended by ours.
def test_a_foreign_sol_holder_is_bmc_sol_busy_and_is_not_deactivated() raises:
    var f = Fixture("stream-sol-busy")
    f.tool.session(two(String(NODE_BMC_ANSWER), " 01 01 00\n"))
    var a = attach(f, "alice", String(NODE))
    assert_true(run(f, a))
    _expect_close(a.client, 4002, "bmc_sol_busy")
    assert_equal(f.tool.unused(), 0)
    assert_false(_contains(_asked(f), String(SOL_DEACTIVATE)))

    var g = Fixture("stream-sol-taken")
    var host = g.tool.sol_session(three(String(NODE_BMC_ANSWER), " 01 00 00\n", INFO))
    var b = attach(g, "alice", String(NODE))
    _ = host.say(bytes_of("\r\n"))
    _ = run(g, b, 20)
    assert_equal(len(b.client.frames()), 1)
    host.exit("Error sending SOL data: FAIL\nSOL session closed by BMC\n")
    assert_true(run(g, b))
    _expect_close(b.client, 4002, "bmc_sol_busy")
    assert_false(_contains(_asked(g), String(SOL_DEACTIVATE)))
    assert_true(_last_line(g).startswith("coordinator | console_close"))


def _fails(name: String, code: Int, cause: String, mut f: Fixture) raises:
    var a = attach(f, "alice", String(NODE))
    assert_true(run(f, a), name)
    _expect_close(a.client, code, cause)
    assert_true(_last_line(f).startswith("coordinator | console_close | node-02"), name)
    assert_true(String("cause=", cause, ";") in _last_line(f), name)
    assert_false(_contains(_asked(f), String(SOL_DEACTIVATE)), name)


# Proves: a failure after the upgrade is a close code and reason, under the coordinator's name, with no deactivation: an
# unreachable BMC 4001, one with no free session 4003, a refused credential 4004, another MAC 4009, a tool that cannot run 4013, a
# host that is lost after the attach 4001 (that one is deactivated), a Mac that refuses 4011, a Mac that does not answer 4012.
# Catches: two causes shown as one, and a payload deactivated after a failure that never activated it.
def test_a_failure_after_the_upgrade_is_a_close_code_and_reason() raises:
    var a = Fixture("stream-fail-unreachable")
    a.tool.end_at_start(NO_SESSION)
    a.tool.end_at_start(NO_SESSION)
    _fails("unreachable", 4001, "device_unreachable", a)
    var b = Fixture("stream-fail-full")
    b.tool.end_at_start("insufficient resources for session\n")
    _fails("full", 4003, "bmc_busy", b)
    var c = Fixture("stream-fail-auth")
    c.tool.end_at_start(NO_SESSION)
    c.tool.end_at_start("RAKP 2 HMAC is invalid\n")
    _fails("auth", 4004, "bmc_auth_failed", c)
    var d = Fixture("stream-fail-mismatch")
    d.tool.session(one(" 11 0c c4 7a 00 00 09\n"))
    _fails("mismatch", 4009, "address_mismatch", d)
    var e = Fixture("stream-fail-no-tool")
    e.tool.refuse(ShellError.start())
    _fails("no tool", 4013, "bmc_failed", e)

    var lost = Fixture("stream-fail-lost")
    var host = _serial(lost)
    var l = attach(lost, "alice", String(NODE))
    _ = run(lost, l, 5)
    host.exit("Error: no response from BMC\n")
    assert_true(run(lost, l))
    _expect_close(l.client, 4001, "device_unreachable")
    assert_true(_contains(_asked(lost), String(SOL_DEACTIVATE)))

    var refused = Fixture("stream-fail-mac-refused")
    refused.console.dial.expect_failure(True)
    var r = attach(refused, "alice", String(MAC))
    assert_true(run(refused, r))
    _expect_close(r.client, 4011, "mac_screen_sharing_off")
    var silent = Fixture("stream-fail-mac-timeout")
    silent.console.dial.expect_failure(False)
    var s = attach(silent, "alice", String(MAC))
    assert_true(run(silent, s))
    _expect_close(s.client, 4012, "mac_unreachable_or_asleep")
    assert_true("cause=mac_unreachable_or_asleep;" in _last_line(silent))


# Proves: an operator's close ends a live stream with 4007 `closed_by_operator`, the payload is deactivated, the line is the
# closer's, and the host is free for the next open (its id is the next drawn).
# Catches: a close that waits for the client, and one written under the opener's name.
def test_an_operators_close_ends_the_stream_with_its_code() raises:
    var f = Fixture("stream-close")
    var host = _serial(f)
    var a = attach(f, "alice", String(NODE))
    _ = run(f, a, 5)
    _ = console_close(f.console, f.rig.c, caller("bob"), CloseConsoleRequest(String(NODE)))
    assert_true(run(f, a))
    _expect_close(a.client, 4007, "closed_by_operator")
    assert_true(_contains(_asked(f), String(SOL_DEACTIVATE)))
    assert_true(_last_line(f).startswith("bob | console_close"))
    assert_true("cause=closed_by_operator;" in _last_line(f))
    _ = host^


# Proves: a client that pings is answered with a pong of the same payload, one that sends a compressed frame is closed 1002
# `protocol_error`, one that vanishes is `client_left` and deactivated, and one whose message is over the cap is closed 1009
# `message_too_big` with nothing of it sent to the device.
# Catches: a ping that is taken for data, a frame the decoder refuses that is carried, and a message of any size buffered.
def test_a_client_that_breaks_the_protocol_is_closed_with_its_code() raises:
    var f = Fixture("stream-protocol")
    _ = _serial(f)
    var a = attach(f, "alice", String(NODE))
    a.client.send(masked(9, bytes_of("alive")))
    _ = run(f, a, 20)
    var frames = a.client.frames()
    assert_equal(len(frames), 1)
    assert_equal(Int(frames[0].opcode), 10)
    assert_equal(String(unsafe_from_utf8=Span(frames[0].payload)), "alive")
    var compressed = masked(2, bytes_of("compressed"))
    compressed[0] = 0xC2
    a.client.send(compressed)
    assert_true(run(f, a))
    _expect_close(a.client, 1002, "protocol_error")
    assert_true(_contains(_asked(f), String(SOL_DEACTIVATE)))

    var g = Fixture("stream-dropped")
    _ = _serial(g)
    var b = attach(g, "alice", String(NODE))
    _ = run(g, b, 5)
    b.client.conn.close()
    assert_true(run(g, b))
    assert_true("cause=client_left;" in _last_line(g))
    assert_true(_contains(_asked(g), String(SOL_DEACTIVATE)))

    var h = Fixture("stream-too-big")
    var mac = h.console.dial.expect_connection()
    var c = attach(h, "alice", String(MAC))
    var head = List[UInt8]()
    head.append(0x82)
    head.append(0x80 | 127)
    var size = 64 * 1024 + 1
    for i in range(8):
        head.append(UInt8((size >> (8 * (7 - i))) & 0xFF))
    c.client.send(head)
    assert_true(run(h, c))
    _expect_close(c.client, 1009, "message_too_big")
    var rest = List[UInt8]()
    assert_equal(mac.try_read(rest, 16), 0)
    assert_equal(len(rest), 0)


# Proves: the bytes the listener read past the upgrade request are the client's first frames and reach the device (a difference
# of the Mojo: the listener hands them over with the connection).
# Catches: the first message of a client that sends at once being lost.
def test_the_clients_first_frames_read_with_the_upgrade_reach_the_device() raises:
    var f = Fixture("stream-first-bytes")
    var mac = f.console.dial.expect_connection()
    var a = attach(f, "alice", String(MAC), first=masked(2, bytes_of("first")))
    _ = run(f, a, 20)
    var got = List[UInt8]()
    _ = mac.try_read(got, 16)
    assert_equal(String(unsafe_from_utf8=Span(got)), "first")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
