# =============================================================================
# test_ssh_terminal_parts.mojo -- the terminal's messages, its signing and the browsers that leave in other ways (ssh_terminal.mojo).
# =============================================================================
#
# Proves what the Rust tests pin through the whole terminal, at the seam of the function that decides it, and the cases of the terminal
# the Rust tests reach only by a socket that breaks: these have no Rust test of their own under these names.
#
# Ports (by the behaviour they assert, under the Rust test that asserts it through the socket): the first message's shape and size range
# of `a_first_message_that_is_not_the_sessions_is_refused_with_nothing_done`, the resize of
# `a_message_the_terminal_does_not_take_ends_it_bad_request` and `the_smallest_and_the_largest_size_are_taken_first_and_as_a_resize`,
# and the refusals of `the_refusals_before_signing_end_the_socket_with_their_token` for the signing itself.
# Not here: nothing of the Rust's is left out by this file.
# Differences: a user name that is no operator's, a host pin the SSH client cannot take and a browser that drops the connection without
# a close frame are cases of the Mojo terminal's own steps (the Rust finds the first in the route, and the others end in the same
# `error` and nothing-told paths as a socket that breaks).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.stream_port import DuplexConn

from hostkeeper_coordinator_ssh.ssh_sign import Signing
from hostkeeper_coordinator_ssh.ssh_terminal import (
    Ended,
    Size,
    Terminal,
    TerminalStart,
    closed_text,
    hello_of,
    resize_of,
    sign,
    size_ok,
    status_text,
    terminal_key,
)
from hostkeeper_coordinator_ssh.ssh_terminal_rig import KIND_SSH, Live, Sent, Site, client_frame, text_frame
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, Watched, Watching, operator_caller
from hostkeeper_coordinator_ssh.ssh_testing_sshd import Behavior, host_fingerprint
from hostkeeper_coordinator_ssh.ssh_tunnel import MAX_FRAME
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST


def pin() -> Optional[List[String]]:
    var keys = List[String]()
    keys.append(host_fingerprint())
    return Optional[List[String]](keys^)


def test_the_first_message_is_an_object_of_a_string_and_two_whole_numbers() raises:
    """Proves: the first message is read from a JSON object with `csrf` a string and `cols` and `rows` whole numbers of 0 to 4294967295;
    anything else (a member twice, as serde refuses a struct's field given twice, another type, a fraction, a negative, one past the range, a missing member, text that is no JSON, an array) is none.

    Catches: a first message that is taken when a member is of the wrong type or out of the range of the number it is read into.
    """
    var ok = hello_of('{"csrf":"t","cols":80,"rows":24}')
    assert_true(Bool(ok))
    assert_equal(ok.value().csrf, "t")
    assert_equal(ok.value().size, Size(80, 24))
    assert_true(Bool(hello_of('{"csrf":"t","cols":4294967295,"rows":0}')))
    assert_false(Bool(hello_of('{"csrf":"t","cols":4294967296,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"t","cols":-1,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"t","cols":80.5,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"t","cols":"80","rows":24}')))
    assert_false(Bool(hello_of('{"csrf":7,"cols":80,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"t","cols":80}')))
    assert_false(Bool(hello_of('{"cols":80,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"x","csrf":"y","cols":80,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"x","cols":80,"cols":80,"rows":24}')))
    assert_false(Bool(hello_of('{"csrf":"x","cols":80,"rows":24,"rows":24}')))
    assert_true(Bool(hello_of('{"csrf":"x","cols":80,"rows":24,"other":1,"other":2}')))
    assert_false(Bool(hello_of('[1,2]')))
    assert_false(Bool(hello_of("hello")))


def test_a_resize_is_a_resize_message_of_a_size_in_range() raises:
    """Proves: a resize message is `{"type":"resize","cols","rows"}` with a size of 1..=500 by 1..=200 and nothing else: the edges
    are taken and one past them is not; another type, a missing member and a non-object are none.

    Catches: a range that is off by one at either end, a message of another type taken as a resize, and a duplicate member taken for its first.
    """
    assert_equal(resize_of('{"type":"resize","cols":1,"rows":1}').value(), Size(1, 1))
    assert_equal(resize_of('{"type":"resize","cols":500,"rows":200}').value(), Size(500, 200))
    assert_false(Bool(resize_of('{"type":"resize","cols":0,"rows":1}')))
    assert_false(Bool(resize_of('{"type":"resize","cols":501,"rows":1}')))
    assert_false(Bool(resize_of('{"type":"resize","cols":1,"rows":0}')))
    assert_false(Bool(resize_of('{"type":"resize","cols":1,"rows":201}')))
    assert_false(Bool(resize_of('{"type":"scroll","cols":1,"rows":1}')))
    assert_false(Bool(resize_of('{"type":"resize","type":"resize","cols":1,"rows":1}')))
    assert_false(Bool(resize_of('{"type":"resize","cols":1,"cols":1,"rows":1}')))
    assert_false(Bool(resize_of('{"type":"resize","cols":1,"rows":1,"rows":1}')))
    assert_true(Bool(resize_of('{"type":"resize","cols":1,"rows":1,"x":1,"x":2}')))
    assert_false(Bool(resize_of('{"cols":1,"rows":1}')))
    assert_false(Bool(resize_of('{"type":"resize","cols":1}')))
    assert_false(Bool(resize_of("typed")))
    assert_true(size_ok(500, 200))
    assert_false(size_ok(501, 200))


def test_the_messages_of_the_terminal_are_written_as_the_page_reads_them() raises:
    """Proves: a status message writes its members in the order `type`, `step`, `login_user` and a closed message `type`, `cause`, with
    the characters of a string escaped; an `Ended` says its cause.

    Catches: a message whose members or escapes differ from what serde_json writes, which the page would not read.
    """
    assert_equal(status_text("signing", Optional[String]()), '{"type":"status","step":"signing"}')
    assert_equal(status_text("opened", Optional[String]("root")), '{"type":"status","step":"opened","login_user":"root"}')
    assert_equal(status_text("opened", Optional[String]('a"b')), '{"type":"status","step":"opened","login_user":"a\\"b"}')
    assert_equal(closed_text("exit"), '{"type":"closed","cause":"exit"}')
    assert_equal(String(Ended("no_pin")), "no_pin")


def test_a_terminal_key_needs_a_signing_and_a_random_source() raises:
    """Proves: a coordinator with no SSH signing has no terminal key (`not_configured`), and a signing of a host the operator may not
    reach is refused with the refusal's token (`not_permitted`), after the key was made.

    Catches: a terminal key made when nothing can sign for it, and a refusal of the signing told in other words.
    """
    var none = Optional[Signing[Watched, Watching]]()
    var cause = String()
    try:
        _ = terminal_key(none)
    except ended:
        cause = String(ended)
    assert_equal(cause, "not_configured")

    var site = Site("parts-sign", Behavior(), KIND_SSH, pin())
    var refused = String()
    try:
        _ = sign(site.rig.world.ssh, operator_caller(), "nuc", site.rig.world.hosts)
    except ended:
        refused = String(ended)
    assert_equal(refused, "not_permitted")
    assert_equal(site.certs(), 0)


def test_a_session_whose_user_is_no_operators_name_gets_forbidden() raises:
    """Proves: a terminal started for a user whose name is no operator's name ends `forbidden` at once, with nothing signed.

    Catches: a terminal that goes on as a caller it could not name.
    """
    var site = Site("parts-name", Behavior(), KIND_SSH, pin())
    var live = site.connect_with(TerminalStart("Not A Name", site.session, site.csrf, String(HOST), 10))
    live.browser.text(site.hello(80, 24))
    assert_equal(len(site.closed(live, "forbidden")), 0)
    assert_equal(site.certs(), 0)


def test_a_pin_the_client_cannot_take_ends_the_terminal_with_an_error() raises:
    """Proves: a pinned key that is not a `SHA256:` fingerprint of 43 characters is refused by the SSH client before it is built, and
    the terminal ends `error` after `signing` and `connecting` (the tunnel is opened and closed).

    Catches: a terminal that hangs, or says nothing, when the client cannot be made.
    """
    var bad = List[String]()
    bad.append(String("not a fingerprint"))
    var site = Site("parts-bad-pin", Behavior(), KIND_SSH, Optional[List[String]](bad^))
    var live = site.connect()
    live.browser.text(site.hello(80, 24))
    var before = site.closed(live, "error")
    assert_equal(len(before), 2)
    site.assert_closed(live, "eof")


def test_a_browser_that_drops_the_connection_ends_the_terminal_and_its_tunnel() raises:
    """Proves: a browser whose connection ends without a close frame, before the first message and after the shell is open, ends the
    terminal with nothing told and the tunnel closes; a pong is passed over and a ping in the middle of the session is answered.

    Catches: a terminal that waits for a close frame that a dropped connection never sends.
    """
    var site = Site("parts-drop", Behavior(), KIND_SSH, pin())
    var early = site.connect()
    early.browser.conn.close()
    site.settle(early)
    assert_equal(site.certs(), 0)

    var live = site.connect()
    live.browser.raw(client_frame(10, String("p").as_bytes()))
    live.browser.text(site.hello(80, 24))
    _ = site.status(live, "signing")
    _ = site.status(live, "connecting")
    _ = site.status(live, "opened")
    _ = site.output_until(live, "welcome\r\n")
    live.browser.raw(client_frame(9, String("hi").as_bytes()))
    assert_equal(site.next(live).kind, Sent.PONG)
    live.browser.conn.close()
    site.settle(live)
    site.assert_closed(live, "eof")


def test_a_browser_that_pings_and_never_reads_is_not_read_past_a_bounded_queue() raises:
    """Proves: a browser that streams pings of the largest payload (125 bytes) over a small pipe and reads nothing leaves the terminal
    with at most `2 * MAX_FRAME` bytes to write plus one pong, and is itself no longer read; once it reads, every ping is answered, in
    order and with its payload, and the first message that follows the pings is still read.

    Catches: a pong queue that grows with every ping of a browser that never reads.
    """
    var site = Site("parts-pings", Behavior(), KIND_SSH, pin())
    var live = site.connect_with(site.start(String(HOST)), 4096)
    var payload = List[UInt8]()
    for i in range(125):
        payload.append(UInt8(i))
    var ping = client_frame(9, Span(payload))
    comptime PINGS = 1000
    var stream = List[UInt8]()
    for _ in range(PINGS):
        for i in range(len(ping)):
            stream.append(ping[i])
    var hello = text_frame(site.hello(80, 24))
    for i in range(len(hello)):
        stream.append(hello[i])
    var at = 0
    var most = 0
    for _ in range(400):
        at += live.browser.conn.try_write(Span(stream)[at:])
        site.pump(live)
        most = max(most, len(live.term.outq) - live.term.out_at)
    assert_true(most <= 2 * MAX_FRAME + 2 + 125, String("the terminal queued ", most, " bytes for a browser that reads nothing"))
    assert_true(at < len(stream), "a browser that reads nothing was read to the end")

    var pongs = 0
    for _ in range(40 * PINGS):
        if pongs == PINGS:
            break
        if at < len(stream):
            at += live.browser.conn.try_write(Span(stream)[at:])
        site.pump(live)
        while pongs < PINGS:
            var sent = live.browser.next()
            if not sent:
                break
            assert_equal(sent.value().kind, Sent.PONG)
            assert_true(sent.value().bytes == payload, "a pong does not carry its ping's payload")
            pongs += 1
    assert_equal(pongs, PINGS)
    for _ in range(100):
        if at >= len(stream):
            break
        at += live.browser.conn.try_write(Span(stream)[at:])
        site.pump(live)
    assert_equal(at, len(stream))
    _ = site.status(live, "signing")
    live.browser.conn.close()
    site.settle(live)


def test_a_step_reads_a_bounded_number_of_pings_and_pongs() raises:
    """Proves: a step takes at most a bounded number of pings and pongs from the browser, so 200 pongs ahead of the first message
    leave the terminal waiting for that message after one step, and later steps read it.

    Catches: a step that keeps reading for as long as the browser keeps sending pongs.
    """
    var site = Site("parts-pongs", Behavior(), KIND_SSH, pin())
    var live = site.connect()
    var pong = client_frame(10, String("p").as_bytes())
    for _ in range(200):
        live.browser.raw(pong)
    live.browser.text(site.hello(80, 24))
    _ = site.step_terminal(live.term)
    assert_equal(live.term.phase, Terminal[DuplexConn].HELLO)
    _ = site.status(live, "signing")
    live.browser.conn.close()
    site.settle(live)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
