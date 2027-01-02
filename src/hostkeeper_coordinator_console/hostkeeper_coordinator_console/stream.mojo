"""The stream of a console over a WebSocket (`stream.rs` of the Rust module): the client's messages to the device and the device's
bytes to the client, until one side ends, a stop is asked or the client breaks the protocol; then the end of the output, the close
frame, the payload's deactivation and the `console_close` line.

There are no tasks: `StreamRun.step` moves what can move now and answers whether the stream is over; the lane that holds the
stream calls it while its client or device may have something to give (see the README). The clock of the grace periods is the
coordinator's, in seconds."""

from log import ArgStr, Field, debug
from websocket import (
    WS_DECODE_ERROR,
    WS_DECODE_NEED_MORE,
    WS_OP_BINARY,
    WS_OP_CLOSE,
    WS_OP_PING,
    WS_OP_PONG,
    WS_OP_TEXT,
    WsRefusal,
    decode_message,
    encode_close_code,
    encode_frame,
    encode_pong,
)

from hostkeeper_console.bridge import Bridge, Ended, Pipe
from hostkeeper_console.channel import RECV_OK, Receiver, Sender, channel
from hostkeeper_console.close import Close
from hostkeeper_console.session import Kind
from hostkeeper_console.sol import ended as sol_ended, taken

from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.attach import Attached
from hostkeeper_coordinator_console.console import By, Console, NANOS
from hostkeeper_coordinator_console.device import DeviceRun, Reached, deactivate, reach
from hostkeeper_coordinator_console.sessions import closed, coordinator_by, now_ns

comptime MAX_MESSAGE: Int = 64 * 1024
"""The largest message a client may send."""
comptime CLOSE_GRACE_SECS: Int = 5
"""How long a client is given to take the end of its output and then the close frame."""
comptime CLOSE_NORMAL: Int = 1000
comptime CLOSE_PROTOCOL: Int = 1002
comptime CLOSE_TOO_BIG: Int = 1009
comptime _READ_CLIENT: Int = 4096

comptime _REACHING: Int = 0
comptime _RELAYING: Int = 1
comptime _FLUSHING: Int = 2
comptime _CLOSING: Int = 3
comptime _SETTLING: Int = 4
comptime _DONE: Int = 5


struct Closing(Copyable, Movable):
    """How a stream ends: the close code and cause, whom the audit line names, and whether the payload is deactivated."""

    var code: Int
    var cause: String
    var by: By
    var deactivate: Bool

    def __init__(out self, code: Int, cause: String, by: By, deactivate: Bool):
        self.code = code
        self.cause = cause.copy()
        self.by = by.copy()
        self.deactivate = deactivate

    @staticmethod
    def of(close: Close, by: By) -> Self:
        return Self(close.code(), close.token(), by, False)


def closing_for_stop(mut run: DeviceRun, var stop: Closing) -> Closing:
    """The end of a relay that was told to stop: the stop's close and name; the payload is deactivated unless the BMC gave it to
    another session."""
    var text = run.stop()
    stop.deactivate = Bool(text) and not taken(text.value())
    return stop^


def closing_after(attached: Attached, mut run: DeviceRun, ended: Ended, bad_code: Int, bad_cause: String) -> Closing:
    """The end of a relay whose bridge ended on `ended`: the device's end says why (a serial console's tool text), or the client's
    (it left, or broke the protocol with `bad_code` and `bad_cause`)."""
    var text = run.stop()
    var ours = Bool(text) and not taken(text.value())
    if ended == Ended.DEVICE:
        if text:
            var close = Close.of_bmc(sol_ended(text.value()))
            var closing = Closing.of(close, coordinator_by())
            closing.deactivate = close == Close.DEVICE_UNREACHABLE
            return closing^
        return Closing(CLOSE_NORMAL, String("device_closed"), coordinator_by(), False)
    if bad_code == 0:
        return Closing(
            CLOSE_NORMAL, String("client_left"), By(attached.session.opened_by, attached.api_token), ours
        )
    return Closing(bad_code, bad_cause, coordinator_by(), ours)


def finish[B: Backend](mut console: Console, c: Coordinator[B], attached: Attached, closing: Closing):
    """Takes the session and its live entry out of the table and writes the `console_close` line: the peer, the seconds the stream
    was attached and the bytes each way."""
    var session = attached.session.copy()
    _ = console.table.sessions.remove(session.id)
    var at = console.table.index_of(session.host_id)
    if at >= 0 and console.table.live[at].id == session.id:
        console.table.remove(session.host_id)
    var now = now_ns(c)
    var attached_at = session.attachment.value().at if session.attachment else now
    var secs = max(now - attached_at, 0) // NANOS
    var more = List[Tuple[String, String]]()
    if attached.peer:
        more.append((String("peer"), attached.peer.value()))
    more.append((String("secs"), String(secs)))
    more.append((String("to_device"), String(attached.moved.to_device())))
    more.append((String("to_client"), String(attached.moved.to_browser())))
    closed(c, closing.by, session, closing.cause, c.core.ops.unix_now(), more)
    console.ended += 1


def settle[
    B: Backend, E: EnrolledHosts
](mut console: Console, c: Coordinator[B], enrolled: E, attached: Attached, closing: Closing):
    """The end of every stream: the payload is deactivated when the closing says so, then the session is finished."""
    if closing.deactivate:
        deactivate(console, c, enrolled, attached.session)
    finish(console, c, attached, closing)


def finish_not_upgraded[B: Backend](mut console: Console, c: Coordinator[B], attached: Attached):
    """The end of a stream whose connection was never handed over: a normal close of the coordinator, cause `not_upgraded`."""
    finish(console, c, attached, Closing(CLOSE_NORMAL, String("not_upgraded"), coordinator_by(), False))


struct StreamRun[S: PollStream & Deinitable](Movable):
    """One stream: the client's connection `S` (after the upgrade), the session it is attached to and the device it reaches."""

    var attached: Attached
    var client: Self.S
    var phase: Int
    var run: Optional[DeviceRun]
    var bridge: Optional[Bridge]
    var typed: Sender
    var typed_rx: Receiver
    var shown: Sender
    var shown_rx: Receiver
    var inbuf: List[UInt8]
    var outbox: List[UInt8]
    var eof: Bool
    var gone: Bool
    var bad_code: Int
    var bad_cause: String
    var closing: Optional[Closing]
    var deadline: Int

    def __init__(out self, var attached: Attached, var client: Self.S, var first: List[UInt8]):
        """`first` are the bytes the listener read past the upgrade request, which are the client's first frames."""
        self.attached = attached^
        self.client = client^
        self.phase = _REACHING
        self.run = Optional[DeviceRun]()
        self.bridge = Optional[Bridge]()
        var typed = channel(1)
        var shown = channel(1)
        self.typed = typed[0].copy()
        self.typed_rx = typed[1].copy()
        self.shown = shown[0].copy()
        self.shown_rx = shown[1].copy()
        self.inbuf = first^
        self.outbox = List[UInt8]()
        self.eof = False
        self.gone = False
        self.bad_code = 0
        self.bad_cause = String()
        self.closing = Optional[Closing]()
        self.deadline = 0

    def is_done(self) -> Bool:
        return self.phase == _DONE

    def step[
        B: Backend, E: EnrolledHosts
    ](mut self, mut console: Console, c: Coordinator[B], enrolled: E) -> Bool:
        """Moves what can move now; answers whether the stream is over (its line written, its session gone)."""
        if self.phase == _REACHING:
            self._reach(console, c, enrolled)
        elif self.phase == _RELAYING:
            self._relay()
        elif self.phase == _FLUSHING:
            self._flush(c.core.now())
        elif self.phase == _CLOSING:
            self._close(c.core.now())
        elif self.phase == _SETTLING:
            self._settle(console, c, enrolled)
        return self.phase == _DONE

    def _stopped(self) -> Optional[Closing]:
        var stop = self.attached.stop[].stop.copy()
        if not stop:
            return Optional[Closing]()
        return Optional[Closing](Closing.of(stop.value().close, stop.value().by))

    def _reach[B: Backend, E: EnrolledHosts](mut self, mut console: Console, c: Coordinator[B], enrolled: E):
        if self.attached.session.kind == Kind.SCREEN:
            var stop = self._stopped()
            if stop:
                self._leave(stop.take())
                return
        try:
            var reached = reach(console, c, enrolled, self.attached.session)
            var client = Pipe(self.typed_rx, self.shown)
            self.bridge = Optional[Bridge](Bridge(self.attached.session.kind, client, reached.pipe.copy(), self.attached.moved))
            self.run = Optional[DeviceRun](reached.take_run())
            self.phase = _RELAYING
        except close:
            self._leave(Closing.of(close, coordinator_by()))

    def _relay(mut self):
        var stop = self._stopped()
        if stop:
            var closing = closing_for_stop(self.run.value(), stop.take())
            self._leave(closing^)
            return
        self._client_in()
        self.run.value().step()
        var ended = self.bridge.value().step()
        self._client_out()
        if ended:
            var closing = closing_after(self.attached, self.run.value(), ended.value(), self.bad_code, self.bad_cause)
            self._leave(closing^)

    def _leave(mut self, var closing: Closing):
        """The relay is over (or never began): the device's end and the bridge are dropped, the client's queues closed, and the
        stream goes on to give the client what is left of its output."""
        self.bridge = Optional[Bridge]()
        self.run = Optional[DeviceRun]()
        self.typed_rx.close()
        self.shown.close()
        self.closing = Optional[Closing](closing^)
        self.deadline = -1
        self.phase = _FLUSHING

    def _client_in(mut self):
        """Reads the client and takes its messages into the queue to the device, as many as the queue has room for."""
        if self.gone:
            return
        if not self.eof:
            var got = List[UInt8]()
            var count = 0
            try:
                count = self.client.try_read(got, _READ_CLIENT)
            except:
                count = 0
            if count == 0:
                self.eof = True
            elif count > 0:
                for i in range(len(got)):
                    self.inbuf.append(got[i])
        while self.typed.has_room() and not self.gone:
            var decoded = decode_message(Span(self.inbuf), MAX_MESSAGE)
            if decoded.state == WS_DECODE_NEED_MORE:
                break
            if decoded.state == WS_DECODE_ERROR:
                if decoded.refusal.value() == WsRefusal.TOO_BIG:
                    self._bad(CLOSE_TOO_BIG, String("message_too_big"))
                else:
                    self._bad(CLOSE_PROTOCOL, String("protocol_error"))
                return
            var rest = List[UInt8]()
            for i in range(decoded.consumed, len(self.inbuf)):
                rest.append(self.inbuf[i])
            self.inbuf = rest^
            var kind = decoded.message.kind
            if kind == WS_OP_TEXT:
                _ = self.typed.try_send(List[UInt8](decoded.message.text.as_bytes()))
            elif kind == WS_OP_BINARY:
                _ = self.typed.try_send(decoded.message.payload.copy())
            elif kind == WS_OP_PING:
                self._queue(encode_pong(Span(decoded.message.payload)))
            elif kind == WS_OP_CLOSE:
                self._left()
        if self.eof and not self.gone and self.typed.has_room():
            self._left()

    def _left(mut self):
        self.gone = True
        self.typed.close()

    def _bad(mut self, code: Int, cause: String):
        self.bad_code = code
        self.bad_cause = cause.copy()
        self.gone = True
        self.typed.close()

    def _queue(mut self, frame: List[UInt8]):
        for i in range(len(frame)):
            self.outbox.append(frame[i])

    def _client_out(mut self):
        """Frames what the device said for the client and writes what the client takes."""
        while len(self.outbox) < MAX_MESSAGE:
            var message = List[UInt8]()
            if self.shown_rx.try_recv(message) != RECV_OK:
                break
            self._queue(encode_frame(WS_OP_BINARY, Span(message)))
        self._write_out()

    def _write_out(mut self):
        if len(self.outbox) == 0:
            return
        var count = 0
        try:
            count = self.client.try_write(Span(self.outbox))
        except:
            self.outbox = List[UInt8]()
            self.shown_rx.close()
            self.gone = True
            self.typed.close()
            return
        if count > 0:
            var rest = List[UInt8]()
            for i in range(count, len(self.outbox)):
                rest.append(self.outbox[i])
            self.outbox = rest^

    def _flush(mut self, now: Int):
        """Gives the client what the device said before the end, within the grace."""
        if self.deadline < 0:
            self.deadline = now + CLOSE_GRACE_SECS
        self._client_out()
        var drained = self.shown_rx.is_drained() and len(self.outbox) == 0
        if drained or now >= self.deadline:
            if not drained:
                debug["a console client did not take the end of its output in time", "hostkeeper_coordinator_console.stream"]()
            self._queue(encode_close_code(UInt16(self.closing.value().code), self.closing.value().cause))
            self.deadline = now + CLOSE_GRACE_SECS
            self.phase = _CLOSING
            self._write_out()

    def _close(mut self, now: Int):
        """Gives the client the close frame, within the grace."""
        self._write_out()
        if len(self.outbox) == 0 or now >= self.deadline:
            self.client.close()
            self.phase = _SETTLING

    def _settle[B: Backend, E: EnrolledHosts](mut self, mut console: Console, c: Coordinator[B], enrolled: E):
        settle(console, c, enrolled, self.attached, self.closing.value())
        self.phase = _DONE
