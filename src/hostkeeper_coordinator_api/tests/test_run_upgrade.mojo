# =============================================================================
# test_run_upgrade.mojo -- what runs on a connection after its `101` (run_upgrade.mojo): the console stream and the UI's terminal.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/console/route_tests.rs `a_connection_that_is_not_handed_over_ends_its_session`, and the connection half of
# ssh_terminal_route_tests.rs `a_good_request_is_upgraded_and_the_connection_then_carries_the_terminal` and `an_upgraded_connection_holds_its_slot_until_the_terminal_ends`
# (the connection of a test is the in-memory pair `DuplexConn`, as hostkeeper_coordinator_console and hostkeeper_coordinator_ssh run theirs; the listener's own
# hand-over, with the bytes it read past the request, is test_serve_http's). What the streams do with their bytes is tested where they are made
# (hostkeeper_coordinator_console test_stream, hostkeeper_coordinator_ssh test_ssh_terminal); this file tests what this package adds: the ticket's
# hand-over, the sweep of the console over the tokens and the sessions, and the end of an upgrade whose `101` could not be written.
#
# Not ported: a terminal that relays a shell (test_ssh_terminal's), and the holding of the listener's slot (the listener counts the connection open until
# `upgraded` returns: test_listen_loopback counts connections while a request is served).
#
# Differences from the Rust: no tasks; `run_upgrade` runs the stream to its end on the calling thread, and the tests pre-queue the client's frames, ending
# with a close, so the run ends by itself.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_console.testing import MAC, caller
from hostkeeper_coordinator_console.testing_stream import Client, masked
from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_proto.console import ListConsoleSessionsRequest, ListConsoleSessionsResponse

from hostkeeper_coordinator_api.login_testing import sign_in
from hostkeeper_coordinator_api.operator_console import console_call
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.run_upgrade import run_upgrade, start_console, start_terminal, sweep_console
from hostkeeper_coordinator_api.testing_attach import attach_ssh
from hostkeeper_coordinator_api.testing_upgrade import TOKEN, World, bearer_offer, csrf_offer, opening, stream_of, with_cookie
from hostkeeper_coordinator_api.tokens import OperatorTokens
from hostkeeper_coordinator_api.types import Upgrade
from hostkeeper_coordinator_api.websocket_routes import TERMINAL_PATH


def _close_frame() -> List[UInt8]:
    var code = List[UInt8]()
    code.append(0x03)
    code.append(0xE8)
    return masked(0x8, Span(code))


def _text(text: String) -> List[UInt8]:
    return masked(0x1, text.as_bytes())


def _listed(mut w: World) raises -> Int:
    var answer = console_call(w.rig.api, "List", caller("operator"), Span(encode_proto(ListConsoleSessionsRequest())))
    return len(decode_proto[ListConsoleSessionsResponse](answer.body.copy()).sessions)


def _lines(mut w: World, action: String) raises -> List[String]:
    """The reasons of the audit lines of `action`."""
    var out = List[String]()
    var all = w.rig.api.coordinator.core.ops.audit_after(0)
    for i in range(len(all)):
        if all[i].action == action:
            out.append(all[i].reason.value().copy() if all[i].reason else String())
    return out^


# Proves: the connection of a console stream after its `101` is run to its end: the bytes the listener read past the request reach the device, the client's close
# ends the stream, the session leaves the table and the close line is written, and the ticket is spent.
# Catches: a connection that is never run, a first frame lost between the request and the stream, and a session left listed when its stream ends.
def test_an_upgraded_console_stream_carries_the_first_frames_and_ends_with_the_client() raises:
    """Proves: the Mac got the text, no session is listed after, one `console_close` line, no upgrade waits."""
    var w = World("ru-console")
    var mac = w.rig.api.console.dial.expect_connection()
    var id = w.open("operator", String(MAC))
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    var server = DuplexConn(1 << 16)
    var client = Client(server.peer())
    var ahead = _text("RFB 003.008\n")
    ahead.extend(_close_frame())
    run_upgrade(w.rig.api, server^, answer.upgrade.value(), ahead^)
    var got = List[UInt8]()
    _ = mac.try_read(got, 4096)
    assert_equal(String(unsafe_from_utf8=Span(got)), "RFB 003.008\n")
    assert_equal(_listed(w), 0)
    assert_equal(len(_lines(w, "console_close")), 1)
    assert_equal(w.rig.api.upgrades.count(), 0)
    var frames = client.frames()
    assert_equal(Int(frames[len(frames) - 1].opcode), 8)


# Proves: an upgrade whose `101` could not be written ends what the route attached: the console session leaves the table with the close line `not_upgraded`, and
# the ticket is spent; a terminal that was made ready is dropped.
# Catches: a session left attached to a connection that never existed, which nobody could attach again.
def test_an_upgrade_that_was_not_written_ends_its_session() raises:
    """Proves: no session listed, the line names `not_upgraded`, and the terminal's start is gone."""
    var w = World("ru-not-written")
    var id = w.open("operator")
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(w.rig.api.upgrades.count(), 1)
    var server = DuplexConn(16)
    run_upgrade(w.rig.api, server^, answer.upgrade.value(), List[UInt8](), False)
    assert_equal(w.rig.api.upgrades.count(), 0)
    assert_equal(_listed(w), 0)
    var lines = _lines(w, "console_close")
    assert_equal(len(lines), 1)
    assert_true(lines[0].find("not_upgraded").__bool__(), lines[0])
    var world = attach_ssh(w.rig, "ru-not-written-ssh")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var terminal = route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob))
    assert_equal(terminal.status, 101)
    assert_equal(w.rig.api.upgrades.count(), 1)
    var second = DuplexConn(16)
    run_upgrade(w.rig.api, second^, terminal.upgrade.value(), List[UInt8](), False)
    assert_equal(w.rig.api.upgrades.count(), 0)
    _ = world^


# Proves: an upgrade whose ticket names nothing (spent, or never made) runs nothing and ends at once, for a console stream and for a terminal alike.
# Catches: a ticket taken twice, and a connection held open for an upgrade that is not there.
def test_a_ticket_that_names_nothing_runs_nothing() raises:
    """Proves: the starts are none and `run_upgrade` returns."""
    var w = World("ru-no-ticket")
    var first = DuplexConn(16)
    assert_false(Bool(start_console(w.rig.api, 99, first^, List[UInt8]())))
    var second = DuplexConn(16)
    assert_false(Bool(start_terminal(w.rig.api, 99, second^, List[UInt8]())))
    var third = DuplexConn(16)
    run_upgrade(w.rig.api, third^, Upgrade(Upgrade.CONSOLE, 99), List[UInt8]())
    var fourth = DuplexConn(16)
    run_upgrade(w.rig.api, fourth^, Upgrade(Upgrade.TERMINAL, 99), List[UInt8]())


# Proves: the terminal of an upgraded connection is run to its end: a client whose first message is a close frame is told `bad_request` and closed, and the
# tunnels hold nothing for it.
# Catches: a terminal that is never run on its connection, and one that waits for a first message for ever after the client left.
def test_an_upgraded_terminal_is_run_to_its_end() raises:
    """Proves: the client reads the `closed` text and a close frame."""
    var w = World("ru-terminal")
    var world = attach_ssh(w.rig, "ru-terminal-ssh")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var answer = route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob))
    assert_equal(answer.status, 101)
    var server = DuplexConn(1 << 16)
    var client = Client(server.peer())
    run_upgrade(w.rig.api, server^, answer.upgrade.value(), _close_frame())
    var frames = client.frames()
    assert_true(len(frames) >= 2)
    assert_equal(String(unsafe_from_utf8=Span(frames[0].payload)), '{"type":"closed","cause":"bad_request"}')
    assert_equal(Int(frames[len(frames) - 1].opcode), 8)
    assert_equal(w.rig.api.upgrades.count(), 0)
    _ = world^


# Proves: the sweep of the console asks the tokens of the `Api`: a stream attached under an operator's token ends when the token file no longer names the operator,
# told with a close frame, its session leaves the table and the close line says the credential went.
# Catches: a stream that outlives the revocation of the token it was opened with.
def test_the_sweep_ends_a_stream_whose_token_is_gone() raises:
    """Proves: the stream is over after the tokens are replaced and one sweep, and its client got a close frame."""
    var w = World("ru-sweep")
    var mac = w.rig.api.console.dial.expect_connection()
    var id = w.open("operator", String(MAC))
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    var server = DuplexConn(1 << 16)
    var client = Client(server.peer())
    var started = start_console(w.rig.api, answer.upgrade.value().ticket, server^, List[UInt8]())
    var run = started.take()
    for _ in range(5):
        assert_false(run.step(w.rig.api.console, w.rig.api.coordinator, w.rig.api.enrolled))
    w.rig.api.tokens = OperatorTokens()
    sweep_console(w.rig.api)
    var over = False
    for _ in range(200):
        if run.step(w.rig.api.console, w.rig.api.coordinator, w.rig.api.enrolled):
            over = True
            break
    assert_true(over)
    var frames = client.frames()
    assert_equal(Int(frames[len(frames) - 1].opcode), 8)
    assert_equal(_listed(w), 0)
    _ = mac^


# Proves: a console stream attached under a signed-in session outlives an idle limit while bytes cross it, because the sweep pushes the session's idle deadline
# out (`apply_touches`), and ends when the session is signed out.
# Catches: a browser stream that is cut at its session's idle limit while it is in use.
def test_a_browser_stream_keeps_its_session_and_ends_when_it_signs_out() raises:
    """Proves: the session lives through a sweep that sees traffic and is gone after it ends; the stream is over after the sign-out sweep."""
    var w = World("ru-session")
    var mac = w.rig.api.console.dial.expect_connection()
    var alice = sign_in(w.rig, "alice", "correct horse battery")
    var id = w.open("alice", String(MAC))
    var answer = route(w.rig.api, with_cookie(stream_of(id, csrf_offer(alice)), alice))
    assert_equal(answer.status, 101)
    var server = DuplexConn(1 << 16)
    var client = Client(server.peer())
    var started = start_console(w.rig.api, answer.upgrade.value().ticket, server^, List[UInt8]())
    var run = started.take()
    for _ in range(5):
        assert_false(run.step(w.rig.api.console, w.rig.api.coordinator, w.rig.api.enrolled))
    client.send(_text("x"))
    for _ in range(5):
        _ = run.step(w.rig.api.console, w.rig.api.coordinator, w.rig.api.enrolled)
    sweep_console(w.rig.api)
    assert_equal(len(w.rig.api.sessions.live_keys(w.rig.api.unix_now())), 1)
    var ended = w.rig.api.sessions.close_user("alice", Optional[String]())
    assert_true(ended >= 1)
    sweep_console(w.rig.api)
    var over = False
    for _ in range(200):
        if run.step(w.rig.api.console, w.rig.api.coordinator, w.rig.api.enrolled):
            over = True
            break
    assert_true(over)
    _ = mac^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
