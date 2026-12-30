# =============================================================================
# ctx.mojo -- what every verb works with: the daemon's ports, directories and shared state.
# =============================================================================
#
# The port of `Ctx` of crates/hostkeeper-daemon/src/executor.rs (lines 122-435): the configuration, the directories, the ports,
# the service locks, the halt store, the watchers, the step runner of each service and the sinks of alerts. The verbs are free
# functions over a `Ctx[P]`; `executor.Daemon[P]` owns one.
#
# Deviations from the Rust:
#   * `Ctx[P]` is generic over the one ports bundle (`DaemonPorts`), where Rust holds a field of `Arc<dyn ...>` per port;
#     a port is a handle, so every copy of a `Ctx` is one context: the lists the Rust keeps behind a `Mutex` (the runners, the
#     last uninstalls, the record locks) sit behind an `ArcPointer` and a `SpinMutex`, in two lists that are searched by name
#     (as the service locks are). The drift a repository activate repaired (`Repaired`) and the counter of the tool units
#     (`RunCounter`) are handles on the `Ctx` itself.
#   * `Ctx` has no `node` (no host enrollment, H18) and no `own_job` (H29). `maintenance` is a `MaintenanceRuns` handle (a copy of
#     the context shares the one sequencer hold, crash gate, unix clock and refusals, so the resume thread and the port cannot hold
#     the host twice); `with_maintenance_crash_gate` and `with_unix_clock` are here where the Rust's are on the `Daemon`. The
#     builders `keeping`, `with_stores` and `with_alerts` are here too; the `Daemon` forwards to them.
#   * A thread body holds a `Ctx[P]`, never the `Daemon` (R18): the dead-man's lane (`_DeadManLane`) holds a launcher, a clock and
#     a `StopFlag`, and a watcher's supervisor (`WatchSupervisor`) the locks and the alert sink. Rust's `DeadMan.spawn` does not
#     exist in `hostkeeper_steps`, so `Ctx._watch` starts the lane as a detached komira `NamedThread`.
#   * The `Fn(&WatchEnd)` closure of `start_watcher` is the struct `WatchSupervisor` (a `Supervise`).
#   * A dead-man lane that cannot start is told in the log (`hostkeeper daemon: ...`), where Rust's `spawn` would panic.
#   * `runner` builds the runner under the lock of the runners table (as Rust does), and takes the record-lock table's lock
#     (another mutex) while it does; nothing in the build takes the runners' lock again.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import ServiceName
from hostkeeper_hook import VerdictKind
from hostkeeper_install.repository_launcher import RunCounter
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.placer import Placer
from hostkeeper_release.installer import Installer
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.deadman import DeadMan, StopFlag, Watch
from hostkeeper_steps.launcher import LaunchError, StepLauncher
from hostkeeper_steps.order import RunError, UpdateOrder
from hostkeeper_steps.record import Finished
from hostkeeper_steps.record_store import CrashGate, RecordLock, RecordStore
from hostkeeper_steps.runner import StepRunner, step_runner

from hostkeeper_daemon_maintenance.runs import MaintenanceRuns
from hostkeeper_daemon_maintenance.unix_source import UnixSource

from hostkeeper_daemon.alerts import ALERT_JOURNAL, ALERT_UNSTOPPABLE, ALERT_WATCHER, AlertSink, alert_line
from hostkeeper_daemon.builtin import BuiltinPorts, BuiltinSteps, builtin
from hostkeeper_daemon.halt import HaltStore
from hostkeeper_daemon.installed import CURRENT, Lifecycle, linked_version, tombstoned
from hostkeeper_daemon.locks import Held, Package, ServiceLocks, StepLock
from hostkeeper_daemon.place import RetriedSwitch, hooked_switch, retried
from hostkeeper_daemon.ports import DaemonPorts, Dirs, StoreSeam
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS
from hostkeeper_daemon.repository import Repository
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_ports import Repaired, first_tool_run
from hostkeeper_daemon.repository_shared import installers as announced_installers
from hostkeeper_daemon.reply import LastUninstall, RecordState, Reply
from hostkeeper_daemon.restart import Restart
from hostkeeper_daemon.selfupdate_consts import binary_dir, runner_for
from hostkeeper_daemon.watchers import STOPPED, SlicedClock, Supervise, WatchEnd, Watchers, Yielding

comptime DaemonRunner[P: DaemonPorts] = StepRunner[P.Launcher, P.Clock, RetriedSwitch[P], BuiltinSteps[P]]
"""The step runner of a service as the daemon makes it: its switch places every hooked order, its built-in steps are the daemon's."""

comptime _DEADMAN_THREAD = "hk-deadman"
"""The name of a dead-man lane's thread (at most 15 bytes)."""


struct _DeadManLane[L: StepLauncher, C: StepClock](ThreadBody, Movable):
    """A dead-man's lane: it holds a launcher, a clock and the flag that ends it, never a `Daemon`."""

    var man: DeadMan[Self.L, Self.C]
    var stop: StopFlag
    var poll_secs: UInt64

    def __init__(out self, var man: DeadMan[Self.L, Self.C], stop: StopFlag, poll_secs: UInt64):
        self.man = man^
        self.stop = stop.copy()
        self.poll_secs = poll_secs

    def run(mut self) raises:
        self.man.run(self.stop, self.poll_secs)


struct WatchSupervisor(Supervise, Copyable, Movable):
    """What the daemon does on a post-success watcher's thread with how it ended: a `verify` the dead-man could not stop locks the
    service for good, as its package, unless an order holds its lock (that order's run stops the unit first), and is an alert
    (`unstoppable_unit`); a record that cannot be written (`journal_unavailable`) and any other stop without a verdict
    (`watcher_interrupted`) are alerts. A watcher stopped by a new order or the daemon's end is not."""

    var locks: ServiceLocks
    var alerts: AlertSink
    var service: ServiceName
    var package: Package

    def __init__(out self, var locks: ServiceLocks, var alerts: AlertSink, var service: ServiceName, var package: Package):
        self.locks = locks^
        self.alerts = alerts^
        self.service = service^
        self.package = package^

    def _alert(self, kind: String, error: RunError):
        self.alerts.emit(alert_line(kind, "service=" + self.service.as_str() + ": " + String(error)))

    def end(self, end: WatchEnd):
        if end.is_ok():
            return
        ref error = end.error.value()
        if error.kind == RunError.LAUNCH and error.launch.kind == LaunchError.LAUNCHER and error.launch.message == STOPPED:
            return
        if error.kind == RunError.UNSTOPPED:
            try:
                var guard = self.locks.take(self.service, self.package)
                guard^.keep()
            except held:
                # An order holds the lock: its run stops the unit first.
                _ = held.copy()
            self._alert(String(ALERT_UNSTOPPABLE), error)
        elif error.kind == RunError.RECORD:
            self._alert(String(ALERT_JOURNAL), error)
        else:
            self._alert(String(ALERT_WATCHER), error)


struct _Runners[P: DaemonPorts](Movable):
    """The step runner of each service, made on first use."""

    var lock: SpinMutex
    var names: List[String]
    var runners: List[ArcPointer[DaemonRunner[Self.P]]]

    def __init__(out self):
        self.lock = SpinMutex()
        self.names = List[String]()
        self.runners = List[ArcPointer[DaemonRunner[Self.P]]]()

    def find(self, service: String) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == service:
                return i
        return -1


struct _Tables(Movable):
    """How the last uninstall of each service ended, while the daemon runs, and the record lock of each service's state directory,
    shared by every store made for it."""

    var lock: SpinMutex
    var uninstall_names: List[String]
    var uninstalls: List[LastUninstall]
    var record_names: List[String]
    var record_locks: List[RecordLock]

    def __init__(out self):
        self.lock = SpinMutex()
        self.uninstall_names = List[String]()
        self.uninstalls = List[LastUninstall]()
        self.record_names = List[String]()
        self.record_locks = List[RecordLock]()


def _find(names: List[String], service: String) -> Int:
    for i in range(len(names)):
        if names[i] == service:
            return i
    return -1


struct Ctx[P: DaemonPorts](Copyable, Movable):
    """What every verb works with. A handle: every shared field is a handle, so copies are one context."""

    var config: DaemonConfig
    var dirs: Dirs
    """Where the daemon keeps and finds things."""
    var own_version: HostkeeperVersion
    """The version of this daemon, which a manifest's `min_hostkeeper` is compared with."""
    var ports: Self.P
    """Every port of what is privileged, and the clock."""
    var locks: ServiceLocks
    var step_lock: StepLock
    var halts: HaltStore
    var watchers: Watchers
    """The post-success watchers, one per service at most."""
    var restart: Restart
    """The daemon's request to exit with status 0 after the follow-on of its own update."""
    var alerts: AlertSink
    var stores: StoreSeam
    var maintenance: MaintenanceRuns
    """The one maintenance sequencer's hold, the drain deadline's clock, the crash seam and the last refusal (a handle)."""
    var _keep_versions: UInt64
    var _poll_secs: Optional[UInt64]
    var _deadman_thread: String
    """The name a dead-man's thread runs under (`_DEADMAN_THREAD`, but for a test that makes the thread fail to start)."""
    var _stop: StopFlag
    """Ends the dead-men; set when the last copy of the `Daemon` is gone."""
    var _repaired: Repaired
    var _tool_runs: RunCounter
    var _runners: ArcPointer[_Runners[Self.P]]
    var _tables: ArcPointer[_Tables]

    def __init__(out self, config: DaemonConfig, dirs: Dirs, var ports: Self.P, own_version: HostkeeperVersion):
        self.config = config.copy()
        self.dirs = dirs.copy()
        self.own_version = own_version
        self._poll_secs = ports.deadman_port()
        self._deadman_thread = String(_DEADMAN_THREAD)
        self.ports = ports^
        self.locks = ServiceLocks()
        self.step_lock = StepLock()
        self.halts = HaltStore(dirs.state)
        self.watchers = Watchers()
        self.restart = Restart()
        self.alerts = AlertSink.stderr()
        self.stores = StoreSeam.none()
        self.maintenance = MaintenanceRuns(UnixSource.system())
        self._keep_versions = DEFAULT_KEEP_VERSIONS
        self._stop = StopFlag()
        self._repaired = Repaired()
        self._tool_runs = RunCounter(first_tool_run())
        self._runners = ArcPointer[_Runners[Self.P]](_Runners[Self.P]())
        self._tables = ArcPointer[_Tables](_Tables())

    def keeping(var self, versions: UInt64) -> Self:
        """The same context, its prunes keeping the newest `versions` whole versions of a service besides `current`, `previous`,
        the pin and what the records use (`--keep-versions`)."""
        self._keep_versions = versions
        return self^

    def with_stores(var self, var seam: StoreSeam) -> Self:
        """The same context, every step record store it makes changed by `seam` as it is made."""
        self.stores = seam^
        return self^

    def with_alerts(var self, var sink: AlertSink) -> Self:
        """The same context, its alerts sent to `sink` in place of standard error."""
        self.alerts = sink^
        return self^

    def with_maintenance_crash_gate(var self, gate: CrashGate) -> Self:
        """The same context, every maintenance run record store it makes stopped wherever `gate` says (the seam of the resume
        tests)."""
        self.maintenance.set_crash_gate(gate)
        return self^

    def with_unix_clock(var self, var unix: UnixSource) -> Self:
        """The same context, drain deadlines told in `unix`'s seconds."""
        self.maintenance.set_unix_clock(unix)
        return self^

    def with_deadman_thread_name(var self, var name: String) -> Self:
        """The same context, its dead-men's threads started under `name`: the seam of the test that makes a thread fail to start
        (a name past the length a thread may have)."""
        self._deadman_thread = name^
        return self^

    def stop_flag(self) -> StopFlag:
        """The flag the dead-men and the own-package retry thread end on; set when the daemon ends."""
        return self._stop.copy()

    def keep_versions(self) -> UInt64:
        """How many whole versions of a service a prune keeps besides `current`, `previous`, the pin and what the records use,
        the newest first (`--keep-versions`)."""
        return self._keep_versions

    def service_dir(self, service: ServiceName) -> String:
        """The state directory of `service`."""
        return self.dirs.state + "/" + service.as_str()

    def lifecycle(self, service: ServiceName) raises PlacedError -> Lifecycle:
        """Where `service` is in its life (design section 6.1); the error when `placed.json` cannot be read, which says nothing
        of its tombstone."""
        var gone = tombstoned(self.placer(), service)
        var record = RecordState.read(self.store(service))
        return self.lifecycle_of(service, gone, self.locks.holder(service), record)

    def lifecycle_of(
        self, service: ServiceName, gone: Bool, holder: Optional[Held], record: RecordState
    ) -> Lifecycle:
        """The life of `service` from what is already read: installed when `current` links a version, busy while a lock is held
        or the record is unfinished."""
        var installed = Bool(linked_version(self.dirs.packages, service, CURRENT))
        var busy = Bool(holder) or record.kind == RecordState.UNFINISHED
        return Lifecycle.of(gone, installed, busy)

    def record_uninstall(self, service: ServiceName, reply: Reply, order_try: UInt64):
        """Keeps how the uninstall of `service`, the order's try `order_try` (0 for one the start resumed), ended, for `Status`; a
        reply without a verdict changes nothing, and an uninstall that succeeded is forgotten with the service."""
        if reply.kind != Reply.FINISHED:
            return
        var name = service.as_str()
        self._tables[].lock.lock()
        var at = _find(self._tables[].uninstall_names, name)
        if reply.verdict.kind == VerdictKind.SUCCEEDED:
            if at >= 0:
                _ = self._tables[].uninstall_names.pop(at)
                _ = self._tables[].uninstalls.pop(at)
        else:
            var last = LastUninstall(Finished(reply.verdict.copy(), reply.reason.copy()), order_try)
            if at >= 0:
                self._tables[].uninstalls[at] = last^
            else:
                self._tables[].uninstall_names.append(name^)
                self._tables[].uninstalls.append(last^)
        self._tables[].lock.unlock()

    def last_uninstall(self, service: ServiceName) -> Optional[LastUninstall]:
        """How the last uninstall of `service` ended, while the daemon runs."""
        self._tables[].lock.lock()
        var at = _find(self._tables[].uninstall_names, service.as_str())
        var out = Optional[LastUninstall]()
        if at >= 0:
            out = Optional[LastUninstall](self._tables[].uninstalls[at].copy())
        self._tables[].lock.unlock()
        return out^

    def _record_lock(self, service: ServiceName) -> RecordLock:
        """The record lock of `service`'s state directory, made on first use."""
        var name = service.as_str()
        self._tables[].lock.lock()
        var at = _find(self._tables[].record_names, name)
        if at < 0:
            self._tables[].record_names.append(name^)
            self._tables[].record_locks.append(RecordLock())
            at = len(self._tables[].record_locks) - 1
        var lock = self._tables[].record_locks[at].copy()
        self._tables[].lock.unlock()
        return lock^

    def store(self, service: ServiceName) -> RecordStore:
        """The step record store of `service`, with the record lock every store of the service shares: the runner's writes and a
        `force`'s flag on the record take turns."""
        var store = RecordStore(self.service_dir(service)).with_lock(self._record_lock(service))
        return self.stores.apply(service, store^)

    def repository(self) -> Repository[Self.P]:
        """The repository installer with this daemon's ports."""
        var placement = self.ports.placement_port()
        var parts = RepositoryParts[Self.P](
            self.ports.launcher_port(),
            self.ports.repository_port(),
            self.ports.packages_port(),
            self.ports.clock_port(),
            placement.roots.copy(),
            placement.fs.copy(),
            self.ports.units_port(),
            self.config.bounds.max_package_bytes,
            self._repaired.copy(),
            self._tool_runs.copy(),
            self.alerts.copy(),
        )
        return Repository[Self.P](parts^)

    def builtin_ports(self) -> BuiltinPorts[Self.P]:
        """The built-in steps over this daemon's ports."""
        return BuiltinPorts[Self.P](
            self.ports.units_port(),
            self.ports.clock_port(),
            self.ports.observer_port(),
            self.dirs.packages,
            binary_dir(self.dirs.state),
            self.own_version,
        )

    def installers(self) -> List[Installer]:
        """The installers the daemon announces now: those decided at its start, and the host's native one once it has an entry in
        use."""
        var repository = self.ports.repository_port()
        return announced_installers(self.ports.announcement_port(), repository.repositories, repository.managed)

    def placer(self) -> Placer[Self.P.Files, Self.P.Units]:
        """The placer of this host: its `current` and `previous` links and `placed.json`."""
        var placement = self.ports.placement_port()
        return Placer[Self.P.Files, Self.P.Units](placement.roots, placement.fs, self.ports.units_port())

    def alert(self, alert: String, detail: String):
        """Logs an alert: error level, with its `alert=` field."""
        self.alerts.emit(alert_line(alert, detail))

    def log(self, line: String):
        """Logs a line of the start or of the loops through the same sink as the alerts, as `hostkeeper daemon: <line>`."""
        self.alerts.emit("hostkeeper daemon: " + line)

    def made_runner(self, service: ServiceName) -> Optional[ArcPointer[DaemonRunner[Self.P]]]:
        """The step runner of `service` when one was made, without stopping a watcher: the runner an `abort` asks to end its
        update."""
        self._runners[].lock.lock()
        var at = self._runners[].find(service.as_str())
        var out = Optional[ArcPointer[DaemonRunner[Self.P]]]()
        if at >= 0:
            out = Optional[ArcPointer[DaemonRunner[Self.P]]](self._runners[].runners[at].copy())
        self._runners[].lock.unlock()
        return out^

    def runner(self, service: ServiceName) -> ArcPointer[DaemonRunner[Self.P]]:
        """The step runner of `service`, made with its dead-man on first use. A watcher of the service is stopped first, and
        waited for: whoever asks for the runner is about to run an order, and a new order replaces the watcher (design section
        6.4). Its switch places every hooked order (`place.hooked_switch`)."""
        _ = self.watchers.stop(service)
        var name = service.as_str()
        self._runners[].lock.lock()
        var at = self._runners[].find(name)
        if at >= 0:
            var made = self._runners[].runners[at].copy()
            self._runners[].lock.unlock()
            return made^
        var switch = retried[Self.P](
            hooked_switch(self.ports, self.repository()), self.ports.clock_port(), self.alerts.copy()
        )
        var plain = step_runner(self.ports.launcher_port(), self.ports.clock_port(), self.store(service))
        var switched = plain.with_switch(switch^)
        var built = switched.with_builtin(builtin(self.builtin_ports()))
        var made = ArcPointer[DaemonRunner[Self.P]](runner_for(built^, service))
        self._watch(made[].watch())
        self._runners[].names.append(name^)
        self._runners[].runners.append(made.copy())
        self._runners[].lock.unlock()
        return made^

    def start_watcher(self, service: ServiceName, order: UpdateOrder, package: Package) -> Bool:
        """Starts the post-success watcher of `service` for `order` on a thread of its own, with a runner of its own that a new
        order can stop (`watchers`). `False`, and nothing started, while a watcher of the service runs. How the watcher ends is
        handled on its thread (`WatchSupervisor`)."""
        var stop = StopFlag()
        var launcher = Yielding[Self.P.Launcher](self.ports.launcher_port(), stop)
        var clock = SlicedClock[Self.P.Clock](self.ports.clock_port(), stop)
        var made = step_runner(launcher^, clock^, self.store(service))
        var runner = runner_for(made^, service)
        self._watch(runner.watch())
        var supervise = WatchSupervisor(self.locks.copy(), self.alerts.copy(), service.copy(), package.copy())
        return self.watchers.start(service, runner^, order.copy(), stop, supervise^)

    def _watch(self, watch: Watch):
        """Starts the dead-man of a runner's watch on a lane of its own, when the daemon has dead-men. The lane is detached: it
        ends at its next tick after the daemon is gone."""
        if not self._poll_secs:
            return
        var man = DeadMan[Self.P.Launcher, Self.P.Clock](
            watch, self.ports.launcher_port(), self.ports.clock_port()
        )
        var lane = _DeadManLane[Self.P.Launcher, Self.P.Clock](man^, self._stop, self._poll_secs.value())
        try:
            var thread = NamedThread[_DeadManLane[Self.P.Launcher, Self.P.Clock]](
                self._deadman_thread.copy(), lane^
            )
            _ = thread^
        except e:
            self.log("the dead-man could not start: " + String(e))
