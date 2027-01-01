# =============================================================================
# ssh_tunnel.mojo -- the tunnels an instance holds: the registry, the relay between an operator's client and a host's sshd, the limits.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_tunnel.rs (docs/design/ssh-through-coordinator.md, sections 7, 8 and 10). The poll and
# the drain are in `ssh_tunnel_poll.mojo`.
#
# What a tunnel is allowed is settled before it exists (`ssh_access.mojo`); the book (`ssh_book.mojo`) holds the rest of the fleet's view
# of it (one tunnel per operator per host over every instance, the audit lines). Here the instance holds what only it can: the
# connection to the host, which it relays in frames of at most `MAX_FRAME` bytes. The tunnel carries bytes; it does not speak SSH.
#
# The relay moves bytes as fast as the slower side takes them. The host is read only when a place of the queue towards the client
# (`QUEUE` frames) is free, and the client is offered to only when what it sent last has been written to the host, so a client that reads
# nothing makes the host wait in its own socket and never makes the coordinator hold more than the queue. A `close` from the client
# ends its input only (the write half of the host's connection is shut down, as `ssh` does at the end of an `scp`) and the host's
# answer is still relayed until the host closes; a host that closes ends the tunnel (`host_closed`), as do the timers (`idle`,
# `max_session`), the poll (`token_revoked`, `not_permitted`, `revoked`, `instance_lost`) and the drain (`coordinator_stopping`).
# Whatever ends it, the client is sent `close{cause}` and the book is told the bytes each way, so the audit holds the cause.
#
# How a tunnel is driven (design decision 1: no threads, no async runtime): the caller feeds it the client's frames as they are decoded
# (`offer_frame`, `offer_end`, `offer_failed`, each accepted only when the relay would read the client now, else offered again later),
# takes the frames it answers (`take`), says the client is gone (`client_gone`), and steps it (`step`, `run`) with the time in unix
# seconds. One step does one thing, in the order of the Rust relay's `select!`, which is biased in this priority: the stop signal, the
# end of the session, the idle end, the client's going, the client's frame, a write to the host of what is pending, a read of the host.
# Every queue is bounded: the frames towards the client (`QUEUE` and the one that closes the tunnel), one frame offered by the client,
# one frame of at most `MAX_FRAME` bytes pending to the host, and at most `max_tunnels` tunnels.
#
# Differences from the Rust code:
# - No `spawn`: a call that opens a tunnel is a function that cannot be abandoned half way, so the row of a tunnel whose caller gave up
#   (the Rust `Recorded` guard and the tests of a caller that gives up) cannot be left behind; the failure paths give back the slot and
#   close the row themselves. The Rust `Slot` guard is a count: `reserve` takes a place, `open_and_dial` gives it back on failure and
#   `start` turns it into a registered tunnel.
# - The test events of the Rust (`Opened`, `Relaying`, `Down`, `Waiting`, `Closed`) are what a test reads of the tunnel: `take`, `waiting`,
#   `count`, `slots`, `is_live`.
# - Time is the caller's `now`, in the coordinator's monotonic seconds, where Rust reads tokio's clock: the idle end and the end
#   of the session are compared with it at each step.
# - `ConnectionHold` (the listener keeps the client's connection while the relay runs) is the h2 serve's, step H14.
# =============================================================================

from log import ArgStr, ArgU64, Field, error, info, warn

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.stream_port import POLL_WOULD_BLOCK, PollStream
from hostkeeper_proto.ssh import Close, Open, Opened as OpenedFrame, TunnelFrame

from hostkeeper_coordinator_ssh.config_ssh import SshFlags
from hostkeeper_coordinator_ssh.ssh_book import (
    Book,
    Cause,
    Closing,
    OpenRefused,
    Opened,
    Opening,
)
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer, HostConn

comptime MAX_FRAME: Int = 16 * 1024
"""The most bytes of one `data` frame, either way."""

comptime QUEUE: Int = 4
"""The frames the queue towards the client holds: the most the coordinator reads from the host ahead of a client that reads nothing."""

comptime CLOSE_GRACE: UInt64 = 5
"""How long the drain waits for the closes of the tunnels it stopped to be written in the book, in seconds."""


struct Limits(Copyable, Movable):
    """The limits of the tunnels, from the flags of `--ssh-*` (design, section 10); every time is in seconds."""

    var live_secs: UInt64
    """How recent a host's last heartbeat must be (`--ssh-live-s`)."""
    var idle_secs: UInt64
    """How long a tunnel may carry no byte either way (`--ssh-idle-s`)."""
    var max_session_secs: UInt64
    """How long a tunnel may stay open (`--ssh-max-session-s`)."""
    var dial_timeout_secs: UInt64
    """How long the connection to the host may take (`--ssh-dial-timeout-s`)."""
    var max_tunnels: Int
    """The most tunnels this instance holds (`--ssh-max-tunnels`)."""
    var per_operator: UInt64
    """The most tunnels an operator holds over every instance (`--ssh-max-tunnels-per-operator`)."""
    var poll_secs: UInt64
    """How often the poll runs (`--ssh-revoke-poll-s`)."""
    var drain_secs: UInt64
    """How long a stop waits for the tunnels to end on their own (`--ssh-drain-s`)."""
    var port: UInt16
    """The port of the host's sshd: 22, and in a test the port of a listener of its own. The one place the dial is told where to go."""

    def __init__(
        out self,
        live_secs: UInt64,
        idle_secs: UInt64,
        max_session_secs: UInt64,
        dial_timeout_secs: UInt64,
        max_tunnels: Int,
        per_operator: UInt64,
        poll_secs: UInt64,
        drain_secs: UInt64,
        port: UInt16,
    ):
        self.live_secs = live_secs
        self.idle_secs = idle_secs
        self.max_session_secs = max_session_secs
        self.dial_timeout_secs = dial_timeout_secs
        self.max_tunnels = max_tunnels
        self.per_operator = per_operator
        self.poll_secs = poll_secs
        self.drain_secs = drain_secs
        self.port = port

    @staticmethod
    def of_flags(flags: SshFlags, port: UInt16) -> Limits:
        """The limits the flags name, dialling `port`."""
        var most = flags.ssh_max_tunnels
        if most > UInt64(Int.MAX):
            most = UInt64(Int.MAX)
        return Limits(
            flags.ssh_live_s,
            flags.ssh_idle_s,
            flags.ssh_max_session_s,
            flags.ssh_dial_timeout_s,
            Int(most),
            flags.ssh_max_tunnels_per_operator,
            flags.ssh_revoke_poll_s,
            flags.ssh_drain_s,
            port,
        )


def instance_id[R: RandomSource](mut random: R) -> Optional[String]:
    """The id of an instance: 16 lowercase hex characters of `random`'s bytes, made at start. None when `random` has no bytes to give."""
    var bytes = List[UInt8](length=8, fill=0)
    if not random.fill(bytes):
        return Optional[String]()
    var digits = "0123456789abcdef"
    var text = String()
    for i in range(8):
        text += String(digits[byte = Int(bytes[i] >> 4) : Int(bytes[i] >> 4) + 1])
        text += String(digits[byte = Int(bytes[i] & 0xF) : Int(bytes[i] & 0xF) + 1])
    return Optional[String](text^)


# =============================================================================
# The frames of the stream.
# =============================================================================


def open_frame(host_id: String, cert_serial: UInt64) -> TunnelFrame:
    """The frame a client opens its stream with."""
    return TunnelFrame(
        1,
        Optional[Open](Open(host_id.copy(), cert_serial)),
        Optional[List[UInt8]](),
        Optional[Close](),
        Optional[OpenedFrame](),
    )


def data_frame(bytes: List[UInt8]) -> TunnelFrame:
    """A frame of bytes, either way."""
    return TunnelFrame(
        2, Optional[Open](), Optional[List[UInt8]](bytes.copy()), Optional[Close](), Optional[OpenedFrame]()
    )


def close_frame(cause: String) -> TunnelFrame:
    """The frame that ends a stream, and says why."""
    return TunnelFrame(
        3, Optional[Open](), Optional[List[UInt8]](), Optional[Close](Close(cause.copy())), Optional[OpenedFrame]()
    )


def opened_frame(login_user: String) -> TunnelFrame:
    """The first frame the client is answered with: the connection to the host is made, and this is the account to log in as."""
    return TunnelFrame(
        4,
        Optional[Open](),
        Optional[List[UInt8]](),
        Optional[Close](),
        Optional[OpenedFrame](OpenedFrame(login_user.copy())),
    )


# =============================================================================
# The registry.
# =============================================================================


struct NoSlot(Copyable, Equatable, Movable, Writable):
    """Why no place was given for a tunnel."""

    var draining: Bool
    """The instance is draining (else it holds `--ssh-max-tunnels` already)."""

    def __init__(out self, draining: Bool):
        self.draining = draining

    def __eq__(self, other: Self) -> Bool:
        return self.draining == other.draining

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.draining:
            writer.write("draining")
        else:
            writer.write("full")


struct Failed(Copyable, Equatable, Movable, Writable):
    """Why a tunnel was not opened and connected: the book did not record it (`refused`), or the host's sshd could not be reached and
    the book's row is closed (`error`)."""

    var dial: Bool
    var refused: OpenRefused

    def __init__(out self, dial: Bool, var refused: OpenRefused):
        self.dial = dial
        self.refused = refused^

    @staticmethod
    def of_open(var refused: OpenRefused) -> Failed:
        return Failed(False, refused^)

    @staticmethod
    def of_dial() -> Failed:
        return Failed(True, OpenRefused(OpenRefused.BAD_SERIAL, String()))

    def __eq__(self, other: Self) -> Bool:
        return self.dial == other.dial and (self.dial or self.refused == other.refused)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.dial:
            writer.write("the host could not be reached")
        else:
            writer.write(self.refused)


struct Dialed(Movable):
    """A tunnel recorded in the book and connected to its host, holding the slot it takes until it is started."""

    var opened: Opened
    var host: Optional[HostConn]

    def __init__(out self, var opened: Opened, var host: HostConn):
        self.opened = opened^
        self.host = Optional[HostConn](host^)


struct Tunnel(Movable):
    """A tunnel of this instance: who holds it, the way to stop it, and the relay: the connection to the host, what the client sent and
    what it is to be sent."""

    var id: UInt64
    var operator: String
    var host_id: String
    var credential: Credential
    var stop: Optional[Cause]
    """Set by the poll and the drain; the first cause stands."""
    var live: Bool
    """Registered: it counts against `max_tunnels` and the poll holds it, until the relay ended and the book was told."""
    var host: HostConn
    var session_end: UInt64
    var idle_end: UInt64
    var queue: List[TunnelFrame]
    """The frames towards the client: at most `QUEUE`."""
    var last: Optional[TunnelFrame]
    """The frame that ends the stream (`close{cause}`): taken after the frames in `out`."""
    var inbound_kind: UInt8
    """What the client offered and the relay did not read yet: `NOTHING`, `FRAME`, `END` or `FAILED`."""
    var inbound: Optional[TunnelFrame]
    var client_open: Bool
    """Until the client's `close`: after it the client is not read, only the host is."""
    var client_gone: Bool
    """The client closed the stream it reads the answers from."""
    var pending: List[UInt8]
    """What the client sent and is not written to the host yet, and how much of it is."""
    var written: Int
    var up: UInt64
    var down: UInt64
    var waiting: Bool
    """The host was not read at the last step because the queue towards the client was full."""
    var ended: Optional[Cause]
    """Why the relay ended, once it did."""

    comptime NOTHING: UInt8 = 0
    comptime FRAME: UInt8 = 1
    comptime END: UInt8 = 2
    comptime FAILED: UInt8 = 3

    def __init__(
        out self,
        id: UInt64,
        var operator: String,
        var host_id: String,
        var credential: Credential,
        var host: HostConn,
        session_end: UInt64,
        idle_end: UInt64,
    ):
        self.id = id
        self.operator = operator^
        self.host_id = host_id^
        self.credential = credential^
        self.stop = Optional[Cause]()
        self.live = True
        self.host = host^
        self.session_end = session_end
        self.idle_end = idle_end
        self.queue = List[TunnelFrame]()
        self.last = Optional[TunnelFrame]()
        self.inbound_kind = Tunnel.NOTHING
        self.inbound = Optional[TunnelFrame]()
        self.client_open = True
        self.client_gone = False
        self.pending = List[UInt8]()
        self.written = 0
        self.up = 0
        self.down = 0
        self.waiting = False
        self.ended = Optional[Cause]()

    def accepts(self) -> Bool:
        """Whether the relay would read the client now."""
        return not self.ended and self.client_open and len(self.pending) == 0 and self.inbound_kind == Tunnel.NOTHING

    def end(mut self, cause: Cause):
        self.ended = Optional[Cause](cause)

    def step(mut self, now: UInt64, idle_secs: UInt64) -> Bool:
        """Does the one thing the relay does next; whether it did something. Called for a relay that has not ended."""
        if self.stop:
            var why = self.stop.value()
            self.end(why)
            return True
        if now >= self.session_end:
            self.end(Cause.MAX_SESSION)
            return True
        if now >= self.idle_end:
            self.end(Cause.IDLE)
            return True
        if self.client_gone:
            self.end(Cause.ERROR)
            return True
        if self.client_open and len(self.pending) == 0 and self.inbound_kind != Tunnel.NOTHING:
            return self._read_client()
        if self.written < len(self.pending):
            try:
                var put = self.host.try_write(Span(self.pending)[self.written :])
                if put > 0:
                    self.written += put
                    self.up += UInt64(put)
                    self.idle_end = now + idle_secs
                    if self.written == len(self.pending):
                        self.pending = List[UInt8]()
                        self.written = 0
                    return True
            except:
                self.end(Cause.ERROR)
                return True
        return self._read_host(now, idle_secs)

    def _read_client(mut self) -> Bool:
        var kind = self.inbound_kind
        self.inbound_kind = Tunnel.NOTHING
        if kind == Tunnel.END:
            self.end(Cause.EOF)
            return True
        if kind == Tunnel.FAILED or not self.inbound:
            self.end(Cause.ERROR)
            return True
        var frame = self.inbound.take()
        if frame._oneof0_case == 2 and len(frame.data.value()) <= MAX_FRAME:
            self.pending = frame.data.take()
            self.written = 0
        elif frame._oneof0_case == 3:
            self.client_open = False
            self.host.shutdown_write()
        else:
            # A frame the client has no right to send: a second `open`, an `opened`, no frame at all, or more than a frame's bytes.
            self.end(Cause.ERROR)
        return True

    def _read_host(mut self, now: UInt64, idle_secs: UInt64) -> Bool:
        if len(self.queue) >= QUEUE:
            self.waiting = True
            return False
        self.waiting = False
        var bytes = List[UInt8]()
        try:
            var got = self.host.try_read(bytes, MAX_FRAME)
            if got == POLL_WOULD_BLOCK:
                return False
            if got == 0:
                self.end(Cause.HOST_CLOSED)
                return True
        except:
            self.end(Cause.ERROR)
            return True
        self.down += UInt64(len(bytes))
        self.idle_end = now + idle_secs
        self.queue.append(data_frame(bytes))
        return True


struct Tunnels(Movable):
    """The tunnels of one coordinator instance: the registry, the book, the limits and the dialer."""

    var book: AnyBook
    var instance: String
    var limits: Limits
    var dialer: Dialer
    var list: List[Tunnel]
    """The tunnels started and not yet taken to their end by the client: the live ones (registered) and those that ended, whose last
    frames are still to be taken."""
    var pending: Int
    """Places taken by a tunnel that is being opened and is not registered yet."""
    var recorded: List[UInt64]
    """The ids of the rows the book holds for tunnels that are not registered yet: from the book's `open` until `start` or the close of
    the row. The poll refreshes them."""
    var draining: Bool
    """Set by the drain: no tunnel is opened any more."""
    var stopping: Bool
    """Set when the drain gave up waiting: a tunnel that registers now is stopped at once."""
    var drain_deadline: UInt64
    var grace_deadline: UInt64
    var drain_phase: Int
    var next_poll: UInt64

    def __init__(out self, var book: AnyBook, var instance: String, var limits: Limits, var dialer: Dialer):
        self.book = book^
        self.instance = instance^
        self.limits = limits^
        self.dialer = dialer^
        self.list = List[Tunnel]()
        self.pending = 0
        self.recorded = List[UInt64]()
        self.draining = False
        self.stopping = False
        self.drain_deadline = 0
        self.grace_deadline = 0
        self.drain_phase = 0
        self.next_poll = 0

    # ---- the registry ----

    def find(self, id: UInt64) -> Int:
        for i in range(len(self.list)):
            if self.list[i].id == id:
                return i
        return -1

    def count(self) -> Int:
        """How many tunnels are registered."""
        var live = 0
        for i in range(len(self.list)):
            if self.list[i].live:
                live += 1
        return live

    def slots(self) -> Int:
        """How many places are taken by tunnels being opened."""
        return self.pending

    def is_live(self, id: UInt64) -> Bool:
        """Whether the tunnel is registered."""
        var at = self.find(id)
        return at >= 0 and self.list[at].live

    def idle(self) -> Bool:
        """Whether the registry has no tunnel and no place taken."""
        return self.count() == 0 and self.pending == 0

    def reserve(mut self) raises NoSlot:
        """Takes a place for one tunnel to be opened. Raises `NoSlot` once the drain began, and at `max_tunnels`."""
        if self.draining:
            raise NoSlot(True)
        if self.count() + self.pending >= self.limits.max_tunnels:
            raise NoSlot(False)
        self.pending += 1

    def release(mut self):
        """Gives back a place taken by `reserve` that no tunnel will use."""
        self.pending -= 1

    def stop(mut self, id: UInt64, cause: Cause):
        """Stops tunnel `id` with `cause`, if it is held and not stopped already: the first cause stands."""
        var at = self.find(id)
        if at >= 0 and self.list[at].live and not self.list[at].stop:
            self.list[at].stop = Optional[Cause](cause)

    def _unrecord(mut self, id: UInt64):
        for i in range(len(self.recorded)):
            if self.recorded[i] == id:
                _ = self.recorded.pop(i)
                return

    # ---- opening ----

    def dial(self, address: String) -> Optional[HostConn]:
        """The connection to `address` (an IP address) at the sshd's port, within `dial_timeout`."""
        return self.dialer.dial(address, self.limits.port, self.limits.dial_timeout_secs * 1000)

    def open_and_dial(mut self, opening: Opening) raises Failed -> Dialed:
        """Records the tunnel in the book and connects to the host it names. The place `reserve` took stays taken until `start`; it is
        given back when this fails.

        Raises `Failed`: the book refused (its row is not there) or the host could not be reached (the row is closed as `error`)."""
        var opened: Opened
        try:
            opened = self.book.open(opening)
        except refused:
            self.pending -= 1
            raise Failed.of_open(refused.copy())
        self.recorded.append(opened.id)
        var host = self.dial(opened.address)
        if not host:
            try:
                self.book.close(Closing(opened.id, Cause.ERROR, 0, 0))
            except why:
                error["the close of an unused tunnel was not written", "hostkeeper_coordinator_ssh"](
                    Field("why", ArgStr(String(why)))
                )
            # Closed or not: a row left is no longer refreshed, and the poll's reaper takes it.
            self._unrecord(opened.id)
            self.pending -= 1
            raise Failed.of_dial()
        return Dialed(opened^, host.take())

    def start(
        mut self,
        id: UInt64,
        var host: HostConn,
        operator: String,
        host_id: String,
        var credential: Credential,
        login_user: String,
        now: UInt64,
    ) -> UInt64:
        """Registers the tunnel `dialed` in the place `reserve` took for `operator`, `host_id` and the credential the poll holds the
        tunnel to, queues its `opened` frame and makes its relay ready to be stepped. Gives its id."""
        self.pending -= 1
        self._unrecord(id)
        var tunnel = Tunnel(
            id,
            operator.copy(),
            host_id.copy(),
            credential^,
            host^,
            now + self.limits.max_session_secs,
            now + self.limits.idle_secs,
        )
        tunnel.queue.append(opened_frame(login_user))
        if self.stopping:
            tunnel.stop = Optional[Cause](Cause.COORDINATOR_STOPPING)
        self.list.append(tunnel^)
        return id

    # ---- the client's side ----

    def offer_frame(mut self, id: UInt64, var frame: TunnelFrame) -> Bool:
        """Offers the frame the client sent: taken (true) when the relay would read the client now, else to be offered again later."""
        var at = self.find(id)
        if at < 0 or not self.list[at].accepts():
            return False
        self.list[at].inbound = Optional[TunnelFrame](frame^)
        self.list[at].inbound_kind = Tunnel.FRAME
        return True

    def offer_end(mut self, id: UInt64) -> Bool:
        """Offers the end of the client's stream (it ended without a `close`): the tunnel ends `eof`."""
        var at = self.find(id)
        if at < 0 or not self.list[at].accepts():
            return False
        self.list[at].inbound_kind = Tunnel.END
        return True

    def offer_failed(mut self, id: UInt64) -> Bool:
        """Offers a failure of the client's stream: the tunnel ends `error`."""
        var at = self.find(id)
        if at < 0 or not self.list[at].accepts():
            return False
        self.list[at].inbound_kind = Tunnel.FAILED
        return True

    def client_gone(mut self, id: UInt64):
        """Says the client closed the stream it reads the answers from: the tunnel ends `error`."""
        var at = self.find(id)
        if at >= 0:
            self.list[at].client_gone = True

    def take(mut self, id: UInt64) -> Optional[TunnelFrame]:
        """The next frame towards the client, if there is one: the queue first, then the frame that ends the stream. A tunnel that
        ended and whose frames are all taken is forgotten."""
        var at = self.find(id)
        if at < 0:
            return Optional[TunnelFrame]()
        var frame = Optional[TunnelFrame]()
        if len(self.list[at].queue) > 0:
            frame = Optional[TunnelFrame](self.list[at].queue.pop(0))
        elif self.list[at].last:
            frame = self.list[at].last.take()
        if not self.list[at].live and len(self.list[at].queue) == 0 and not self.list[at].last:
            _ = self.list.pop(at)
        return frame^

    def waiting(self, id: UInt64) -> Bool:
        """Whether the host was not read at the tunnel's last step because the queue towards the client was full."""
        var at = self.find(id)
        return at >= 0 and self.list[at].waiting

    def ended(self, id: UInt64) -> Optional[Cause]:
        """Why the tunnel ended, once its relay did."""
        var at = self.find(id)
        if at < 0:
            return Optional[Cause]()
        return self.list[at].ended.copy()

    def bytes_up(self, id: UInt64) -> UInt64:
        """The bytes written to the host so far."""
        var at = self.find(id)
        if at < 0:
            return 0
        return self.list[at].up

    def bytes_down(self, id: UInt64) -> UInt64:
        """The bytes read from the host so far."""
        var at = self.find(id)
        if at < 0:
            return 0
        return self.list[at].down

    # ---- the relay ----

    def step_one(mut self, at: Int, now: UInt64) -> Bool:
        """Steps the relay of the tunnel at `at` of the list; when it ended, writes its close in the book, takes it out of the registry
        and queues the frame that tells the client why. Whether it did something."""
        if not self.list[at].live:
            return False
        var did = self.list[at].step(now, self.limits.idle_secs)
        if self.list[at].ended:
            self._finish(at)
            return True
        return did

    def _finish(mut self, at: Int):
        var cause = self.list[at].ended.value()
        var id = self.list[at].id
        # The host's connection and the client's stream are over; the rest is the audit.
        self.list[at].host.close()
        info["a tunnel ended", "hostkeeper_coordinator_ssh"](
            Field("id", ArgU64(id)),
            Field("cause", ArgStr(cause.as_str())),
            Field("up", ArgU64(self.list[at].up)),
            Field("down", ArgU64(self.list[at].down)),
        )
        # The book first: the audit is what must not be lost. A tunnel whose row another instance closed has its line already.
        if cause != Cause.INSTANCE_LOST:
            try:
                self.book.close(Closing(id, cause, self.list[at].up, self.list[at].down))
            except why:
                error["the close of a tunnel was not written", "hostkeeper_coordinator_ssh"](
                    Field("why", ArgStr(String(why))), Field("id", ArgU64(id))
                )
        self.list[at].live = False
        self.list[at].last = Optional[TunnelFrame](close_frame(cause.as_str()))

    def step(mut self, id: UInt64, now: UInt64) -> Bool:
        """Steps the tunnel `id` once; whether it did something."""
        var at = self.find(id)
        if at < 0:
            return False
        return self.step_one(at, now)

    def run(mut self, now: UInt64, budget: Int) -> Int:
        """Steps every tunnel, round after round, until none does anything or `budget` steps were done; how many did something."""
        var done = 0
        while done < budget:
            var moved = 0
            for at in range(len(self.list)):
                if done >= budget:
                    break
                if self.step_one(at, now):
                    done += 1
                    moved += 1
            if moved == 0:
                break
        return done
