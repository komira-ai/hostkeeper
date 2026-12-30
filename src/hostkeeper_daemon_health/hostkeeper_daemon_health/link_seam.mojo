# =============================================================================
# link_seam.mojo -- the heartbeat loop's types the health code is written against, until the link (step H18) is ported.
# =============================================================================
#
# The ports of crates/hostkeeper-link that the health keeper, its sources, the BMC report and the serial console baseline
# take or give: `Log`, `UnixClock`, `Tick`, `Sleeper`, `ClockSleeper` (crates/hostkeeper-link/src/ports.rs), the sources the
# heartbeat reads (`HostHealthSource`, src/host_health.rs; `BmcSource`, `SerialConsoleSource`, src/ports.rs) and their
# reports (`BmcReport`, src/bmc.rs; `SerialConsoleReport`, src/serial_console.rs), and the daemon's `SystemUnixClock`
# (crates/hostkeeper-daemon/src/unix_clock.rs). Each keeps the Rust's signature, so step H18 moves it into the link's package
# and changes no caller.
#
# Deviations from the Rust:
#   * Traits are generic bounds, not trait objects: a caller names the type it holds.
#   * `StopFlag` is `hostkeeper_steps.deadman.StopFlag` (the same handle over one flag): `stop` is its `request`, `is_stopped`
#     its `is_set`.
#   * The reports' `to_json` (the heartbeat's bound counts them) is the link's, and comes with it.
#   * `SystemUnixClock` is `system_unix_clock()`, a `UnixClockOf` over the machine's wall clock in milliseconds (`WallMillis`),
#     so a test reads it over a wall clock it sets.
# =============================================================================

from clock import now_unix_ms

from hostkeeper_proto.host_health import HostHealth
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.deadman import StopFlag


trait Log(Copyable, Movable, Deinitable):
    """Where the lines of the code that is not a verb go: one line at a time."""

    def line(self, text: String):
        """Writes one line (no line end in `text`)."""
        ...


trait UnixClock(Copyable, Movable, Deinitable):
    """Unix seconds: the time a hardware record is read at, which must outlive a restart and so cannot be a monotonic
    reading."""

    def unix_secs(self) -> UInt64:
        """Seconds since the unix epoch."""
        ...


trait WallMillis(Copyable, Movable, Deinitable):
    """The wall clock read in milliseconds since the unix epoch (negative before it): the reading `UnixClockOf` turns into
    seconds."""

    def unix_ms(self) -> Int64:
        """Milliseconds since the unix epoch."""
        ...


struct MachineWallMillis(WallMillis, Copyable, Movable):
    """The machine's wall clock (komira's `clock.now_unix_ms`)."""

    def __init__(out self):
        pass

    def unix_ms(self) -> Int64:
        return now_unix_ms()


struct UnixClockOf[W: WallMillis](UnixClock, Copyable, Movable):
    """Unix seconds over a wall clock in milliseconds: the whole seconds of its reading, and 0 for a reading before the epoch."""

    var wall: Self.W
    """The wall clock read."""

    def __init__(out self, wall: Self.W):
        self.wall = wall.copy()

    def unix_secs(self) -> UInt64:
        return UInt64(max(self.wall.unix_ms(), Int64(0))) // 1000


def system_unix_clock() -> UnixClockOf[MachineWallMillis]:
    """The daemon's `SystemUnixClock`: the system's wall clock in seconds, a clock before the epoch reading as 0."""
    return UnixClockOf[MachineWallMillis](MachineWallMillis())


struct Tick(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a loop does after a wait."""

    comptime BEAT = Tick(0)
    """Go on: read again."""
    comptime STOP = Tick(1)
    """Stop the loop."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Beat` or `Stop`."""
        if self.kind == 0:
            writer.write("Beat")
        else:
            writer.write("Stop")


trait Sleeper(Copyable, Movable, Deinitable):
    """The wait between two reads."""

    def sleep(self, secs: UInt64) -> Tick:
        """Waits `secs` seconds, then says whether to go on."""
        ...


struct ClockSleeper[C: StepClock](Sleeper, Copyable, Movable):
    """The production sleeper: waits on the monotonic clock of `hostkeeper_steps`, and stops the loop when its flag is set by
    the end of the wait."""

    var _clock: Self.C
    var _stop: StopFlag

    def __init__(out self, clock: Self.C, stop: StopFlag):
        self._clock = clock.copy()
        self._stop = stop.copy()

    def sleep(self, secs: UInt64) -> Tick:
        self._clock.sleep_secs(secs)
        if self._stop.is_set():
            return Tick.STOP
        return Tick.BEAT


trait HostHealthSource(Copyable, Movable, Deinitable):
    """What the daemon holds of its host's hardware health: the health of each heartbeat, and the records the coordinator
    wrote."""

    def health(self) -> HostHealth:
        """The health of the next heartbeat; it never waits for a source."""
        ...

    def written(self, event_ids: List[String]):
        """The records the coordinator wrote to the host's log, by `event_id`: the source holds them no longer. An id it does
        not hold is passed over."""
        ...


@fieldwise_init
struct BmcReport(Copyable, Equatable, Movable, Writable):
    """The host's BMC, as the daemon read it from the BMC."""

    var ip: String
    """The BMC's IPv4 address, in dotted decimal, as the daemon read it."""
    var mac: String
    """The BMC's MAC, six pairs of lower-case hex digits split by `:`."""

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.mac == other.mac

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `BmcReport { ip: "...", mac: "..." }`."""
        writer.write('BmcReport { ip: "', self.ip, '", mac: "', self.mac, '" }')


trait BmcSource(Copyable, Movable, Deinitable):
    """The host's BMC, as the daemon read it from the BMC, read at every heartbeat."""

    def bmc(self) -> Optional[BmcReport]:
        """None from a host with no BMC it can read."""
        ...


@fieldwise_init
struct SerialConsoleReport(Copyable, Equatable, Movable, Writable):
    """The serial console baseline the daemon keeps on the host's port."""

    var port: String
    """The port the daemon config names (`ttyS1`)."""
    var state: String
    """`applied`, `reboot_pending`, `failed` or `unsupported`."""
    var detail: String
    """The step that failed, or why the host cannot take the baseline; empty otherwise."""

    def __eq__(self, other: Self) -> Bool:
        return self.port == other.port and self.state == other.state and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `SerialConsoleReport { port: "...", state: "...", detail: "..." }`."""
        writer.write(
            'SerialConsoleReport { port: "', self.port, '", state: "', self.state, '", detail: "', self.detail, '" }'
        )


trait SerialConsoleSource(Copyable, Movable, Deinitable):
    """The serial console baseline the daemon keeps on the host's port, read at every heartbeat."""

    def report(self) -> Optional[SerialConsoleReport]:
        """None from a daemon whose config names no port."""
        ...
