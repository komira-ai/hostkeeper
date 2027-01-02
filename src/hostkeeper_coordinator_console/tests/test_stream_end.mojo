# =============================================================================
# test_stream_end.mojo -- the ends of a stream that test_stream.mojo does not reach: a device or an operator gone by the attach, a
# deactivation that cannot be made, a client that reads nothing, a device that spoke before the attach; the first stop of a session
# (console.mojo), and a console with no operators file.
# =============================================================================
#
# Ports (crates/hostkeeper-coordinator/src/console/stream_tests.rs): a_device_or_operator_gone_by_the_attach_closes_the_stream,
# a_deactivation_that_cannot_be_made_still_ends_the_session, a_client_that_reads_nothing_is_cut_at_the_grace,
# the_stream_is_bridged_from_the_first_byte_unread. (crates/hostkeeper-coordinator/src/console/stop_tests.rs):
# the_first_stop_is_kept_and_a_later_one_is_ignored. (crates/hostkeeper-coordinator/src/console/tests.rs):
# every_console_call_refuses_while_no_operators_file_names_anyone.
#
# Not ported: an_upgraded_connection_leaves_the_patience_timer_and_counts_against_the_session_cap (the listener's patience and TLS
# are the lane's, step H14; the count against the cap is in test_sessions.mojo). The three owner tests of the API token
# (crates/hostkeeper-coordinator/src/console/owner_tests.rs) are ported in test_owner.mojo.
#
# Differences from the Rust: a client that reads nothing is cut by the coordinator's clock (seconds): the test moves it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bmc import MAC_READ
from hostkeeper_console.scripted import Seen, SolHost, one, three, two
from hostkeeper_console.bridge import Moved
from hostkeeper_console.close import Close
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_console.session import SESSION_ID_BYTES, SessionId
from hostkeeper_proto.console import (
    BootDevice,
    CloseConsoleRequest,
    ConsolePowerRequest,
    ConsoleRefusal,
    ListConsoleSessionsRequest,
    OpenConsoleRequest,
    PowerAction,
    SetBootDeviceRequest,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_console.console import By, Live, Stop
from hostkeeper_coordinator_console.power import console_power, console_set_boot_device
from hostkeeper_coordinator_console.sessions import console_close, console_list, console_open
from hostkeeper_coordinator_console.testing import Fixture, MAC, MAC_ADDRESS, NODE, NODE_BMC_ANSWER, caller
from hostkeeper_coordinator_console.testing_stream import Attachment, Client, attach, attach_id, bytes_of, masked, open_id, run

comptime INFO = "Volatile Bit Rate (kbps)        : 115.2\nNon-Volatile Bit Rate (kbps)    : 115.2\n"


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


def _last(f: Fixture) raises -> String:
    var lines = f.lines()
    return lines[len(lines) - 1]


def _close_frame() -> List[UInt8]:
    var payload = List[UInt8]()
    payload.append(3)
    payload.append(0xE8)
    return masked(8, Span(payload))


def _code_of(mut f: Fixture, mut a: Attachment) raises -> Int:
    var frames = a.client.frames()
    var close = frames[len(frames) - 1].copy()
    assert_equal(Int(close.opcode), 8)
    return close.close_code()


# Proves: a Mac whose target the targets file no longer holds when the stream is attached is closed 4001 `device_unreachable` with
# no dial; a stream of an operator the operators file no longer names is closed 4008 `token_revoked`, with no dial and no peer in
# its line when none was given.
# Catches: a device looked for in the files as they were at the open, and a stream of a removed operator that is carried.
def test_a_device_or_operator_gone_by_the_attach_closes_the_stream() raises:
    var f = Fixture("stream-no-target")
    var id = open_id(f, "alice", String(MAC))
    _ = f.dir.put_text("console-targets.toml", "", 0o644)
    f.console.files.reload()
    var a = attach_id(f, id, "alice")
    assert_true(run(f, a))
    assert_equal(_code_of(f, a), 4001)
    assert_equal(len(f.console.dial.dialled()), 0)
    assert_equal(len(f.console.table.live), 0)

    var g = Fixture("stream-no-entry")
    var other = open_id(g, "alice", String(MAC))
    var b = attach_id(g, other, "alice")
    _ = g.dir.put_text("console-operators.toml", '[[operator]]\nname = "bob"\n', 0o644)
    g.console.files.reload()
    assert_true(run(g, b))
    assert_equal(_code_of(g, b), 4008)
    assert_equal(len(g.console.dial.dialled()), 0)
    assert_true("cause=token_revoked;" in _last(g))


# Proves: a deactivation that the BMC refuses (another MAC answers) or that has no target any more still ends the session: the
# line is written with the cause `client_left`, and the tool was opened and closed once more.
# Catches: a session left in the table by a deactivation that failed.
def test_a_deactivation_that_cannot_be_made_still_ends_the_session() raises:
    var f = Fixture("stream-deactivate-mismatch")
    var host = f.tool.sol_session(three(String(NODE_BMC_ANSWER), " 01 00 00\n", INFO))
    f.tool.session(one(" 11 0c c4 7a 00 00 09\n"))
    var a = attach(f, "alice", String(NODE))
    _ = run(f, a, 5)
    a.client.send(_close_frame())
    assert_true(run(f, a))
    assert_equal(_code_of(f, a), 1000)
    var commands = _asked(f)
    assert_equal(len(commands), 11 - 1)
    assert_equal(commands[len(commands) - 3], "open escape=none")
    assert_equal(commands[len(commands) - 2], String(MAC_READ))
    assert_equal(commands[len(commands) - 1], "closed")
    assert_true("cause=client_left;" in _last(f))
    _ = host^

    var g = Fixture("stream-deactivate-no-target")
    var gone = g.tool.sol_session(three(String(NODE_BMC_ANSWER), " 01 00 00\n", INFO))
    var b = attach(g, "alice", String(NODE))
    _ = run(g, b, 5)
    _ = g.dir.put_text("console-targets.toml", "", 0o644)
    g.console.files.reload()
    b.client.send(_close_frame())
    assert_true(run(g, b))
    assert_equal(_code_of(g, b), 1000)
    var asked = _asked(g)
    assert_equal(asked[len(asked) - 1], "closed")
    var opens = 0
    for i in range(len(asked)):
        if asked[i].startswith("open"):
            opens += 1
    assert_equal(opens, 2)
    _ = gone^


# Proves: a client that reads nothing while the Mac floods it is cut: an operator's close gives it five seconds for the end of its
# output, and five more for the close frame; then the connection is closed, the line is the closer's and the session is gone.
# Catches: a stream held open for ever by a client that does not read.
def test_a_client_that_reads_nothing_is_cut_at_the_grace() raises:
    var f = Fixture("stream-grace")
    var mac = f.console.dial.expect_connection()
    var id = open_id(f, "alice", String(MAC))
    var a = attach_id(f, id, "alice", capacity=1024)
    var flood = List[UInt8](length=4096, fill=UInt8(7))
    for _ in range(40):
        _ = mac.try_write(Span(flood))
        _ = run(f, a, 2)
    _ = console_close(f.console, f.rig.c, caller("bob"), CloseConsoleRequest(String(MAC)))
    assert_false(run(f, a, 20))
    f.rig.at(2004)
    assert_false(run(f, a, 20))
    f.rig.at(2005)
    assert_false(run(f, a, 20))
    f.rig.at(2009)
    assert_false(run(f, a, 20))
    f.rig.at(2010)
    assert_true(run(f, a, 20))
    assert_true("cause=closed_by_operator;" in _last(f))
    assert_true(_last(f).startswith("bob | console_close"))
    assert_equal(len(f.console.table.live), 0)
    var refused = False
    try:
        _ = a.client.conn.try_write(Span(bytes_of("still there?")))
    except:
        refused = True
    assert_true(refused)


# Proves: what the Mac said before the attach is carried to the client, and what the client sends reaches the Mac.
# Catches: a stream that starts reading only after its attach and drops what came before.
def test_the_stream_is_bridged_from_the_first_byte_unread() raises:
    var f = Fixture("stream-first-byte")
    var mac = f.console.dial.expect_connection()
    var id = open_id(f, "alice", String(MAC))
    _ = mac.try_write(Span(bytes_of("RFB 003.008\n")))
    var a = attach_id(f, id, "alice")
    a.client.binary(bytes_of("RFB 003.008\n"))
    _ = run(f, a, 20)
    var frames = a.client.frames()
    var shown = List[UInt8]()
    for i in range(len(frames)):
        for j in range(len(frames[i].payload)):
            shown.append(frames[i].payload[j])
    assert_equal(String(unsafe_from_utf8=Span(shown)), "RFB 003.008\n")
    var got = List[UInt8]()
    _ = mac.try_read(got, 64)
    assert_equal(String(unsafe_from_utf8=Span(got)), "RFB 003.008\n")


# Proves: the first stop sent to a session is the one it keeps, with its close and by, and a later stop replaces nothing.
# Catches: a stream told to end for one cause and closed with another's.
def test_the_first_stop_is_kept_and_a_later_one_is_ignored() raises:
    var f = Fixture("stop-first")
    var id = open_id(f, "alice", String(MAC))
    var live = Live(id, Moved(), Credential.token())
    assert_false(Bool(live.stopped()))
    live.request_stop(Close.CLOSED_BY_OPERATOR, By("alice", Optional[String]()))
    live.request_stop(Close.COORDINATOR_STOPPING, By("coordinator", Optional[String]()))
    var stop = live.stopped()
    assert_true(Bool(stop))
    assert_equal(stop.value().close.index, Close.CLOSED_BY_OPERATOR.index)
    assert_equal(stop.value().by.name, "alice")


def _answer(mut f: Fixture, who: Caller) -> List[Int]:
    """What each of the five calls answers `who`, as the refusal (or -1): open, power, set boot device, list, close."""
    var out = List[Int]()
    try:
        _ = console_open(f.console, f.rig.c, f.enrolled, f.random, who, OpenConsoleRequest(String(NODE), "boot order"))
        out.append(-1)
    except why:
        out.append(why.number)
    try:
        _ = console_power(
            f.console, f.rig.c, f.enrolled, who, ConsolePowerRequest(String(NODE), PowerAction(PowerAction.POWER_ACTION_STATUS), "boot order")
        )
        out.append(-1)
    except why:
        out.append(why.number)
    try:
        _ = console_set_boot_device(
            f.console, f.rig.c, f.enrolled, who, SetBootDeviceRequest(String(NODE), BootDevice(BootDevice.BOOT_DEVICE_DISK), True, True, "boot order")
        )
        out.append(-1)
    except why:
        out.append(why.number)
    try:
        _ = console_list(f.console, f.rig.c, who, ListConsoleSessionsRequest())
        out.append(-1)
    except why:
        out.append(why.number)
    try:
        _ = console_close(f.console, f.rig.c, who, CloseConsoleRequest(String(NODE)))
        out.append(-1)
    except why:
        out.append(why.number)
    return out^


# Proves: with no operator named in the console operators file, every call refuses an operator `no_console_access` (a CI token
# `forbidden`, none `unauthorized`), five times each, and writes no line.
# Catches: a console call that works with an empty file, one that lets a CI token through, and a refusal of someone not in the file
# that is audited.
def test_every_console_call_refuses_while_no_operators_file_names_anyone() raises:
    var f = Fixture("console-nobody")
    _ = f.dir.put_text("console-operators.toml", "", 0o644)
    f.console.files.reload()
    var before = len(f.lines())
    var cases = List[Tuple[Caller, Int]]()
    cases.append((caller("alice"), ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS))
    cases.append((Caller.ci(), ConsoleRefusal.CONSOLE_REFUSAL_FORBIDDEN))
    cases.append((Caller.anonymous(), ConsoleRefusal.CONSOLE_REFUSAL_UNAUTHORIZED))
    for i in range(len(cases)):
        var answers = _answer(f, cases[i][0])
        assert_equal(len(answers), 5)
        for j in range(5):
            assert_equal(answers[j], cases[i][1])
    assert_equal(len(f.lines()), before)


def _put(mut server: DuplexConn, bytes: List[UInt8]) raises:
    assert_equal(server.try_write(Span(bytes)), len(bytes))


# Proves: the test client reads a server frame that arrives cut in its extended length, cut in its payload, or together with
# another, and sends a frame larger than its connection takes over the tries it needs, leaving the rest unsent when none is taken.
# Catches: a test client that takes half a frame for a whole one or loses the frame after the first of a read, which would make a
# stream's close look missing or doubled.
def test_the_test_client_reads_frames_cut_anywhere_and_sends_what_the_connection_takes() raises:
    var server = DuplexConn(1024)
    var client = Client(server.peer())
    var head = List[UInt8]()
    head.append(0x82)
    head.append(126)
    head.append(0)
    _put(server, head)
    assert_equal(len(client.frames()), 0)
    var more = List[UInt8]()
    more.append(200)
    for _ in range(100):
        more.append(7)
    _put(server, more)
    assert_equal(len(client.frames()), 0)
    var rest = List[UInt8](length=100, fill=UInt8(8))
    _put(server, rest)
    var whole = client.frames()
    assert_equal(len(whole), 1)
    assert_equal(len(whole[0].payload), 200)
    var two = List[UInt8]()
    two.append(0x82)
    two.append(2)
    two.append(1)
    two.append(2)
    two.append(0x81)
    two.append(1)
    two.append(9)
    _put(server, two)
    var both = client.frames()
    assert_equal(len(both), 2)
    assert_equal(Int(both[0].opcode), 2)
    assert_equal(Int(both[1].opcode), 1)

    var small = DuplexConn(4)
    var sender = Client(small.peer())
    sender.send(masked(2, Span(bytes_of("0123456789"))))
    assert_equal(small.unread(), 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
