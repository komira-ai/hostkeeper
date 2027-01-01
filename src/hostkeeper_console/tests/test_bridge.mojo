# =============================================================================
# test_bridge.mojo -- the bridge, stepped by hand (bridge.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/bridge_tests.rs): bytes_cross_the_bridge_both_ways_unchanged,
# a_serial_console_drops_the_escape_byte_and_the_tools_banner, output_that_is_not_the_banner_is_passed_whole,
# reads_pause_while_the_write_side_blocks, either_side_ending_ends_the_bridge. Each step makes every move the queues allow, so
# what it took and what it left is read exactly after each step, with no runtime, clock or sleep.
#
# Differences from the Rust: the bridge is a value stepped with `Bridge.step`, which answers the side that ended it (the Rust
# future is Ready) or nothing (Pending); a dropped end of a channel is `close()` of that end.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.bridge import Banner, BANNER, Bridge, Ended, Moved, Pipe
from hostkeeper_console.channel import (
    RECV_DISCONNECTED,
    RECV_EMPTY,
    RECV_OK,
    SEND_FULL,
    SEND_OK,
    Receiver,
    Sender,
    channel,
)
from hostkeeper_console.session import Kind


def _msg(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


struct Ends(Movable):
    """The test's ends of a bridge: what it types and reads as the browser, what it says and hears as the device."""

    var typed: Sender
    var shown: Receiver
    var said: Sender
    var told: Receiver
    var bridge: Bridge

    def __init__(out self, kind: Kind, moved: Moved):
        var typed = channel(1)
        var to_browser = channel(1)
        var said = channel(1)
        var to_device = channel(1)
        self.typed = typed[0].copy()
        self.shown = to_browser[1].copy()
        self.said = said[0].copy()
        self.told = to_device[1].copy()
        self.bridge = Bridge(
            kind,
            Pipe(typed[1], to_browser[0]),
            Pipe(said[1], to_device[0]),
            moved,
        )

    def step(mut self) -> Optional[Ended]:
        return self.bridge.step()

    def typed_send(self, bytes: List[UInt8]) -> Int:
        return self.typed.try_send(bytes.copy())

    def said_send(self, bytes: List[UInt8]) -> Int:
        return self.said.try_send(bytes.copy())


def _every() -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(256):
        out.append(UInt8(i))
    return out^


# Proves: the bytes of a screen cross both ways exactly as sent, every byte value among them (0xff and the banner's text
# included), each message as one message, in order; the counts of bytes each way are kept.
# Catches: a bridge that changes, merges, reorders or drops a screen's bytes, which would break RFB and its authentication inside
# the stream.
def test_bytes_cross_the_bridge_both_ways_unchanged() raises:
    var moved = Moved()
    var ends = Ends(Kind.SCREEN, moved)
    var every = _every()
    var banner = _msg("[SOL Session operational.  Use ~? for help]\n")
    for round in range(2):
        var up = every.copy() if round == 0 else banner.copy()
        var down = banner.copy() if round == 0 else every.copy()
        assert_equal(ends.typed_send(up), SEND_OK)
        assert_equal(ends.said_send(down), SEND_OK)
        assert_false(Bool(ends.step()))
        var got = List[UInt8]()
        assert_equal(ends.told.try_recv(got), RECV_OK)
        assert_true(got == up)
        assert_equal(ends.shown.try_recv(got), RECV_OK)
        assert_true(got == down)
    var total = UInt64(len(every) + len(banner))
    assert_equal(moved.to_device(), total)
    assert_equal(moved.to_browser(), total)
    assert_equal(moved.total(), 2 * total)


# Proves: a serial console drops the escape byte 0xff from what the browser sends (a message of nothing else is not passed on at
# all) and passes every other byte; and drops the tool's banner line from the start of the device's output, even when it comes in
# pieces and with the host's first bytes after it, passing what follows unchanged, a later banner text included.
# Catches: a client that ends the tool's session or reaches its escape commands by sending 0xff, and the banner, which holds
# 0xff, shown in the terminal.
def test_a_serial_console_drops_the_escape_byte_and_the_tools_banner() raises:
    var moved = Moved()
    var ends = Ends(Kind.SERIAL, moved)
    var typed = _msg("ls")
    typed.append(0xFF)
    typed.append(UInt8(ord(".")))
    typed.append(UInt8(ord("\r")))
    assert_equal(ends.typed_send(typed), SEND_OK)
    assert_false(Bool(ends.step()))
    var got = List[UInt8]()
    assert_equal(ends.told.try_recv(got), RECV_OK)
    assert_equal(_text(got), "ls.\r")
    var only = List[UInt8]()
    only.append(0xFF)
    only.append(0xFF)
    assert_equal(ends.typed_send(only), SEND_OK)
    assert_false(Bool(ends.step()))
    assert_equal(ends.told.try_recv(got), RECV_EMPTY)

    var second = _msg(" operational.  Use ")
    second.append(0xFF)
    for b in String("? for help]").as_bytes():
        second.append(b)
    var pieces = List[List[UInt8]]()
    pieces.append(_msg("[SOL Session"))
    pieces.append(second^)
    for i in range(len(pieces)):
        assert_equal(ends.said_send(pieces[i]), SEND_OK)
        assert_false(Bool(ends.step()))
        assert_equal(ends.shown.try_recv(got), RECV_EMPTY)
    assert_equal(ends.said_send(_msg("\r\nlogin: ")), SEND_OK)
    assert_false(Bool(ends.step()))
    assert_equal(ends.shown.try_recv(got), RECV_OK)
    assert_equal(_text(got), "login: ")
    var again = _msg("[SOL Session operational.\n")
    assert_equal(ends.said_send(again), SEND_OK)
    assert_false(Bool(ends.step()))
    assert_equal(ends.shown.try_recv(got), RECV_OK)
    assert_true(got == again)
    assert_equal(moved.to_device(), 4)


# Proves: a serial console's output that does not start with the banner is passed whole at once (one that differs at its first
# byte, and one that starts like the banner and then differs); a first line longer than a banner can be is passed once it is,
# newline or not; a first line that is the banner's start and no more is held, and dropped with the device's end.
# Catches: a host's first bytes held back for ever, or eaten, because they are not the banner.
def test_output_that_is_not_the_banner_is_passed_whole() raises:
    var moved = Moved()
    var cases = List[String]()
    cases.append("login: ")
    cases.append("[SOL Sessions are over\n")
    cases.append("[SOL Session")
    for i in range(len(cases)):
        var ends = Ends(Kind.SERIAL, moved)
        assert_equal(ends.said_send(_msg(cases[i])), SEND_OK)
        assert_false(Bool(ends.step()))
        var got = List[UInt8]()
        var status = ends.shown.try_recv(got)
        if cases[i] == "[SOL Session":
            assert_equal(status, RECV_EMPTY)
            ends.said.close()
            var ended = ends.step()
            assert_true(Bool(ended) and ended.value() == Ended.DEVICE)
            assert_equal(ends.shown.try_recv(got), RECV_DISCONNECTED)
        else:
            assert_equal(status, RECV_OK)
            assert_equal(_text(got), cases[i])

    var ends = Ends(Kind.SERIAL, moved)
    var long = _msg("[SOL Session operational.")
    while len(long) < 129:
        long.append(UInt8(ord("x")))
    var head = List[UInt8]()
    var tail = List[UInt8]()
    for i in range(len(long)):
        if i < 100:
            head.append(long[i])
        else:
            tail.append(long[i])
    assert_equal(ends.said_send(head), SEND_OK)
    assert_false(Bool(ends.step()))
    var got = List[UInt8]()
    assert_equal(ends.shown.try_recv(got), RECV_EMPTY)
    assert_equal(ends.said_send(tail), SEND_OK)
    assert_false(Bool(ends.step()))
    assert_equal(ends.shown.try_recv(got), RECV_OK)
    assert_true(got == long)


# Proves: with the device taking nothing, the bridge takes one message of the browser and passes it, and no more: the next waits
# in the browser's channel and the one after does not fit; once the device takes one, the bridge takes the next. The same the
# other way, with a browser that reads nothing.
# Catches: a bridge that reads a side while the other's write is blocked, which a slow browser or a stuck device would turn into
# memory without bound.
def test_reads_pause_while_the_write_side_blocks() raises:
    var moved = Moved()
    for direction in range(2):
        var ends = Ends(Kind.SCREEN, moved)
        var got = List[UInt8]()
        for step_no in range(1):
            _ = step_no
            var sent = ends.typed_send(_msg("one")) if direction == 0 else ends.said_send(_msg("one"))
            assert_equal(sent, SEND_OK)
            assert_false(Bool(ends.step()))
            sent = ends.typed_send(_msg("two")) if direction == 0 else ends.said_send(_msg("two"))
            assert_equal(sent, SEND_OK)
            assert_false(Bool(ends.step()))
            sent = ends.typed_send(_msg("three")) if direction == 0 else ends.said_send(_msg("three"))
            assert_equal(sent, SEND_FULL)
            var status = ends.told.try_recv(got) if direction == 0 else ends.shown.try_recv(got)
            assert_equal(status, RECV_OK)
            assert_equal(_text(got), "one")
            assert_false(Bool(ends.step()))
            sent = ends.typed_send(_msg("three")) if direction == 0 else ends.said_send(_msg("three"))
            assert_equal(sent, SEND_OK)
            status = ends.told.try_recv(got) if direction == 0 else ends.shown.try_recv(got)
            assert_equal(status, RECV_OK)
            assert_equal(_text(got), "two")
            assert_false(Bool(ends.step()))
            status = ends.told.try_recv(got) if direction == 0 else ends.shown.try_recv(got)
            assert_equal(status, RECV_OK)
            assert_equal(_text(got), "three")


# Proves: the bridge ends, naming the side, when the browser's messages end, when the browser takes no more, when the device's
# bytes end, and when the device takes no more; even when the side that ended is not the one the bridge was waiting on; once
# ended it stays ended, with every end closed.
# Catches: a stream that outlives its browser tab or its device, holding the host's one session.
def test_either_side_ending_ends_the_bridge() raises:
    var moved = Moved()
    var a = Ends(Kind.SERIAL, moved)
    assert_false(Bool(a.step()))
    a.typed.close()
    var ended = a.step()
    assert_true(Bool(ended) and ended.value() == Ended.BROWSER)
    var again = a.step()
    assert_true(Bool(again) and again.value() == Ended.BROWSER)
    assert_equal(a.typed_send(_msg("x")), 2)
    assert_true(a.told.is_drained())

    var b = Ends(Kind.SERIAL, moved)
    b.shown.close()
    ended = b.step()
    assert_true(Bool(ended) and ended.value() == Ended.BROWSER)

    var c = Ends(Kind.SCREEN, moved)
    assert_false(Bool(c.step()))
    c.said.close()
    ended = c.step()
    assert_true(Bool(ended) and ended.value() == Ended.DEVICE)

    var d = Ends(Kind.SCREEN, moved)
    d.told.close()
    ended = d.step()
    assert_true(Bool(ended) and ended.value() == Ended.DEVICE)
    assert_equal(String(Ended.BROWSER), "Browser")
    assert_equal(String(Ended.DEVICE), "Device")


# Proves: the banner filter is off for a screen, and the banner text is the one the tool prints.
# Catches: a screen's first line, which is RFB's version string, dropped as a banner.
def test_a_screen_keeps_everything_of_the_first_line() raises:
    var screen = Banner(Kind.SCREEN)
    var line = _msg("[SOL Session operational.\n")
    assert_true(screen.strip(line) == line)
    assert_equal(String(BANNER), "[SOL Session operational.")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
