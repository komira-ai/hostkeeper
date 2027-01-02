"""`Console/Probe` (`probe.rs` of the Rust module): opens a serial console, reads what the host says for a window, and answers what it
found. The handler is in two halves, since nothing here waits: `probe_begin` checks the call, opens the session and attaches it
inside the coordinator; the lane steps the `ProbeRun` it answers until `step` says it is over, and `ProbeRun.response` is the
answer (or the refusal). The probe types nothing: the client of its stream is the coordinator's own and is gone as soon as the read
is done. The clock is the coordinator's, in seconds, so a quiet or wait time is counted to the second."""

from log import error

from hostkeeper_console.bridge import Bridge, Ended, Pipe
from hostkeeper_console.channel import RECV_OK, Receiver, Sender, channel
from hostkeeper_console.close import Close
from hostkeeper_console.operators import Need
from hostkeeper_console.session import Kind
from hostkeeper_proto.console import (
    ConsoleProbeFinding,
    ConsoleProbeEnd,
    ConsoleRefusal,
    ProbeConsoleRequest,
    ProbeConsoleResponse,
)

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_fleet.caller import Caller, Operator
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_console.attach import Attached, console_attach
from hostkeeper_coordinator_console.classify import Reading, Seen
from hostkeeper_coordinator_console.console import Console, ConsoleRefused, console_operator, refused
from hostkeeper_coordinator_console.sessions import coordinator_by
from hostkeeper_coordinator_console.device import DeviceRun, reach
from hostkeeper_coordinator_console.sessions import end_unattached, now_ns, open_session
from hostkeeper_coordinator_console.stream import Closing, closing_after, closing_for_stop, settle

comptime MAX_WAIT_SECS: Int = 900
"""The longest a probe may wait."""
comptime DEFAULT_MAX_BYTES: Int = 64 * 1024
"""The bytes a probe reads when its request names no count."""
comptime MOST_BYTES: Int = 1024 * 1024
"""The most bytes a probe may ask for."""

comptime _REACHING: Int = 0
comptime _READING: Int = 1
comptime _SETTLING: Int = 2
comptime _DONE: Int = 3


struct Window(Copyable, Movable):
    """What a probe reads: how long it waits in all, how long a silence ends it (seconds), and at how many bytes it stops."""

    var wait: Int
    var quiet: Int
    var max_bytes: Int

    def __init__(out self, wait: Int, quiet: Int, max_bytes: Int):
        self.wait = wait
        self.quiet = quiet
        self.max_bytes = max_bytes

    @staticmethod
    def of(request: ProbeConsoleRequest, quiet: Int) raises ConsoleRefused -> Self:
        """The window of a request: a wait of 1 to `MAX_WAIT_SECS` seconds and at most `MOST_BYTES` bytes are valid; a quiet of 0
        is `quiet` and a count of 0 is `DEFAULT_MAX_BYTES`."""
        var wait = Int(request.wait_secs)
        var count = Int(request.max_bytes)
        if wait < 1 or wait > MAX_WAIT_SECS or count > MOST_BYTES:
            raise refused(ConsoleRefusal.CONSOLE_REFUSAL_INVALID_REQUEST)
        var silence = Int(request.quiet_secs) if request.quiet_secs != 0 else quiet
        return Self(wait, silence, count if count != 0 else DEFAULT_MAX_BYTES)


def device_failure(cause: String) -> Optional[Close]:
    """The close a stream's cause names when it is a failure of the device (the ones a probe refuses with when it read nothing)."""
    for close in Close.all():
        if close.token() == cause:
            if (
                close == Close.DEVICE_UNREACHABLE
                or close == Close.BMC_SOL_BUSY
                or close == Close.BMC_BUSY
                or close == Close.BMC_AUTH_FAILED
                or close == Close.ADDRESS_MISMATCH
                or close == Close.BMC_FAILED
            ):
                return Optional[Close](close)
            return Optional[Close]()
    return Optional[Close]()


def unreached(close: Close) -> ConsoleRefused:
    """The refusal a close that kept the probe from reading is answered with."""
    if close == Close.BMC_SOL_BUSY:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_SOL_BUSY)
    if close == Close.BMC_BUSY:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_BUSY)
    if close == Close.BMC_AUTH_FAILED:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_AUTH_FAILED)
    if close == Close.ADDRESS_MISMATCH:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_ADDRESS_MISMATCH)
    if close == Close.BMC_FAILED:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_BMC_FAILED)
    if close == Close.TOKEN_REVOKED:
        return refused(ConsoleRefusal.CONSOLE_REFUSAL_NO_CONSOLE_ACCESS)
    return refused(ConsoleRefusal.CONSOLE_REFUSAL_DEVICE_UNREACHABLE)


struct ProbeRun(Movable):
    """One probe: the session it opened and attached, the window it reads, and where the read is."""

    var attached: Attached
    var window: Window
    var phase: Int
    var run: Optional[DeviceRun]
    var bridge: Optional[Bridge]
    var typed: Sender
    var typed_rx: Receiver
    var shown_tx: Sender
    var shown_rx: Receiver
    var reading: Reading
    var ended: Int
    var quiet_at: Int
    var wait_at: Int
    var unreached: Optional[Close]
    var closing: Optional[Closing]
    var seen: Optional[Seen]

    def __init__(out self, var attached: Attached, var window: Window):
        self.attached = attached^
        self.window = window^
        self.phase = _REACHING
        self.run = Optional[DeviceRun]()
        self.bridge = Optional[Bridge]()
        var typed = channel(1)
        var shown = channel(1)
        self.typed = typed[0].copy()
        self.typed_rx = typed[1].copy()
        self.shown_tx = shown[0].copy()
        self.shown_rx = shown[1].copy()
        self.reading = Reading()
        self.ended = ConsoleProbeEnd.CONSOLE_PROBE_END_STREAM_ENDED
        self.quiet_at = 0
        self.wait_at = 0
        self.unreached = Optional[Close]()
        self.closing = Optional[Closing]()
        self.seen = Optional[Seen]()

    def is_done(self) -> Bool:
        return self.phase == _DONE

    def step[B: Backend, E: EnrolledHosts](mut self, mut console: Console, c: Coordinator[B], enrolled: E) -> Bool:
        """Moves the probe on as far as it can now; answers whether it is over (its line written, its session gone)."""
        if self.phase == _REACHING:
            self._reach(console, c, enrolled)
        if self.phase == _READING:
            self._read(c.core.now())
        if self.phase == _SETTLING:
            settle(console, c, enrolled, self.attached, self.closing.value())
            self.phase = _DONE
        return self.phase == _DONE

    def _reach[B: Backend, E: EnrolledHosts](mut self, mut console: Console, c: Coordinator[B], enrolled: E):
        try:
            var reached = reach(console, c, enrolled, self.attached.session)
            var client = Pipe(self.typed_rx.copy(), self.shown_tx.copy())
            self.bridge = Optional[Bridge](Bridge(Kind.SERIAL, client, reached.pipe.copy(), self.attached.moved))
            self.run = Optional[DeviceRun](reached.take_run())
            var now = c.core.now()
            self.wait_at = now + self.window.wait
            self.quiet_at = now + self.window.quiet
            self.phase = _READING
        except close:
            self.unreached = Optional[Close](close)
            self.closing = Optional[Closing](Closing.of(close, coordinator_by()))
            self.phase = _SETTLING

    def _read(mut self, now: Int):
        var stop = self.attached.stop[].stop.copy()
        if stop:
            var closing = closing_for_stop(self.run.value(), Closing.of(stop.value().close, stop.value().by))
            self._end(closing^, ConsoleProbeEnd.CONSOLE_PROBE_END_STREAM_ENDED)
            return
        self.run.value().step()
        var ended = self.bridge.value().step()
        var bytes = List[UInt8]()
        while self.shown_rx.try_recv(bytes) == RECV_OK:
            var room = max(self.window.max_bytes - Int(self.reading.bytes()), 0)
            var take = min(room, len(bytes))
            self.reading.take(Span(bytes)[:take])
            self.quiet_at = now + self.window.quiet
            bytes = List[UInt8]()
            if Int(self.reading.bytes()) >= self.window.max_bytes:
                self._leave(ConsoleProbeEnd.CONSOLE_PROBE_END_MAX_BYTES)
                return
        if ended:
            var closing = closing_after(self.attached, self.run.value(), ended.value(), 0, String())
            self._end(closing^, ConsoleProbeEnd.CONSOLE_PROBE_END_STREAM_ENDED)
        elif now >= self.quiet_at:
            self._leave(ConsoleProbeEnd.CONSOLE_PROBE_END_QUIET)
        elif now >= self.wait_at:
            self._leave(ConsoleProbeEnd.CONSOLE_PROBE_END_WAIT)

    def _leave(mut self, end: Int):
        """The read is done: the probe's client is gone, which ends the bridge as a client that left, and the device's end is
        stopped."""
        self.typed.close()
        self.shown_rx.close()
        var ended = self.bridge.value().step()
        var how = ended.value() if ended else Ended.BROWSER
        var closing = closing_after(self.attached, self.run.value(), how, 0, String())
        self._end(closing^, end)

    def _end(mut self, var closing: Closing, end: Int):
        self.ended = end
        self.closing = Optional[Closing](closing^)
        self.seen = Optional[Seen](self.reading.finish())
        self.bridge = Optional[Bridge]()
        self.run = Optional[DeviceRun]()
        self.phase = _SETTLING

    def response(mut self) raises ConsoleRefused -> ProbeConsoleResponse:
        """The answer of a probe that is over: what it found, or the refusal when the device was not reached or failed before a
        byte came."""
        if self.unreached:
            raise unreached(self.unreached.value())
        var seen = self.seen.value().copy() if self.seen else Seen(List[ConsoleProbeFinding](), False, UInt64(0))
        var cause = self.closing.value().cause
        var failure = device_failure(cause)
        if failure and seen.bytes == 0:
            raise unreached(failure.value())
        return ProbeConsoleResponse(seen.findings.copy(), seen.from_boot, seen.bytes, ConsoleProbeEnd(self.ended), cause)


def probe_begin[
    B: Backend, E: EnrolledHosts, R: RandomSource
](
    mut console: Console, c: Coordinator[B], enrolled: E, mut random: R, caller: Caller, request: ProbeConsoleRequest
) raises ConsoleRefused -> ProbeRun:
    """`Console/Probe`, its first half: who may, the window, the session of the host's serial console (opened and audited as an
    open is) and its attach inside the coordinator. The lane steps the answer until it is over."""
    _ = console_operator(console, caller, Need.CONSOLE)
    var window = Window.of(request, console.quiet_secs)
    var opened = open_session(console, c, enrolled, random, caller, request.host_id, request.reason, True)
    var operator: Operator
    try:
        operator = caller.operator()
    except:
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
    try:
        var attached = console_attach(console, c, opened.id, operator.name(), Credential.of_bearer(operator), Optional[String]())
        return ProbeRun(attached^, window^)
    except why:
        error["a probe's session could not be attached", "hostkeeper_coordinator_console.probe"]()
        end_unattached(console, c, now_ns(c))
        raise refused(ConsoleRefusal.CONSOLE_REFUSAL_STORE_FAILED)
