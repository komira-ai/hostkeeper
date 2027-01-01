# =============================================================================
# hardware_sources.mojo -- the daemon's readers of its host's hardware, each on a worker of its own.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/hardware_sources.rs (docs/design/host-health-alerts.md sections 3.1, 4.1, 4.2 and
# 4.5): each source is a `HardwareSource` (`hardware_source`), run on a worker of its own so that a read that hangs stops that
# source only, and read again every `HardwareSource.every_secs`.
#
# **One read** (`poll`): the source is given the high-water mark it kept last (`HealthKeeper.mark`: its own words, none before
# its first read on this host) and the second it reads at, and answers a `SourceRead`: whether it could read (`ok`,
# `unsupported`, `unreadable` with a reason), its records, and its new mark. The keeper holds the records and the mark, written
# to the state file together, and reports the state in every heartbeat's `HostHealth.sources` (`HealthKeeper.read()`). A source
# that cannot read at all keeps its mark.
#
# **The worker** (`run`): one read, then a wait of the source's period on the daemon's clock, until the sleeper says stop.
# `start_source` gives a source its worker; `at_host` starts the sources of a host of a kind, and `start_host` does so for the
# daemon, when it keeps a health state, each worker waiting on the daemon's clock until its stop flag is set. On Linux (systemd
# and OpenRC) the sources are SMART through `smartctl` (`smart`), the hwmon temperatures (`hwmon`), rasdaemon's database
# (`rasdaemon`), the kernel's log and files (`kernel_sources`) and the BMC's event log through the IPMI device (`sel_source`);
# `for_host` gives them as `HostSources`, the closed set, each of its own type. On a Mac the sources are its panic reports with its
# unexpected restarts, its capacity, its internal disk's SMART verdict and its thermal pressure (`mac_health.for_host`, `MacSources`),
# started by `start_mac_sources`.
#
# Deviations from the Rust:
#   * Mojo has no boxed trait objects: every function is generic over the source, the keeper's log and probe, the clock, the
#     sleeper and the dispatch, and `for_host` gives `HostSources`, a struct of the six concrete sources (an `Optional`: none on
#     a Mac), where the Rust gives a `Vec<Box<dyn HardwareSource>>`. The Rust `start` over that list is `start_source`, one
#     source at a time (a source is movable only, so none is held in a `List`); `start_sources` starts the six of `HostSources`.
#   * The sleeper of each worker is a copy of the one given (`Sleeper` is `Copyable`), where the Rust takes a function that makes
#     one: a `ClockSleeper`'s copies share the clock and the stop flag.
#   * `Dispatch` (hostkeeper-link's, which comes with step H18) is here: `Dispatch.start` runs a `ThreadBody` under a thread name
#     (at most 15 bytes: `hk-` and the first 12 of the source's token). `ThreadDispatch` starts it as a komira `NamedThread`,
#     detached; a thread that cannot start is a line in its log, never a panic (the Rust `thread::spawn` has no such case). The
#     tests' dispatches (`testing_hardware_sources`) count the starts or run each body in place, so no test races a real thread.
#   * A Mac's four sources are `mac_health.for_host`'s `MacSources` (one struct of four concrete sources, as `HostSources` is for Linux),
#     started by `start_mac_sources` in the order of `MacSources.names`; the thread names are `hk-panic`, `hk-system_profi` (the token
#     `system_profiler` cut to 12 bytes), `hk-diskutil` and `hk-thermal`.
#   * `KernelBoot.of(keeper)` is `kernel_sources`'.
# =============================================================================

from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_steps._sys import join
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.deadman import StopFlag

from hostkeeper_daemon_health.hardware_source import HardwareSource, PROC_STAT, SourceRead
from hostkeeper_daemon_health.health_bounds import cut
from hostkeeper_daemon_health.host_health import HealthKeeper
from hostkeeper_daemon_health.hwmon import HwmonSource
from hostkeeper_daemon_health.ipmi import IPMI_DEVICE
from hostkeeper_daemon_health.ipmi_device import DevIpmi
from hostkeeper_daemon_health.kernel_sources import KernelBoot, KernelFiles, KernelLog, files_at_root, log_at_root
from hostkeeper_daemon_health.kernel_journal import Journalctl
from hostkeeper_daemon_health.kernel_kmsg import DevKmsg
from hostkeeper_daemon_health.link_seam import ClockSleeper, Log, Sleeper, Tick, UnixClock
from hostkeeper_daemon_health.mac_health import MacSources, for_host as mac_for_host
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.rasdaemon import RasdaemonSource
from hostkeeper_daemon_health.sel_source import SelReader
from hostkeeper_daemon_health.shutdown_probe import ShutdownProbe
from hostkeeper_daemon_health.smart import SMARTCTL, SmartSource

comptime THREAD_PREFIX = "hk-"
"""The start of every worker's thread name."""

comptime THREAD_TOKEN_MAX = 12
"""How much of a source's token a thread name keeps: a thread name is at most 15 bytes."""


def poll[
    S: HardwareSource, L: Log, P: ShutdownProbe, C: UnixClock
](mut source: S, keeper: HealthKeeper[L, P], clock: C) -> Int:
    """One read of `source` at the second `clock` gives, handed to `keeper`; how many records it holds now that it did not
    before."""
    var now = clock.unix_secs()
    var mark = keeper.mark(source.name())
    var read = source.read(mark, now)
    return keeper.read(source.name(), read^, now)


def run[
    S: HardwareSource, L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper
](mut source: S, keeper: HealthKeeper[L, P], clock: C, sleeper: Z):
    """The worker of `source`: a read (`poll`), then a wait of its period on `sleeper`, until the sleeper says stop."""
    _work(source, keeper, clock, sleeper)


def _work[
    S: HardwareSource, L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper
](mut source: S, keeper: HealthKeeper[L, P], clock: C, sleeper: Z):
    while True:
        _ = poll(source, keeper, clock)
        if sleeper.sleep(source.every_secs()) == Tick.STOP:
            return


trait Dispatch(Copyable, Movable):
    """Where a worker runs: each body is started once, under a thread name."""

    def start[B: ThreadBody](self, name: String, var body: B):
        """Starts `body` under `name`."""
        ...


struct ThreadDispatch[L: Log](Dispatch, Copyable, Movable):
    """The production dispatch: each body on a komira `NamedThread` of its own, detached."""

    var log: Self.L
    """Where the line of a thread that could not start goes."""

    def __init__(out self, var log: Self.L):
        self.log = log^

    def start[B: ThreadBody](self, name: String, var body: B):
        try:
            var thread = NamedThread[B](name, body^)
            # Detached: komira's `NamedThread.__del__` (async_rt/runtime/named_thread.mojo) detaches a thread not joined and
            # does not wait for it; the worker ends when its sleeper says stop.
            _ = thread^
        except error:
            self.log.line("the hardware worker " + name + " could not start: " + String(error))


struct _Worker[S: HardwareSource, L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper](ThreadBody, Movable):
    """The body of a worker thread: the source, and what it reads through."""

    var source: Self.S
    var keeper: HealthKeeper[Self.L, Self.P]
    var clock: Self.C
    var sleeper: Self.Z

    def __init__(
        out self, var source: Self.S, var keeper: HealthKeeper[Self.L, Self.P], var clock: Self.C, var sleeper: Self.Z
    ):
        self.source = source^
        self.keeper = keeper^
        self.clock = clock^
        self.sleeper = sleeper^

    def run(mut self) raises:
        _work(self.source, self.keeper, self.clock, self.sleeper)


def thread_name(token: String) -> String:
    """The thread name of the worker of the source `token`."""
    return String(THREAD_PREFIX) + cut(token, THREAD_TOKEN_MAX)


def start_source[
    S: HardwareSource, L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper, D: Dispatch
](var source: S, keeper: HealthKeeper[L, P], clock: C, sleeper: Z, dispatch: D):
    """Starts the worker (`run`) of `source` on `dispatch`, waiting on a copy of `sleeper`."""
    var name = thread_name(source.name())
    dispatch.start(name, _Worker[S, L, P, C, Z](source^, keeper.copy(), clock.copy(), sleeper.copy()))


struct HostSources(Movable):
    """The sources of a Linux host: the closed set `for_host` gives, in the order they are started. Each is held until
    `start_sources` takes it to its worker."""

    var smart: Optional[SmartSource[ProcessRunner]]
    """SMART through `smartctl`."""
    var hwmon: Optional[HwmonSource]
    """The hwmon temperatures."""
    var rasdaemon: Optional[RasdaemonSource]
    """Rasdaemon's database."""
    var journal: Optional[KernelLog[DevKmsg, Journalctl[ProcessRunner]]]
    """The kernel's log."""
    var sysfs: Optional[KernelFiles]
    """The kernel's files."""
    var sel: Optional[SelReader[DevIpmi]]
    """The BMC's event log."""

    def __init__(
        out self,
        var smart: SmartSource[ProcessRunner],
        var hwmon: HwmonSource,
        var rasdaemon: RasdaemonSource,
        var journal: KernelLog[DevKmsg, Journalctl[ProcessRunner]],
        var sysfs: KernelFiles,
        var sel: SelReader[DevIpmi],
    ):
        self.smart = Optional[SmartSource[ProcessRunner]](smart^)
        self.hwmon = Optional[HwmonSource](hwmon^)
        self.rasdaemon = Optional[RasdaemonSource](rasdaemon^)
        self.journal = Optional[KernelLog[DevKmsg, Journalctl[ProcessRunner]]](journal^)
        self.sysfs = Optional[KernelFiles](sysfs^)
        self.sel = Optional[SelReader[DevIpmi]](sel^)

    def names(self) -> List[String]:
        """The tokens of the sources not yet started, in the order they are started."""
        var out = List[String]()
        if self.smart:
            out.append(self.smart.value().name())
        if self.hwmon:
            out.append(self.hwmon.value().name())
        if self.rasdaemon:
            out.append(self.rasdaemon.value().name())
        if self.journal:
            out.append(self.journal.value().name())
        if self.sysfs:
            out.append(self.sysfs.value().name())
        if self.sel:
            out.append(self.sel.value().name())
        return out^


def for_host(kind: PlatformKind, root: String, smartctl: String, boot: KernelBoot) -> Optional[HostSources]:
    """The sources of a host of `kind` whose root is `root`, in the boot `boot`: on Linux SMART, through the `smartctl` at
    `smartctl` (absent: `unsupported`), the hwmon temperatures, rasdaemon's database, the kernel's log and files (`kernel_sources`),
    and the BMC's event log through the IPMI device under `root` (absent: `unsupported`), in the boot whose start `root`'s
    `PROC_STAT` gives at its first read; none on a Mac. Nothing is read or made."""
    if kind == PlatformKind.MACOS:
        return Optional[HostSources]()
    var device = join(root, String(String(IPMI_DEVICE)[byte=1:]))
    return Optional[HostSources](
        HostSources(
            SmartSource(root, smartctl, ProcessRunner(MAX_STDOUT)),
            HwmonSource(root),
            RasdaemonSource(root),
            log_at_root(root, boot),
            files_at_root(root, boot),
            SelReader(DevIpmi(device), join(root, PROC_STAT)),
        )
    )


def start_sources[
    L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper, D: Dispatch
](mut sources: HostSources, keeper: HealthKeeper[L, P], clock: C, sleeper: Z, dispatch: D):
    """Starts the worker of each of `sources` on `dispatch`, in the order of `HostSources.names`; `sources` holds none after."""
    start_source(sources.smart.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.hwmon.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.rasdaemon.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.journal.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.sysfs.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.sel.take(), keeper, clock, sleeper, dispatch)


def start_mac_sources[
    L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper, D: Dispatch
](mut sources: MacSources[L, P], keeper: HealthKeeper[L, P], clock: C, sleeper: Z, dispatch: D):
    """Starts the worker of each of a Mac's `sources` on `dispatch`, in the order of `MacSources.names`; `sources` holds none after."""
    start_source(sources.panic.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.capacity.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.disk.take(), keeper, clock, sleeper, dispatch)
    start_source(sources.thermal.take(), keeper, clock, sleeper, dispatch)


def at_host[
    L: Log, P: ShutdownProbe, C: UnixClock, Z: Sleeper, D: Dispatch
](kind: PlatformKind, keeper: HealthKeeper[L, P], clock: C, sleeper: Z, dispatch: D):
    """Starts the sources of this host, a host of `kind` (`for_host` over `/` and `SMARTCTL`, in the boot `keeper` read), each on
    a worker of its own on `dispatch`, reading at `clock`'s seconds and waiting on `sleeper`'s."""
    var sources = for_host(kind, "/", String(SMARTCTL), KernelBoot.of(keeper))
    if sources:
        start_sources(sources.value(), keeper, clock, sleeper, dispatch)
    var mac = mac_for_host(kind, keeper)
    if mac:
        start_mac_sources(mac.value(), keeper, clock, sleeper, dispatch)


def start_host[
    L: Log, P: ShutdownProbe, C: UnixClock, W: StepClock, D: Dispatch
](kind: PlatformKind, health: Optional[HealthKeeper[L, P]], clock: C, waits: W, stop: StopFlag, dispatch: D):
    """Starts the sources of this host, a host of `kind`, for the daemon (`at_host`) when it keeps a health state (`health`):
    each worker reads at `clock`'s seconds and waits on `waits`, stopping at the end of a wait once `stop` is set. With no health
    state it starts nothing."""
    if not health:
        return
    at_host(kind, health.value(), clock, ClockSleeper(waits, stop), dispatch)
