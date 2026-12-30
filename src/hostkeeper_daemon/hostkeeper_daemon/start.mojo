# =============================================================================
# start.mojo -- start-up: the config, the lock, the boot work, and the daemon that results.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/start.rs, lines 188-405 (`serve` and `serve_until` are `serve`). `startup` does, in this
# order: load the daemon config (a config that fails to load stops the daemon with an error naming the key, and nothing on the host
# changes: no directory, no lock file); take the exclusive lock of `<state-dir>/lock`, held for the daemon's life (a second daemon
# on the same state directory gets `StartError.LOCKED`); remove the registration socket kbf's agent may have left, before any unit
# is touched; give the package directories an earlier release left otherwise the modes of the store's layout, before anything is
# staged; remove a `policy-rc.d` a killed run left; settle the update of hostkeeper itself that waits for this start; the `activate`
# of hostkeeper's own package that its new binary owes, retried every minute by a thread of its own while it defers, and the
# adoption of the package the host was set up with; remove the dangling unit links; `before_records`, the boot pass
# (`boot.boot_pass_into`) and the sweep of the archive versions; and `after_boot`, then the resume of an unfinished maintenance turn
# on a thread of its own. No loop starts before `startup` has returned, so no order is taken while the boot work runs.
#
# Deviations from the Rust:
#   * `Arc<Daemon>` is `Daemon[P]`, a handle whose copies are one daemon; the Rust `Weak<Daemon>` of the own-activate thread is the
#     `Ctx[P]` it holds (never a `Daemon`, so the daemon's end is not held up): the thread ends once the daemon's stop flag is set.
#   * The own-activate thread is a komira `NamedThread` ("hk-ownact"), detached; its sleeps are the daemon's clock's.
#   * `Started` ends explicitly: Mojo destroys a value at its last use, so `started^.end()` is the Rust `drop(started)` (the daemon
#     handle is dropped, which stops the dead-men and ends the watchers, then the state-directory lock is released). The lock file
#     is `state_lock`'s.
#   * No `own_job` (step H29). The maintenance resume is a komira `NamedThread` ("hk-maintresume") holding a `Ctx[P]` copy;
#     `Started.join_maintenance` joins it. A thread that cannot start is a log line (Rust's `thread::spawn` has no such case).
#   * The Rust private functions `settle_self_update`, `activate_own_package`, `adopt_own_package` are `report_self_update`,
#     `activate_own_package_at_start`, `adopt_own_package`, so that they do not clash with the `selfupdate_start` and `own_package`
#     names they call.
#   * `lock_state_dir` is `state_lock`'s; `remove_dangling_unit_links` and `delete_archive_versions` are the calls of `unit_links.repair`
#     and `archive_versions.sweep` in `startup_notifying` (the Rust functions were one line each); `sweep` takes the placer, the
#     store seam, the locks, the directories and the alert sink where the API file has `sweep(ctx)`.
# =============================================================================

from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.names import ServiceName
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_install.version_fs import HostFs
from hostkeeper_install.version_service import remove_orphans
from hostkeeper_observe.socket import unlink_stale_registration_socket
from hostkeeper_package.stage import remove_orphan_fetches
from hostkeeper_steps.layout import Settled

from hostkeeper_daemon_maintenance.runs import Driven

from hostkeeper_daemon.alerts import ALERT_START
from hostkeeper_daemon.archive_versions import sweep as sweep_archive_versions
from hostkeeper_daemon.boot import after_boot, boot_pass_into
from hostkeeper_daemon.boot_types import AdoptedResult, BootReport, SelfUpdateResult, Stage
from hostkeeper_daemon.config_load import load_daemon_config
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.files import WriteGate
from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.maintenance_port import resume_maintenance
from hostkeeper_daemon.notify import NoNotifier, ReadyNotifier
from hostkeeper_daemon.own_package import adopt
from hostkeeper_daemon.own_package_rules import ALERT_OWN_PACKAGE, DEFER_SECS, OwnActivate
from hostkeeper_daemon.package_dirs import set_package_dirs
from hostkeeper_daemon.ports import DaemonPorts, Dirs
from hostkeeper_daemon.run_units import clear_policy_rc_d
from hostkeeper_daemon.selfupdate_consts import ALERT_SELF_UPDATE
from hostkeeper_daemon.selfupdate_start import activate_own_package, settle_self_update
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import StateLock, lock_state_dir
from hostkeeper_daemon.unit_links import repair as repair_unit_links

comptime _RETRY_THREAD = "hk-ownact"
"""The name of the thread that tries the `activate` of hostkeeper's own package again (at most 15 bytes)."""

comptime _RESUME_THREAD = "hk-maintresume"
"""The name of the thread that resumes the maintenance turn the record holds (at most 15 bytes)."""


struct _ResumeMaintenance[P: DaemonPorts](ThreadBody, Movable):
    """The thread that resumes the maintenance turn: it holds a `Ctx`, never a `Daemon`."""

    var ctx: Ctx[Self.P]
    var driven: Optional[Driven]

    def __init__(out self, var ctx: Ctx[Self.P]):
        self.ctx = ctx^
        self.driven = Optional[Driven]()

    def run(mut self) raises:
        self.driven = resume_maintenance(self.ctx)


struct Started[P: DaemonPorts](Movable):
    """A daemon that started: its lock is held and its boot work is over."""

    var daemon: Daemon[Self.P]
    """The daemon (a handle: copies are the one daemon)."""
    var report: BootReport
    """What the boot work did."""
    var _lock: StateLock
    """Held while the daemon lives: one daemon per state directory."""
    var _maintenance: Optional[NamedThread[_ResumeMaintenance[Self.P]]]
    """The thread that resumes the maintenance turn; none once joined, or when it could not start."""

    def __init__(
        out self,
        var daemon: Daemon[Self.P],
        var report: BootReport,
        var lock: StateLock,
        var maintenance: Optional[NamedThread[_ResumeMaintenance[Self.P]]],
    ):
        self.daemon = daemon^
        self.report = report^
        self._lock = lock^
        self._maintenance = maintenance^

    def daemon_handle(self) -> Daemon[Self.P]:
        """A copy of the daemon's handle (`Started::daemon`)."""
        return self.daemon.copy()

    def boot_report(self) -> BootReport:
        """What the boot work did (`Started::boot_report`): a copy."""
        return self.report.copy()

    def join_maintenance(mut self) -> Optional[Driven]:
        """Waits for the resume thread and gives how its turn stopped; none when there was none to resume, when it could not start,
        or the second time."""
        if not self._maintenance:
            return Optional[Driven]()
        var thread = self._maintenance.take()
        try:
            var body = thread.join()
            return body.driven.copy()
        except error:
            self.daemon.ctx.log("the resume of the maintenance turn failed: " + String(error))
            return Optional[Driven]()

    def end(deinit self):
        """The end of the daemon, as the Rust `drop(started)`: the daemon handle is dropped (the dead-men stop and the watchers end
        once the last copy of it is gone), then the lock of the state directory is released."""
        _ = self.daemon^
        self._lock^.release()

    def __deinit__(deinit self):
        """An early return ends the daemon the same way: the daemon handle first, then the lock."""
        _ = self.daemon^


def load_config(settings: Settings) raises StartError -> DaemonConfig:
    """Loads the daemon config of `settings`: owned by `trusted_uid`, an error naming the key or the file otherwise."""
    try:
        return load_daemon_config(settings.config, settings.trusted_uid)
    except source:
        raise StartError.config(settings.config, String(source))


def startup[
    P: DaemonPorts
](settings: Settings, var ports: P, own_version: HostkeeperVersion) raises StartError -> Started[P]:
    """Starts the daemon: the config, the lock, the boot work. `own_version` is the daemon's own, which a manifest's
    `min_hostkeeper` is compared with. Nobody is told it is ready (`NoNotifier`)."""
    return startup_notifying(settings, ports^, own_version, NoNotifier())


def startup_notifying[
    P: DaemonPorts, N: ReadyNotifier
](
    settings: Settings, var ports: P, own_version: HostkeeperVersion, notifier: N
) raises StartError -> Started[P]:
    """`startup`, telling `notifier` the daemon is ready once the boot work is over."""
    var config = load_config(settings)
    var lock = lock_state_dir(settings.state_dir)
    var report = BootReport()
    try:
        _ = unlink_stale_registration_socket(settings.kbf_run_dir())
    except source:
        raise StartError.io(source.path, source.source)
    report.stages.append(Stage.UNLINK_REGISTRATION_SOCKET)
    var dirs = Dirs(settings.state_dir, settings.packages_dir, settings.facts_file)
    var daemon = Daemon[P](config, dirs, ports^, own_version).keeping_versions(settings.keep_versions)
    report.package_dirs = set_package_dirs(daemon.ctx)
    clear_policy_rc_d(daemon.ctx, report)
    report_self_update(daemon, report)
    activate_own_package_at_start(daemon, report)
    adopt_own_package(daemon, report)
    report.unit_links = repair_unit_links(daemon.ctx)
    before_records(daemon, report)
    try:
        boot_pass_into(daemon, report, WriteGate.never())
    except source:
        raise StartError.boot(source)
    ref ctx = daemon.ctx
    report.archive_versions = sweep_archive_versions(ctx.placer(), ctx.stores, ctx.locks, ctx.dirs, ctx.alerts)
    after_boot(daemon, report, notifier)
    var resume = start_resume_thread(daemon.ctx, String(_RESUME_THREAD))
    return Started[P](daemon^, report^, lock^, resume^)


def start_resume_thread[
    P: DaemonPorts
](ctx: Ctx[P], thread_name: String) -> Optional[NamedThread[_ResumeMaintenance[P]]]:
    """Starts the thread named `thread_name` that resumes the maintenance turn (`resume_maintenance`); a thread that cannot start
    is a log line (`the resume of the maintenance turn could not start: <why>`) and none."""
    try:
        return Optional[NamedThread[_ResumeMaintenance[P]]](
            NamedThread[_ResumeMaintenance[P]](thread_name, _ResumeMaintenance[P](ctx.copy()))
        )
    except error:
        ctx.log("the resume of the maintenance turn could not start: " + String(error))
        return Optional[NamedThread[_ResumeMaintenance[P]]]()


def report_self_update[P: DaemonPorts](daemon: Daemon[P], mut report: BootReport):
    """The update of hostkeeper itself that waits for the restart, settled by this binary (`selfupdate_start.settle_self_update`);
    one that cannot be settled is an alert, and the start goes on: the record keeps waiting, and the boot pass leaves it alone."""
    try:
        var settled = settle_self_update(daemon.ctx)
        report.self_update = Optional[SelfUpdateResult](SelfUpdateResult(Optional[Settled](settled^), String()))
    except error:
        var text = String(error)
        daemon.ctx.alert(String(ALERT_SELF_UPDATE), text)
        report.self_update = Optional[SelfUpdateResult](SelfUpdateResult(Optional[Settled](), text))


struct _RetryOwnActivate[P: DaemonPorts](ThreadBody, Movable):
    """The thread that tries the `activate` of hostkeeper's own package again. It holds a `Ctx`, never a `Daemon`."""

    var ctx: Ctx[Self.P]

    def __init__(out self, var ctx: Ctx[Self.P]):
        self.ctx = ctx^

    def run(mut self) raises:
        retry_own_activate(self.ctx)


def activate_own_package_at_start[P: DaemonPorts](daemon: Daemon[P], mut report: BootReport):
    """After the settlement: the `activate` of hostkeeper's own package that its new binary owes
    (`selfupdate_start.activate_own_package`); one that defers is tried again every `DEFER_SECS` of the daemon's clock, by a
    thread of its own, until it ends or the daemon is gone. The start goes on either way."""
    report.own_activate = activate_own_package(daemon.ctx)
    if report.own_activate and report.own_activate.value().kind == OwnActivate.DEFERRED:
        start_retry_thread(daemon.ctx, String(_RETRY_THREAD))


def start_retry_thread[P: DaemonPorts](ctx: Ctx[P], thread_name: String):
    """Starts the thread named `thread_name` that tries the `activate` of hostkeeper's own package again (`retry_own_activate`). A
    thread that cannot start is a line in the log (the Rust `thread::spawn` has no such case), and the start goes on."""
    try:
        var thread = NamedThread[_RetryOwnActivate[P]](thread_name, _RetryOwnActivate[P](ctx.copy()))
        # Detached: komira's `NamedThread.__del__` (async_rt/runtime/named_thread.mojo) detaches a thread not joined and does not
        # wait for it, so the start does not wait on its first `DEFER_SECS` sleep. It ends once the `activate` ended, or at its
        # next try after the daemon is gone.
        _ = thread^
    except error:
        ctx.log("the retry of the activate of hostkeeper's own package could not start: " + String(error))


def retry_own_activate[P: DaemonPorts](ctx: Ctx[P]):
    """Tries the `activate` of hostkeeper's own package again every `DEFER_SECS` of the daemon's clock while it defers; ends once
    it ended, nothing waits for it, or the daemon is gone (its stop flag is set)."""
    while True:
        ctx.ports.clock_port().sleep_secs(DEFER_SECS)
        if ctx.stop_flag().is_set():
            return
        var tried = activate_own_package(ctx)
        if not tried or tried.value().kind != OwnActivate.DEFERRED:
            return


def adopt_own_package[P: DaemonPorts](daemon: Daemon[P], mut report: BootReport):
    """The adoption of the package of hostkeeper the host was set up with (packages-native.md, section 10.4); one that cannot be
    done is an alert, and the start goes on."""
    try:
        var adopted = adopt(daemon.ctx)
        report.adopted = Optional[AdoptedResult](AdoptedResult(adopted^, Optional[String]()))
    except error:
        var text = String(error)
        daemon.ctx.alert(String(ALERT_OWN_PACKAGE), "the package of hostkeeper was not adopted: " + text)
        report.adopted = Optional[AdoptedResult](AdoptedResult(Optional[String](), Optional[String](text)))


def before_records[P: DaemonPorts](daemon: Daemon[P], mut report: BootReport):
    """Before the step records are read: removes what a crashed stage left under each service directory of the packages
    directory. A sweep that fails is an alert and does not stop the start."""
    ref ctx = daemon.ctx
    report.stages.append(Stage.BEFORE_RECORDS)
    var services = List[ServiceName]()
    try:
        services = service_dirs(ctx.dirs.packages)
    except error:
        ctx.alert(
            String(ALERT_START),
            "the package directory cannot be listed, so no leftover is removed: " + String(error),
        )
    if len(services) == 0:
        return
    var ports = ctx.ports.repository_port()
    var packages: HostFs
    try:
        packages = HostFs.open(ports.packages_dir, ports.owner)
    except error:
        ctx.alert(
            String(ALERT_START),
            "the package directory cannot be opened, so no leftover is removed: " + String(error),
        )
        return
    for i in range(len(services)):
        # The staging directories a stage left, then the `.fetch-*` files a fetch of a `.pkg` (or an earlier release's fetch) left.
        var failure = Optional[String]()
        try:
            remove_orphans(services[i], packages)
        except error:
            failure = Optional[String](String(error))
        if not failure:
            try:
                remove_orphan_fetches(ports.packages_dir, services[i])
            except error:
                failure = Optional[String](String(error))
        if failure:
            ctx.alert(String(ALERT_START), "service=" + services[i].as_str() + ": " + failure.value())
