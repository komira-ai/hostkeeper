# =============================================================================
# test_ssh_terminal_life.mojo -- the terminal's life after the shell is open: the browser leaving, the poll, the session, bad input, sizes
# and a host that reads no input (ssh_terminal.mojo).
# =============================================================================
#
# Proves that the terminal keeps what the rest of crates/hostkeeper-coordinator/src/ssh_terminal_tests.rs pins (the first half is
# test_ssh_terminal.mojo's), driven step by step over an in-memory browser and the scripted sshd of ssh_testing_sshd.mojo.
#
# Ports, under their Rust names: `a_browser_that_leaves_while_the_host_is_silent_ends_the_tunnel`,
# `a_second_terminal_to_the_same_host_is_refused_by_the_tunnels_rules`, `the_browser_closing_the_socket_ends_the_tunnel`,
# `a_revoked_certificate_and_a_removed_operator_close_the_terminal`,
# `a_terminal_lives_as_long_as_its_session_and_needs_no_token`, `typing_in_a_terminal_keeps_its_session_from_idling_out`,
# `a_message_the_terminal_does_not_take_ends_it_bad_request`, `output_that_cannot_be_sent_ends_the_terminal`,
# `a_refusal_is_told_by_its_lower_case_name`, `the_smallest_and_the_largest_size_are_taken_first_and_as_a_resize`,
# `a_host_that_floods_output_before_it_answers_ends_the_terminal`,
# `a_browser_that_leaves_while_the_host_reads_no_input_ends_the_terminal` and
# `what_is_typed_while_the_host_reads_no_input_arrives_in_order_once_it_does`.
# Not here: `an_upgrade_that_is_not_handed_over_ends_the_task` (there is no upgrade future: the terminal is given a connection that
# speaks WebSocket; the route's hand-over is the api step's).
# Differences: "the host reads no input" is the `deaf` flag of the scripted sshd (a host window of 4 KiB that is not opened until the
# test clears the flag); the operators file is rewritten with `write_file`; the session clock is the table's own (`FakeSessions.advance`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_ssh.ssh_ledger import Revocation
from hostkeeper_proto.ssh import SshRefusal

from hostkeeper_coordinator_ssh.ssh_sign import refusal_token
from hostkeeper_coordinator_ssh.ssh_terminal import REASON
from hostkeeper_coordinator_ssh.ssh_terminal_rig import (
    BrokenLive,
    Live,
    Sent,
    Site,
    KIND_SSH,
    KIND_STALL,
    binary_frame,
    client_frame,
    close_frame,
    steps,
    text_frame,
)
from hostkeeper_coordinator_ssh.ssh_testing import write_file
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW
from hostkeeper_coordinator_ssh.ssh_testing_sshd import Behavior, host_fingerprint
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST


def pin() -> Optional[List[String]]:
    var keys = List[String]()
    keys.append(host_fingerprint())
    return Optional[List[String]](keys^)


def good_site(name: String) raises -> Site:
    return Site(name, Behavior(), KIND_SSH, pin())


def opened(mut site: Site, host: String = String(HOST)) raises -> Live:
    """A browser that has sent its first message and been told the terminal is open."""
    var live = site.connect(host)
    live.browser.text(site.hello(80, 24))
    _ = site.status(live, "signing")
    _ = site.status(live, "connecting")
    _ = site.status(live, "opened")
    return live^


def _unmasked() -> List[UInt8]:
    var frame = List[UInt8]()
    frame.append(0x81)
    frame.append(0x01)
    frame.append(UInt8(ord("x")))
    return frame^


def _left(mut site: Site, mut live: Live) raises:
    """The terminal ended with nothing told: a close frame and the end of the pipe."""
    site.left(live)


def test_a_browser_that_leaves_while_the_host_is_silent_ends_the_tunnel() raises:
    """Proves: a browser that closes the socket (or types, or breaks the protocol) while the host has not answered ends the terminal
    at once: what it typed is dropped, a close frame ends it with nothing told, a protocol error is told `bad_request`; either way the
    tunnel ends and the book holds its close (cause `eof`).

    Catches: a terminal and a tunnel that stay up for a host that never answers after the person has gone, until the idle timeout.
    """
    var site = Site("term-stalled", Behavior(), KIND_STALL, pin())
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    _ = site.status(live, "signing")
    _ = site.status(live, "connecting")
    live.browser.binary(String("typed too early").as_bytes())
    live.browser.text("so was this")
    live.browser.raw(close_frame())
    _left(site, live)
    site.assert_closed(live, "eof")

    var second = site.connect()
    second.browser.text(site.hello(80, 24))
    _ = site.status(second, "signing")
    _ = site.status(second, "connecting")
    second.browser.raw(_unmasked())
    _ = site.closed(second, "bad_request")
    site.assert_closed(second, "eof")


def test_a_second_terminal_to_the_same_host_is_refused_by_the_tunnels_rules() raises:
    """Proves: a second terminal for a host the operator already holds a tunnel to is refused with the tunnel's own refusal
    (`too_many_tunnels`) after its certificate was signed and `connecting` told; the first terminal runs on.

    Catches: the UI's terminals going round the limit of one tunnel per operator per host.
    """
    var site = good_site("term-second")
    var first = opened(site)
    var second = site.connect()
    second.browser.text(site.hello(80, 24))
    var before = List[Sent]()
    for _ in range(4000):
        if second.term.is_done():
            break
        site.pump(second)
        _ = first.term.step(site.rig.world.ssh, site.rig.tunnels, site.rig.world.hosts, site.sessions, NOW)
    var told = List[String]()
    while True:
        var frame = second.browser.next()
        if not frame or frame.value().kind == Sent.END:
            break
        if frame.value().kind == Sent.TEXT:
            told.append(frame.value().text.copy())
    assert_equal(len(told), 3)
    assert_equal(told[0], '{"type":"status","step":"signing"}')
    assert_equal(told[1], '{"type":"status","step":"connecting"}')
    assert_equal(told[2], '{"type":"closed","cause":"too_many_tunnels"}')
    assert_equal(site.certs(), 2)
    first.browser.binary(String("still here\r").as_bytes())
    _ = site.output_until(first, "still here\r")


def test_the_browser_closing_the_socket_ends_the_tunnel() raises:
    """Proves: the browser closing the socket after the shell is open ends the SSH session and the tunnel: the book holds the close,
    with a cause of the client's end going away (`eof`, or `host_closed` when the host answered first), and the browser is told
    nothing more.

    Catches: a tunnel left open to a host after the person closed the page.
    """
    var site = good_site("term-browser-closes")
    var live = opened(site)
    _ = site.output_until(live, "welcome\r\n")
    live.browser.raw(close_frame())
    _left(site, live)
    site.settle(live)
    assert_equal(site.rig.tunnels.value().count(), 0)
    assert_true(site.closed_with("eof") or site.closed_with("host_closed"))


def test_a_revoked_certificate_and_a_removed_operator_close_the_terminal() raises:
    """Proves: a revoked certificate and an operator taken out of the operators file each close the terminal at the next poll with
    the tunnel's cause (`revoked`, `not_permitted`), told as the last message, and the book holds the tunnel's close in both cases.

    Catches: a terminal that outlives the certificate or the permission it was made under.
    """
    var site = good_site("term-poll-ends")
    var live = opened(site)
    var serial = site.rig.world.ledger.certs()[0].serial
    _ = site.rig.world.ledger.revoke("operator", Revocation.of_serial(serial))
    site.poll()
    _ = site.closed(live, "revoked")
    site.assert_closed(live, "revoked")

    var again = opened(site)
    write_file(site.rig.world.operators, '[[operator]]\nname = "bob"\nhosts = ["node-08"]\n', 0o644)
    site.poll()
    _ = site.closed(again, "not_permitted")
    site.assert_closed(again, "not_permitted")


def test_a_terminal_lives_as_long_as_its_session_and_needs_no_token() raises:
    """Proves: a terminal's credential is its login session and not a token: the operator of a session who holds no token at all
    keeps their terminal through a poll; the poll closes it `token_revoked` when the session is signed out, and when the session is
    past its idle deadline (the poll asks without using the session, so it does not keep it alive).

    Catches: a poll that kills every terminal of a user without a token, and a session that a poll keeps alive for ever.
    """
    var site = Site("term-session-credential", Behavior(), KIND_SSH, pin(), String("node-08"), "bob")
    var live = opened(site, "node-08")
    site.poll()
    live.browser.binary(String("alive\r").as_bytes())
    _ = site.output_until(live, "alive\r")
    site.sessions.end(site.session)
    site.poll()
    _ = site.closed(live, "token_revoked")
    site.assert_closed(live, "token_revoked")

    var idle = Site("term-session-idle", Behavior(), KIND_SSH, pin(), String("node-08"), "bob")
    var browser = opened(idle, "node-08")
    idle.sessions.advance(1800)
    idle.poll()
    _ = idle.closed(browser, "token_revoked")
    idle.assert_closed(browser, "token_revoked")


def test_typing_in_a_terminal_keeps_its_session_from_idling_out() raises:
    """Proves: what is typed in a terminal is a use of its session: a session that would have idled out is still live at the poll
    after typing, and goes at its idle deadline from the last typing.

    Catches: a terminal that is cut at the session's idle deadline while the person is typing in it.
    """
    var site = good_site("term-typing")
    var live = opened(site)
    site.sessions.advance(1700)
    live.browser.binary(String("a\r").as_bytes())
    _ = site.output_until(live, "a\r")
    site.sessions.advance(1700)
    assert_true(site.sessions.is_live(site.session))
    site.poll()
    live.browser.binary(String("b\r").as_bytes())
    _ = site.output_until(live, "b\r")
    site.sessions.advance(1800)
    assert_false(site.sessions.is_live(site.session))


def _bad_input(mut site: Site, frame: List[UInt8]) raises:
    var live = opened(site, String(HOST))
    live.browser.raw(frame)
    _ = site.closed(live, "bad_request")
    site.assert_closed(live, "eof")


def test_a_message_the_terminal_does_not_take_ends_it_bad_request() raises:
    """Proves: after the shell is open, a resize outside 1..=500 by 1..=200 (0 or 501 columns, 0 or 201 rows), a text message that is
    not a resize, a resize that holds a field twice, a type that is not `resize` and a binary message of more than 16 KiB each end the terminal `bad_request`.

    Catches: a window size taken from a page without a range, and a message of any size reaching the shell.
    """
    var site = good_site("term-bad-input")
    _bad_input(site, text_frame('{"type":"resize","cols":0,"rows":24}'))
    _bad_input(site, text_frame('{"type":"resize","cols":80,"rows":201}'))
    _bad_input(site, text_frame('{"type":"resize","cols":501,"rows":24}'))
    _bad_input(site, text_frame('{"type":"resize","cols":80,"rows":0}'))
    _bad_input(site, text_frame('{"type":"scroll","cols":80,"rows":24}'))
    _bad_input(site, text_frame('{"type":"resize","type":"resize","cols":80,"rows":24}'))
    _bad_input(site, text_frame("typed as text"))
    var too_big = List[UInt8](length=16 * 1024 + 1, fill=0)
    _bad_input(site, binary_frame(Span(too_big)))


def _broken(name: String, var behavior: Behavior) raises:
    var site = Site(name, behavior^, KIND_SSH, pin())
    var live = site.connect_broken(site.start(String(HOST)))
    live.browser.text(site.hello(80, 24))
    for _ in range(4000):
        if live.term.is_done():
            break
        site.pump_broken(live)
    assert_true(live.term.is_done(), "the terminal did not end")
    for _ in range(200):
        site.step_world()
    assert_equal(site.rig.tunnels.value().count(), 0)
    assert_true(site.closed_with("eof") or site.closed_with("host_closed"))


def test_output_that_cannot_be_sent_ends_the_terminal() raises:
    """Proves: a browser whose connection takes no write (it is gone) ends the terminal when the first output cannot be sent,
    whether the output is the greeting the shell sent before its reply or what the shell says after it; the tunnel ends.

    Catches: a terminal that goes on carrying output to a browser it cannot reach.
    """
    _broken("term-broken-early", Behavior())
    var late = Behavior()
    late.greets = False
    late.speaks_after = True
    _broken("term-broken-late", late^)


def test_a_refusal_is_told_by_its_lower_case_name() raises:
    """Proves: the token a refusal is told by is its name in lower case (`not_permitted`), as the audit writes it, and the reason of
    the terminal's certificate is the words the design names.

    Catches: a page that switches on a token the coordinator does not send.
    """
    assert_equal(refusal_token(SshRefusal.SSH_REFUSAL_NOT_PERMITTED), "not_permitted")
    assert_equal(refusal_token(SshRefusal.SSH_REFUSAL_TOO_MANY_TUNNELS), "too_many_tunnels")
    assert_equal(String(REASON), "coordinator UI terminal")


def _size(name: String, columns: Int, rows: Int) raises:
    var site = good_site(name)
    var live = site.connect()
    live.browser.text(site.hello(columns, rows))
    _ = site.status(live, "signing")
    _ = site.status(live, "connecting")
    _ = site.status(live, "opened")
    _ = site.output_until(live, "welcome\r\n")
    var seen = site.hosts[0].sshd.value().seen.copy()
    assert_true(seen[0].is_login)
    assert_equal(seen[1].term, "xterm-256color")
    assert_equal(Int(seen[1].columns), columns)
    assert_equal(Int(seen[1].rows), rows)
    var resizes = List[Int]()
    resizes.append(500)
    resizes.append(200)
    resizes.append(1)
    resizes.append(1)
    for i in range(0, 4, 2):
        live.browser.text(String('{"type":"resize","cols":', resizes[i], ',"rows":', resizes[i + 1], "}"))
        _ = site.output_until(live, String("winch ", resizes[i], "x", resizes[i + 1], "\r\n"))
    live.browser.binary(String("exit\r").as_bytes())
    _ = site.closed(live, "exit")


def test_the_smallest_and_the_largest_size_are_taken_first_and_as_a_resize() raises:
    """Proves: the smallest and the largest size are taken: a first message of 1x1 and one of 500x200 each reach the host as the
    pty's size, and a resize to 500x200 and to 1x1 each reach it as a window change; none ends the terminal.

    Catches: a range that is off by one at either end, which would end a working terminal at the biggest window (or refuse the
    smallest).
    """
    _size("term-size-min", 1, 1)
    _size("term-size-max", 500, 200)


def test_a_host_that_floods_output_before_it_answers_ends_the_terminal() raises:
    """Proves: a host that sends more than 64 KiB of output before it answers the shell request and never answers is dropped: the
    terminal ends before the shell is open (no `opened`), and the tunnel is closed.

    Catches: output of a host that stays unanswered held in the coordinator's memory without bound.
    """
    var flood = Behavior()
    flood.floods = True
    var site = Site("term-flood", flood^, KIND_SSH, pin())
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    var before = site.closed(live, "error")
    var told = steps(before)
    assert_equal(len(told), 2)
    assert_equal(told[1], "connecting")
    site.settle(live)
    assert_equal(site.rig.tunnels.value().count(), 0)


def _deaf_site(name: String) raises -> Site:
    var deaf = Behavior()
    deaf.holds_input = True
    return Site(name, deaf^, KIND_SSH, pin())


def test_a_browser_that_leaves_while_the_host_reads_no_input_ends_the_terminal() raises:
    """Proves: a browser that closes the socket, or breaks the protocol, while the host is not reading what was typed (its window is
    full) ends the terminal and the tunnel at once, the first with nothing told and the second `bad_request`.

    Catches: a relay stuck in a keystroke's write that never sees the browser leave, and holds the terminal, the SSH session and the
    tunnel's slot until the tunnel's own limits.
    """
    var site = _deaf_site("term-deaf-leaves")
    var live = opened(site)
    _ = site.output_until(live, "welcome\r\n")
    var big = List[UInt8](length=16 * 1024, fill=UInt8(ord("a")))
    live.browser.binary(Span(big))
    live.browser.binary(String("waiting").as_bytes())
    live.browser.text('{"type":"resize","cols":90,"rows":30}')
    live.browser.raw(close_frame())
    _left(site, live)
    site.assert_closed(live, "eof")

    var second = opened(site)
    _ = site.output_until(second, "welcome\r\n")
    second.browser.binary(Span(big))
    second.browser.raw(_unmasked())
    _ = site.closed(second, "bad_request")
    site.assert_closed(second, "eof")


def test_what_is_typed_while_the_host_reads_no_input_arrives_in_order_once_it_does() raises:
    """Proves: what the browser sends while a keystroke waits for the host's window is not lost or reordered, nor is it all read at
    once: a large keystroke message and, behind it, a resize and more messages than the relay keeps waiting (64) all reach the host in
    order once it reads: the host echoes the large message's bytes, then the small ones, and the resize is a window change between
    them.

    Catches: a relay that drops or reorders what is typed while a write waits, and one that lets the browser queue messages without a
    bound.
    """
    var site = _deaf_site("term-deaf-order")
    var live = opened(site)
    var big = List[UInt8](length=16 * 1024, fill=UInt8(ord("a")))
    live.browser.binary(Span(big))
    live.browser.text('{"type":"resize","cols":90,"rows":30}')
    for _ in range(80):
        live.browser.binary(String("k").as_bytes())
    site.quiet(live, 200)
    site.hosts[0].sshd.value().deaf = False
    live.browser.binary(String("exit\r").as_bytes())
    var before = site.closed(live, "exit")
    var output = List[UInt8]()
    for i in range(len(before)):
        if before[i].kind == Sent.BINARY:
            output.extend(before[i].bytes.copy())
    var expected = List[UInt8](String("welcome\r\n").as_bytes())
    expected.extend(big.copy())
    expected.extend(String("winch 90x30\r\n").as_bytes())
    for _ in range(80):
        expected.append(UInt8(ord("k")))
    assert_equal(len(output), len(expected))
    for i in range(len(expected)):
        assert_equal(output[i], expected[i])
    site.assert_closed(live, "eof")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
