# =============================================================================
# test_ssh_terminal.mojo -- the terminal of the UI (ssh_terminal.mojo): its first message, its refusals, and a host that refuses.
# =============================================================================
#
# Proves that the terminal keeps what crates/hostkeeper-coordinator/src/ssh_terminal_tests.rs pins, driven step by step over an
# in-memory browser and the scripted sshd of ssh_testing_sshd.mojo (no sockets, no clock: `now` is an argument of each step).
#
# Ports, under their Rust names, in this file: `a_terminal_carries_bytes_both_ways_resizes_and_ends_with_the_shell`,
# `a_first_message_that_is_not_the_sessions_is_refused_with_nothing_done`,
# `a_first_message_that_does_not_come_in_the_patience_ends_the_socket`,
# `a_session_that_ended_before_the_first_message_gets_no_terminal`, `a_ping_is_answered_with_a_pong`,
# `the_refusals_before_signing_end_the_socket_with_their_token`,
# `a_random_source_that_fails_ends_the_socket_before_anything_is_signed`,
# `a_host_key_outside_the_pin_ends_the_terminal_before_the_certificate_is_shown`,
# `a_changed_report_does_not_change_the_pin_the_terminal_trusts`,
# `a_host_that_refuses_the_login_the_pty_or_the_shell_is_told_as_such` and
# `a_host_that_hangs_up_ends_the_terminal_with_the_tunnels_cause`.
# The rest of the terminal's tests are test_ssh_terminal_life.mojo's.
# Not here: the `panic_host_keys` fault of `the_refusals_before_signing_end_the_socket_with_their_token` (a panic is no Mojo error) and its
# `host_keys` fault, which the memory book has no switch for: the same `store_failed` token is reached by the enrolled-hosts port failing
# (`fail` of `FakeHosts`), which is what the test drives instead.
# Differences: a resize is asserted through what the host printed for it; the browser's frames are built by `client_frame` of
# ssh_terminal_rig.mojo; "the patience has passed" is `now` reaching the start time plus the patience.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_ssh.ssh_client import key_from_seed
from hostkeeper_coordinator_ssh.ssh_book import TUNNEL_CLOSE, TUNNEL_OPEN
from hostkeeper_coordinator_ssh.ssh_terminal_rig import (
    Browser,
    Live,
    Sent,
    Site,
    KIND_HANG_UP,
    KIND_SSH,
    KIND_STALL,
    binary_frame,
    client_frame,
    close_frame,
    steps,
    text_frame,
)
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, Tune
from hostkeeper_coordinator_ssh.ssh_testing_sshd import Behavior, host_fingerprint
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST


def pin() -> Optional[List[String]]:
    """The host's key, pinned."""
    var keys = List[String]()
    keys.append(host_fingerprint())
    return Optional[List[String]](keys^)


def good_site(name: String) raises -> Site:
    """A site whose host behaves, with its key pinned."""
    return Site(name, Behavior(), KIND_SSH, pin())


def opened(mut site: Site) raises -> Live:
    """A browser that has sent its first message and been told the terminal is open."""
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    _ = site.status(live, "signing")
    _ = site.status(live, "connecting")
    _ = site.status(live, "opened")
    return live^


def test_a_terminal_carries_bytes_both_ways_resizes_and_ends_with_the_shell() raises:
    """Proves: a terminal opened with a good first message signs one certificate for the host as the session's operator (reason
    `coordinator UI terminal`), opens the tunnel and logs in over it as the login user with exactly that certificate (the host saw its
    serial, the key id `operator/<serial>` and the pty `xterm-256color` of the first message's size), tells `signing`, `connecting` and
    `opened` with the login user, then carries the host's greeting (sent before the shell's reply), what is typed (echoed back), standard
    error, a window change (the host saw the new size) and 40,000 bytes of output in messages of at most 16 KiB, and ends `exit` when the
    shell does; the book holds the tunnel's open and close under the operator.

    Catches: a terminal that is not the design's sequence, a greeting lost between the shell request and its reply, a resize that is not
    told to the host, an output message past 16 KiB, a last message that is not `exit`, and a tunnel with no close row.
    """
    var site = good_site("term-happy")
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    _ = site.status(live, "signing")
    _ = site.status(live, "connecting")
    assert_equal(site.status(live, "opened"), "root")
    _ = site.output_until(live, "welcome\r\n")
    live.browser.binary(String("ls\r").as_bytes())
    _ = site.output_until(live, "ls\r")
    live.browser.binary(String("err\r").as_bytes())
    _ = site.output_until(live, "stderr\r\n")
    live.browser.text('{"type":"resize","cols":100,"rows":30}')
    _ = site.output_until(live, "winch 100x30\r\n")
    live.browser.binary(String("big\r").as_bytes())
    assert_true(site.output_count(live, 40_000) >= 3)
    live.browser.binary(String("exit\r").as_bytes())
    _ = site.closed(live, "exit")
    site.settle(live)
    assert_equal(site.certs(), 1)
    var certs = site.rig.world.ledger.certs()
    var found = False
    for i in range(len(certs)):
        found = True
        assert_equal(certs[i].operator, "operator")
        assert_equal(certs[i].host_id, String(HOST))
        assert_equal(certs[i].reason, "coordinator UI terminal")
        assert_equal(certs[i].fingerprint, key_from_seed(Array[UInt8, 32](fill=UInt8(7))).fingerprint())
        var seen = site.hosts[0].sshd.value().seen.copy()
        assert_equal(len(seen), 2)
        assert_true(seen[0].is_login)
        assert_equal(seen[0].user, "root")
        assert_equal(seen[0].serial, certs[i].serial)
        assert_equal(seen[0].key_id, String("operator/", certs[i].serial))
        assert_true(seen[0].accepted)
        assert_equal(seen[1].term, "xterm-256color")
        assert_equal(seen[1].columns, 80)
        assert_equal(seen[1].rows, 24)
    assert_true(found)
    var lines = site.tunnel_lines()
    assert_equal(len(lines), 2)
    assert_true(lines[0].startswith(String("operator|", TUNNEL_OPEN)))
    assert_true(lines[1].startswith(String("operator|", TUNNEL_CLOSE)))


def _refused_first(mut site: Site, frame: List[UInt8]) raises:
    var live = site.connect()
    live.browser.raw(frame)
    var before = site.closed(live, "bad_request")
    assert_equal(len(before), 0)


def test_a_first_message_that_is_not_the_sessions_is_refused_with_nothing_done() raises:
    """Proves: a first message that is not `{csrf, cols, rows}` of the session's CSRF token and a size in range ends the socket
    `bad_request` with nothing else sent and nothing done (no certificate is signed): a wrong token, a missing one, text that is not
    JSON, a first message that holds a field twice (serde refuses it), a binary first message, 0 or 501 columns, 0 or 201 rows, a text message longer than a message may be, a close frame and a
    protocol error (an unmasked frame).

    Catches: a terminal that works for a page that does not hold the session's token, and one that does anything before the first
    message is right.
    """
    var site = good_site("term-hello")
    var good = site.hello(80, 24)
    var wrong = good.replace(site.csrf, "not-the-token")
    _refused_first(site, text_frame(wrong))
    _refused_first(site, text_frame('{"cols":80,"rows":24}'))
    _refused_first(site, text_frame(String('{"csrf":"', site.csrf, '","csrf":"', site.csrf, '","cols":80,"rows":24}')))
    _refused_first(site, text_frame(String('{"csrf":"', site.csrf, '","cols":80,"cols":80,"rows":24}')))
    _refused_first(site, text_frame("hello"))
    _refused_first(site, binary_frame(good.as_bytes()))
    _refused_first(site, text_frame(site.hello(0, 24)))
    _refused_first(site, text_frame(site.hello(501, 24)))
    _refused_first(site, text_frame(site.hello(80, 0)))
    _refused_first(site, text_frame(site.hello(80, 201)))
    _refused_first(site, text_frame(String("a") * 2000))
    _refused_first(site, close_frame())
    var unmasked = List[UInt8]()
    unmasked.append(0x81)
    unmasked.append(0x01)
    unmasked.append(UInt8(ord("x")))
    _refused_first(site, unmasked)
    assert_true(site.untouched())


def test_a_first_message_that_does_not_come_in_the_patience_ends_the_socket() raises:
    """Proves: a browser that sends no first message gets `bad_request` once the patience has passed (the `now` of the step reaching
    the start plus the patience) and not before, and the socket ends, with no certificate.

    Catches: a socket that waits for ever for a first message, which anyone who is signed in could hold open.
    """
    var site = good_site("term-patience")
    var live = site.connect()
    for _ in range(5):
        _ = site.step_terminal(live.term, NOW + 9)
    assert_false(live.term.is_done())
    assert_false(Bool(live.browser.next()))
    var before = List[Sent]()
    for _ in range(50):
        site.pump(live, NOW + 10)
    var frame = live.browser.next()
    assert_true(Bool(frame))
    assert_equal(frame.value().text, '{"type":"closed","cause":"bad_request"}')
    assert_equal(site.next(live).kind, Sent.CLOSE)
    assert_equal(site.next(live).kind, Sent.END)
    assert_true(site.untouched())


def test_a_session_that_ended_before_the_first_message_gets_no_terminal() raises:
    """Proves: a session that ended between the upgrade and the first message gets no terminal: the first message is right and the
    answer is `token_revoked`, with no certificate signed.

    Catches: a terminal opened for a user who signed out while the socket was opening.
    """
    var site = good_site("term-ended")
    var live = site.connect()
    site.sessions.end(site.session)
    live.browser.text(site.hello(80, 24))
    assert_equal(len(site.closed(live, "token_revoked")), 0)
    assert_true(site.untouched())


def test_a_ping_is_answered_with_a_pong() raises:
    """Proves: a ping gets a pong with its payload, at any time, and does not end the terminal.

    Catches: a proxy's ping that is not answered and so cuts the socket.
    """
    var site = good_site("term-ping")
    var live = site.connect()
    live.browser.raw(client_frame(9, String("hi").as_bytes()))
    var got = site.next(live)
    assert_equal(got.kind, Sent.PONG)
    assert_equal(len(got.bytes), 2)
    assert_equal(got.bytes[0], UInt8(ord("h")))
    assert_equal(got.bytes[1], UInt8(ord("i")))
    live.browser.text("not a first message")
    _ = site.closed(live, "bad_request")


def _refused_host(mut site: Site, host: String, cause: String) raises:
    var live = site.connect(host)
    live.browser.text(site.hello(80, 24))
    assert_equal(len(site.closed(live, cause)), 0)


def test_the_refusals_before_signing_end_the_socket_with_their_token() raises:
    """Proves: the refusals of the checks before anything is signed end the socket with the refusal's own token, with no status before
    it and no certificate: a host outside the operator's classes (`not_permitted`), one that is not enrolled (`unknown_host`) and a host
    id that is none (`invalid_request`), the two first audited as `ssh_denied`; a host with no pinned key set (`no_pin`); and a store
    that fails (`store_failed`).

    Catches: a terminal that signs a certificate before the operator is known to be allowed and the host key pinned, and a refusal told
    in words that are not the token the page switches on.
    """
    var site = good_site("term-refusals")
    _refused_host(site, "nuc", "not_permitted")
    _refused_host(site, "node-99", "unknown_host")
    _refused_host(site, "Not A Host", "invalid_request")
    var denied = List[String]()
    var rows = site.rig.world.ledger.audit()
    for i in range(len(rows)):
        if rows[i].line.action == "ssh_denied":
            denied.append(rows[i].line.detail.copy())
    assert_equal(len(denied), 2)
    assert_equal(denied[0], '{"why":"not_permitted"}')
    assert_equal(denied[1], '{"why":"unknown_host"}')
    site.rig.world.hosts.fail = True
    _refused_host(site, String(HOST), "store_failed")
    site.rig.world.hosts.fail = False
    var unpinned = Site("term-no-pin", Behavior(), KIND_SSH)
    _refused_host(unpinned, String(HOST), "no_pin")
    assert_equal(site.certs(), 0)
    assert_equal(unpinned.certs(), 0)


def test_a_random_source_that_fails_ends_the_socket_before_anything_is_signed() raises:
    """Proves: a coordinator whose random source gives no bytes cannot make the terminal's key: the socket ends `error` after
    `signing`, with no certificate.

    Catches: a terminal that goes on with a key made from nothing.
    """
    var tune = Tune()
    tune.random_fails = True
    var site = Site("term-no-random", Behavior(), KIND_SSH, pin(), String(HOST), "operator", tune^)
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    var before = site.closed(live, "error")
    var told = steps(before)
    assert_equal(len(told), 1)
    assert_equal(told[0], "signing")
    assert_equal(site.certs(), 0)


def test_a_host_key_outside_the_pin_ends_the_terminal_before_the_certificate_is_shown() raises:
    """Proves: a host whose sshd presents a key outside the pinned set ends the terminal `host_key_mismatch` after `signing` and
    `connecting`, and the host never saw a login (the certificate was not shown); the certificate was signed and the tunnel opened
    and closed, both in the book.

    Catches: a client that shows its certificate to whatever answers on the host's address, which a host that changed address would
    hand to another machine.
    """
    var other = List[String]()
    other.append(String("SHA256:", String("A") * 43))
    var site = Site("term-key-mismatch", Behavior(), KIND_SSH, Optional[List[String]](other^))
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    var before = site.closed(live, "host_key_mismatch")
    var told = steps(before)
    assert_equal(len(told), 2)
    assert_equal(told[0], "signing")
    assert_equal(told[1], "connecting")
    site.settle(live)
    assert_equal(site.seen_count(), 0)
    assert_equal(site.certs(), 1)
    assert_equal(len(site.tunnel_lines()), 2)


def test_a_changed_report_does_not_change_the_pin_the_terminal_trusts() raises:
    """Proves: a host that reports other keys than the pinned ones is still reached by the pinned set: the terminal opens and runs,
    and the host's key is the pinned one.

    Catches: a terminal that trusts what the host's heartbeat reports instead of the operator's pin.
    """
    var site = good_site("term-changed")
    var reported = List[String]()
    reported.append(String("SHA256:", String("B") * 43))
    site.rig.book.heard(String(HOST), "127.0.0.1", reported)
    var live = opened(site)
    live.browser.binary(String("exit\r").as_bytes())
    _ = site.closed(live, "exit")


def _host_refuses(name: String, var behavior: Behavior, cause: String, login_refused: Bool) raises:
    var site = Site(name, behavior^, KIND_SSH, pin())
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    var before = site.closed(live, cause)
    var told = steps(before)
    assert_equal(len(told), 2)
    assert_equal(told[0], "signing")
    assert_equal(told[1], "connecting")
    site.settle(live)
    if login_refused:
        var seen = site.hosts[0].sshd.value().seen.copy()
        assert_true(seen[0].is_login)
        assert_equal(seen[0].user, "root")
        assert_false(seen[0].accepted)
    assert_equal(len(site.tunnel_lines()), 2)


def test_a_host_that_refuses_the_login_the_pty_or_the_shell_is_told_as_such() raises:
    """Proves: a host that does not trust the CA that signed the certificate refuses the login (`auth_refused`, and the host saw the
    login refused), and one that refuses the pty, one that refuses the shell, one that refuses to open the channel (each
    `shell_refused`) and one that closes the channel in answer to the shell request (`error`: the tunnel has said nothing) each end the
    terminal with their own cause after `signing` and `connecting`, never `opened`; the tunnel's close is in the book.

    Catches: a refusal of the host told as another one, and a terminal that says `opened` for a shell that is not there.
    """
    var untrusting = Behavior()
    untrusting.trusts_ca = False
    _host_refuses("term-host-refuses-0", untrusting^, "auth_refused", True)
    var no_pty = Behavior()
    no_pty.refuse_pty = True
    _host_refuses("term-host-refuses-1", no_pty^, "shell_refused", False)
    var no_shell = Behavior()
    no_shell.refuse_shell = True
    _host_refuses("term-host-refuses-2", no_shell^, "shell_refused", False)
    var closing = Behavior()
    closing.close_on_shell = True
    _host_refuses("term-host-refuses-3", closing^, "error", False)
    var no_channel = Behavior()
    no_channel.refuse_channel = True
    _host_refuses("term-host-refuses-4", no_channel^, "shell_refused", False)


def test_a_host_that_hangs_up_ends_the_terminal_with_the_tunnels_cause() raises:
    """Proves: a host that closes the connection at once ends the terminal with the tunnel's own cause, `host_closed`, after
    `signing` and `connecting`.

    Catches: a connection that broke told as a refusal of the host or as no cause at all.
    """
    var site = Site("term-hang-up", Behavior(), KIND_HANG_UP, pin())
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    var before = site.closed(live, "host_closed")
    var told = steps(before)
    assert_equal(len(told), 2)
    assert_equal(told[0], "signing")
    assert_equal(told[1], "connecting")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
