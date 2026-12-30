# =============================================================================
# facts.mojo -- what the host last found of its maintenance: the source of the heartbeat's report.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_facts.rs (the module comment, lines 1-253, and `report`): what the host last found
# of its maintenance (`maintenance-v1`, docs/design/maintenance-updates.md section 1), the `MaintenanceSource` of the daemon's
# heartbeat loop. It keeps the `MaintenanceReport` of the last look and gives it to every report that asks. A look runs on a worker
# of the sink's `Dispatch`: it reads the packages hostkeeper itself installs, then asks each collector in order; the sections join
# into the report (facts_join.mojo), every text kept to its bound, the report checked against the wire's bounds (`check_report`)
# before it is kept; `looked_unix` is the second the look started. A look that fails (a collector's reason, naming it; the own
# packages that cannot be read; a report that breaks a bound) stops at the first failure, leaves the rest of the report as the last
# look that succeeded left it and puts the reason in `look_failed`; the next look clears it. A report starts a look when none runs
# and one is due: before the first, `LOOK_SECS` after the last one started, at once after `look_again`, and after a failed look
# `RETRY_SECS` after it ended (doubling per failure in a row, never later than `LOOK_SECS` after it started). A report never waits
# for the look; nothing is locked while a collector runs; a look whose job was dropped ends as well and is tried again by the next
# report. Every look is a log line.
#
# Deviations from the Rust:
#   * The Rust `Vec<Box<dyn Collector>>`/`Box<dyn OwnPackages>`/`Arc<dyn UnixClock>`/`Arc<dyn Dispatch>`/`Arc<dyn Log>` are the five
#     type parameters `C: CollectorSet, O: OwnPackages, K: UnixClock, D: Dispatch, L: MaintenanceLog` (no dyn; the clock, dispatcher
#     and log are handles whose copies share state).
#   * The Rust `Running` guard and its `Drop` (which ends the look however it ends, and when the dispatcher drops the job) are the
#     `finish` at the end of `_LookBody.run` and the `abandon()` of the job (a look that did not finish: due again at the next
#     report); every dispatcher calls `abandon()` for a job it will not run. The job is a struct, not a boxed closure, and holds
#     only the shared state and the second the look started (the type is not recursive in the dispatcher).
#   * `look` is total (every failure of a collector, of the own packages or of `check_report` is caught in `_collect` and becomes
#     `look_failed`), so `run` has no try/except: a collector cannot kill its worker, as `Collector.collect` raises a String.
#   * `start_if_due` releases the state lock before `dispatch.start`.
#   * `of_host` takes `Roots` and an `Fs` (it builds `PlacedPackages` from them) instead of the daemon's `Placement`, a type of the
#     package above this one, and is a free function (the static method of a generic struct cannot name another instantiation).
#   * The mutex-poison arm of the Rust (`PoisonError::into_inner`) has no counterpart: a `SpinMutex` cannot be poisoned.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_placed.fs import Fs
from hostkeeper_placed.roots import Roots
from hostkeeper_proto.agent_maintenance import MaintenanceReport

from hostkeeper_daemon_maintenance.collect import CollectorSet, Look, Section, clip
from hostkeeper_daemon_maintenance.collect_proto import new_report
from hostkeeper_daemon_maintenance.facts_join import join
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_ports import (
    Dispatch,
    LookAgain,
    LookJob,
    MaintenanceLog,
    MaintenanceSource,
    UnixClock,
)
from hostkeeper_daemon_maintenance.own import OwnPackages, PlacedPackages
from hostkeeper_daemon_maintenance.report_bounds import MAX_LOOK_FAILED, check_report
from hostkeeper_daemon_maintenance.texts import sat_add_u32, sat_add_u64


comptime LOOK_SECS: UInt64 = 3600
"""How long after a look started the next one is due, in seconds."""

comptime RETRY_SECS: UInt64 = 300
"""How long after a look that failed, the first in a row, the next one is due, in seconds."""


def retry_secs(failed: UInt32) -> UInt64:
    """How long after the `failed`th look in a row that failed (from 1) ended the next one is due: `RETRY_SECS`, doubled for each
    failure before it, at most `LOOK_SECS`."""
    var doublings = failed - 1 if failed > 0 else UInt32(0)
    if doublings >= 4:
        return LOOK_SECS
    return min(RETRY_SECS << UInt64(doublings), LOOK_SECS)


struct _State(Movable):
    """What the sink keeps between two calls."""

    var report: MaintenanceReport
    """The report of the last look that succeeded, with the reason of the last look when it failed."""
    var running: Bool
    """Whether a look was started and has not ended."""
    var next_look_unix: UInt64
    """The second from which the next look is due; 0 (due at once) before the first and after `look_again`."""
    var failed_in_a_row: UInt32
    """How many looks in a row failed, up to the last one that ended."""

    def __init__(out self):
        self.report = new_report()
        self.running = False
        self.next_look_unix = 0
        self.failed_in_a_row = 0


struct _Inner[C: CollectorSet, O: OwnPackages, K: UnixClock, D: Dispatch, L: MaintenanceLog](Movable):
    var collectors: Self.C
    var own: Self.O
    var scope: LinuxScope
    var clock: Self.K
    var dispatch: Self.D
    var log: Self.L
    var lock: SpinMutex
    var state: _State

    def __init__(
        out self,
        var collectors: Self.C,
        var own: Self.O,
        scope: LinuxScope,
        var clock: Self.K,
        var dispatch: Self.D,
        var log: Self.L,
    ):
        self.collectors = collectors^
        self.own = own^
        self.scope = scope
        self.clock = clock^
        self.dispatch = dispatch^
        self.log = log^
        self.lock = SpinMutex()
        self.state = _State()

    def look(mut self, started_unix: UInt64):
        """Looks at the host and keeps what it found, or why it could not, and logs it."""
        try:
            var report = self._collect(started_unix)
            var line = (
                String("maintenance: looked: ")
                + String(len(report.due) + Int(report.due_left_out))
                + " due, "
                + String(report.unparsed_lines)
                + " unparsed lines"
            )
            self.lock.lock()
            self.state.report = report^
            self.state.failed_in_a_row = 0
            self.lock.unlock()
            self.log.line(line)
        except why:
            var reason = clip(why, MAX_LOOK_FAILED)
            var ended_unix = self.clock.unix_secs()
            self.lock.lock()
            var failed_report = self.state.report.copy()
            failed_report.look_failed = reason.copy()
            self.state.report = failed_report^
            self.state.failed_in_a_row = sat_add_u32(self.state.failed_in_a_row, 1)
            var retry = sat_add_u64(ended_unix, retry_secs(self.state.failed_in_a_row))
            self.state.next_look_unix = min(self.state.next_look_unix, retry)
            self.lock.unlock()
            self.log.line(String("error: maintenance: the look failed: ") + reason)

    def _collect(self, started_unix: UInt64) raises String -> MaintenanceReport:
        """The report of a look that started at `started_unix`, or the reason it failed. No lock is held while a collector runs."""
        var own = List[String]()
        try:
            own = self.own.names()
        except why:
            raise String("own packages: ") + why
        var look = Look(self.scope, own^)
        var sections = List[Section]()
        for i in range(self.collectors.count()):
            try:
                sections.append(self.collectors.collect_at(i, look))
            except why:
                raise self.collectors.name_at(i) + ": " + why
        var report = join(sections^, started_unix)
        try:
            check_report(report)
        except error:
            raise String("report: ") + String(error)
        return report^


struct _LookBody[C: CollectorSet, O: OwnPackages, K: UnixClock, D: Dispatch, L: MaintenanceLog](LookJob, Copyable, Movable):
    """One look, the job the dispatcher runs: the shared state and the second the look started."""

    var _inner: ArcPointer[_Inner[Self.C, Self.O, Self.K, Self.D, Self.L]]
    var started_unix: UInt64

    def __init__(out self, inner: ArcPointer[_Inner[Self.C, Self.O, Self.K, Self.D, Self.L]], started_unix: UInt64):
        self._inner = ArcPointer[_Inner[Self.C, Self.O, Self.K, Self.D, Self.L]](copy=inner)
        self.started_unix = started_unix

    def run(mut self) raises:
        self._inner[].look(self.started_unix)
        self._finish()

    def abandon(mut self):
        """The look did not run: it ends, and is due again at the next report."""
        self._inner[].lock.lock()
        self._inner[].state.running = False
        self._inner[].state.next_look_unix = 0
        self._inner[].lock.unlock()

    def _finish(self):
        """The look ended with an outcome, a report or a reason."""
        self._inner[].lock.lock()
        self._inner[].state.running = False
        self._inner[].lock.unlock()


struct MaintenanceFacts[C: CollectorSet, O: OwnPackages, K: UnixClock, D: Dispatch, L: MaintenanceLog](
    MaintenanceSource, LookAgain, Copyable, Movable
):
    """The daemon's maintenance facts. A handle: copies share one state."""

    var _inner: ArcPointer[_Inner[Self.C, Self.O, Self.K, Self.D, Self.L]]

    def __init__(
        out self,
        var collectors: Self.C,
        var own: Self.O,
        scope: LinuxScope,
        var clock: Self.K,
        var dispatch: Self.D,
        var log: Self.L,
    ):
        """The sink over `collectors`, read in their order, and the packages `own` names, under `scope`, over `clock` and `log`,
        whose looks run on `dispatch`."""
        self._inner = ArcPointer[_Inner[Self.C, Self.O, Self.K, Self.D, Self.L]](
            _Inner[Self.C, Self.O, Self.K, Self.D, Self.L](collectors^, own^, scope, clock^, dispatch^, log^)
        )

    def look_again(self):
        """A maintenance step ended, so what the host has installed changed: the next report starts a look at once, also while one
        is running (the look after it starts at the first report after it ends)."""
        self._inner[].lock.lock()
        self._inner[].state.next_look_unix = 0
        self._inner[].lock.unlock()

    def report(self) -> MaintenanceReport:
        """Starts a look when one is due and none runs, then gives the report as it stands."""
        self._start_if_due()
        self._inner[].lock.lock()
        var report = self._inner[].state.report.copy()
        self._inner[].lock.unlock()
        return report^

    def _start_if_due(self):
        var now = self._inner[].clock.unix_secs()
        self._inner[].lock.lock()
        if self._inner[].state.running or now < self._inner[].state.next_look_unix:
            self._inner[].lock.unlock()
            return
        self._inner[].state.running = True
        self._inner[].state.next_look_unix = sat_add_u64(now, LOOK_SECS)
        self._inner[].lock.unlock()
        self._inner[].dispatch.start(_LookBody[Self.C, Self.O, Self.K, Self.D, Self.L](self._inner, now))


def of_host[
    C: CollectorSet, F: Fs, K: UnixClock, D: Dispatch, L: MaintenanceLog
](
    var collectors: C, var roots: Roots, var fs: F, scope: LinuxScope, var clock: K, var dispatch: D, var log: L
) -> Optional[MaintenanceFacts[C, PlacedPackages[F], K, D, L]]:
    """The sink of a host under `scope` over `collectors` (on a host, its platform's) and the packages recorded in the
    `placed.json` of `roots` read through `fs`, its looks timed by `clock` and run on `dispatch`; none when there is no collector,
    so that the host announces and sends nothing."""
    if collectors.count() == 0:
        return Optional[MaintenanceFacts[C, PlacedPackages[F], K, D, L]]()
    return Optional(
        MaintenanceFacts[C, PlacedPackages[F], K, D, L](
            collectors^, PlacedPackages[F](roots^, fs^), scope, clock^, dispatch^, log^
        )
    )
