# =============================================================================
# bridge.mojo -- the bridge of a console stream (decisions D6 and D12, and section 17.3 of the console broker's design): the bytes
# between the browser's WebSocket and the device, both ways, until one side ends.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/bridge.rs. Each side is a `Pipe` of bounded queues, which the coordinator fills from
# the WebSocket's messages and the device's reads, and drains to the WebSocket's frames and the device's writes. The bridge takes
# a message from one side only once the other side has room for it, so a side that does not take what it is sent stops the bridge
# reading the other: the bytes held are at most what the queues hold, whatever either side does.
#
# For a serial console the bridge also drops, from what the browser sends, the escape byte of the BMC tool (`SOL_ESCAPE`), which
# any WebSocket client could send and which would let it end the tool's session; and from what the device sends, the tool's own
# banner line (`[SOL Session operational. ...]`), which on a pipe comes out with the host's first bytes and holds the escape byte.
# A screen's bytes cross unchanged.
#
# No socket, process or clock. Differences from the Rust: the bridge is not a future but `Bridge.step`, which makes every move the
# queues allow, in a fixed order (the browser to the device, then the device to the browser), and answers the side that ended, if
# one did; the caller steps it when a queue may have changed. When a side ends the bridge closes its four ends (what the Rust does
# by dropping them), and a step after that answers the same end. The Rust `select!` polls its two directions in no fixed order; a
# test that ended both sides at once would meet that difference, and none does.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_console.channel import (
    RECV_DISCONNECTED,
    RECV_OK,
    Receiver,
    SEND_OK,
    Sender,
)
from hostkeeper_console.ipmi import SOL_ESCAPE
from hostkeeper_console.session import Kind

comptime BANNER: StaticString = "[SOL Session operational."
"""The start of the BMC tool's banner line."""

comptime MAX_BANNER = 128
"""The most bytes of a first line looked at for the banner: past them, the line is the host's."""


struct Pipe(Copyable, Movable):
    """One side of the bridge: what it sends, and where what it is sent goes."""

    var source: Receiver
    """The side's messages, in order; the end of the queue is the end of the side."""
    var sink: Sender
    """Where the other side's messages go; a closed queue is the end of the side."""

    def __init__(out self, source: Receiver, sink: Sender):
        self.source = source.copy()
        self.sink = sink.copy()


struct _MovedCell(Movable):
    var to_device: UInt64
    var to_browser: UInt64

    def __init__(out self):
        self.to_device = 0
        self.to_browser = 0


struct Moved(Copyable, Movable):
    """The bytes the bridge has passed each way, which the caller reads while it runs. Copies share the counts."""

    var _cell: ArcPointer[_MovedCell]

    def __init__(out self):
        self._cell = ArcPointer[_MovedCell](_MovedCell())

    def to_device(self) -> UInt64:
        """The bytes passed from the browser to the device, after the escape byte was dropped."""
        return self._cell[].to_device

    def to_browser(self) -> UInt64:
        """The bytes passed from the device to the browser, after the banner was dropped."""
        return self._cell[].to_browser

    def total(self) -> UInt64:
        """The bytes passed both ways together, saturating."""
        var a = self._cell[].to_device
        var b = self._cell[].to_browser
        if a > UInt64(18446744073709551615) - b:
            return UInt64(18446744073709551615)
        return a + b

    def add_to_device(self, count: Int):
        """Counts `count` bytes passed to the device."""
        self._cell[].to_device = _saturating(self._cell[].to_device, UInt64(count))

    def add_to_browser(self, count: Int):
        """Counts `count` bytes passed to the browser."""
        self._cell[].to_browser = _saturating(self._cell[].to_browser, UInt64(count))


def _saturating(a: UInt64, b: UInt64) -> UInt64:
    if a > UInt64(18446744073709551615) - b:
        return UInt64(18446744073709551615)
    return a + b


struct Ended(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The side that ended the bridge."""

    comptime BROWSER = Ended(0)
    """The browser's messages ended, or it takes no more."""
    comptime DEVICE = Ended(1)
    """The device's bytes ended, or it takes no more."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Browser" if self.index == 0 else "Device")


struct Banner(Movable):
    """The dropping of the BMC tool's banner line from the start of a serial console's output."""

    var held: Optional[List[UInt8]]
    """What came so far while it may still be the banner; none once it is known."""

    def __init__(out self, kind: Kind):
        """Looks for the banner in a serial console's output only."""
        if kind == Kind.SERIAL:
            self.held = Optional[List[UInt8]](List[UInt8]())
        else:
            self.held = Optional[List[UInt8]]()

    def strip(mut self, bytes: List[UInt8]) -> List[UInt8]:
        """What of `bytes` goes on to the browser: nothing while the start of the output may still be the banner; then all of
        it, but for the banner's line when it was the banner."""
        if not self.held:
            return bytes.copy()
        var held = self.held.take()
        for i in range(len(bytes)):
            held.append(bytes[i])
        var banner = String(BANNER).as_bytes()
        var compared = min(len(held), len(banner))
        for i in range(compared):
            if held[i] != banner[i]:
                return held^
        for i in range(len(held)):
            if held[i] == 10:
                var rest = List[UInt8]()
                for k in range(i + 1, len(held)):
                    rest.append(held[k])
                return rest^
        if len(held) > MAX_BANNER:
            return held^
        self.held = Optional[List[UInt8]](held^)
        return List[UInt8]()


struct Bridge(Movable):
    """Bridges `browser` and `device` for a session of `kind`, as the module says, counting the bytes in `moved`, until a side
    ends."""

    var kind: Kind
    var browser: Pipe
    var device: Pipe
    var moved: Moved
    var _banner: Banner
    var _ended: Optional[Ended]

    def __init__(out self, kind: Kind, browser: Pipe, device: Pipe, moved: Moved):
        self.kind = kind
        self.browser = browser.copy()
        self.device = device.copy()
        self.moved = moved.copy()
        self._banner = Banner(kind)
        self._ended = Optional[Ended]()

    def step(mut self) -> Optional[Ended]:
        """Makes every move the queues allow, and answers the side that ended the bridge, if one did (and closes the four ends
        of the two pipes when it does). Each message is taken from a side only when the other side has room for it."""
        if self._ended:
            return self._ended
        var ended = self._up()
        if not ended:
            ended = self._down()
        if ended:
            self.browser.sink.close()
            self.browser.source.close()
            self.device.sink.close()
            self.device.source.close()
            self._ended = ended
        return ended

    def _up(mut self) -> Optional[Ended]:
        """The browser's messages to the device."""
        while True:
            if self.device.sink.is_closed():
                return Optional[Ended](Ended.DEVICE)
            if not self.device.sink.has_room():
                return Optional[Ended]()
            var bytes = List[UInt8]()
            var got = self.browser.source.try_recv(bytes)
            if got == RECV_DISCONNECTED:
                return Optional[Ended](Ended.BROWSER)
            if got != RECV_OK:
                return Optional[Ended]()
            if self.kind == Kind.SERIAL:
                var kept = List[UInt8]()
                for i in range(len(bytes)):
                    if bytes[i] != SOL_ESCAPE:
                        kept.append(bytes[i])
                bytes = kept^
            if len(bytes) > 0:
                self.moved.add_to_device(len(bytes))
                _ = self.device.sink.try_send(bytes^)

    def _down(mut self) -> Optional[Ended]:
        """The device's bytes to the browser."""
        while True:
            if self.browser.sink.is_closed():
                return Optional[Ended](Ended.BROWSER)
            if not self.browser.sink.has_room():
                return Optional[Ended]()
            var bytes = List[UInt8]()
            var got = self.device.source.try_recv(bytes)
            if got == RECV_DISCONNECTED:
                return Optional[Ended](Ended.DEVICE)
            if got != RECV_OK:
                return Optional[Ended]()
            var shown = self._banner.strip(bytes)
            if len(shown) > 0:
                self.moved.add_to_browser(len(shown))
                _ = self.browser.sink.try_send(shown^)
