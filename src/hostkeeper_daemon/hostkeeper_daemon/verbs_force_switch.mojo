# =============================================================================
# verbs_force_switch.mojo -- steps 7 to 18 of a force: the journaled switch, the target's boot step and its units.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/force/switch.rs (design section 5.6), under the service's lock only, each part
# journaled in the force record before the next begins:
#
#   9.  the `run` units of the version left and those of the target are stopped (the union of the two lists);
#   10. nothing (no version this daemon stages places a path of its own);
#   11. the target's installer activates it (`Repository.activate_version`): its tree checked against its seal first, the
#       package installed, its units enabled, and `current` switched to the target;
#   12. nothing, for the same reason;
#   13. `daemon-reload`; then step 13a, the reconcile: the target's `[hook] boot` step, from `current`, with
#       `updater.after_force = true` in its params (`boot_step`). It must exit 0, or the force fails `boot_step_failed` and
#       starts nothing. A target whose manifest runs no unit and has a hook command, and no boot step, fails `hook_not_run`;
#   14. and 15. the target's `run` units are started, the run set seen live within `force_start_secs`, and the units seen
#       active watched for `force_settle_secs` (`builtin_wait.start_and_settle`);
#   16. the verdict, `Succeeded` or `Failed` with `link_failed`, `daemon_reload_failed`, `boot_step_failed`, `hook_not_run` or
#       `start_failed`. The force record keeps `start_failed` for the two of step 13a, which an earlier release reads;
#   18. when the force switched `current` to another version, the prune, whatever the verdict (`prune_confirm`), after the
#       force lock point.
#
# After a failure the host stays where it is: nothing is rolled back, and the repair is a second force. Every part is safe to run
# twice, so a force journaled with no verdict is run again from its top. A boot step whose unit cannot be stopped ends the force
# `boot_step_failed` and keeps the service's lock for good, as at the daemon's start (`unstoppable_unit`).
#
# Deviations from the Rust:
#   * `run` takes the guard of the service's lock by value (`var held`): Mojo ends a guard by consuming it, and the stuck case
#     is `held^.keep()`. A caller passes `guard^`.
#   * `Result<(), Stop>` is `raises Stop`; `Result<(), String>` is `raises String`. `Stop` is one struct with a `kind`.
#   * `journal` is not generic (it needs no ports); `ForcePhase` is compared with its `>`/`>=`.
#   * `OnDisk` (the Rust `(PathBuf, String)` of `on_disk`) is declared here, where `verbs_force_begin` and `verbs_force` import it.
#   * The `BTreeSet<String>` of units is a sorted list with no duplicate.
# =============================================================================

from hostkeeper_config.manifest import Expected, Manifest
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_hook import Class as HookClass, Phase, Verdict
from hostkeeper_steps.force import ForceFailure, ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.launcher import StepExit
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record import Record, State
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon.alerts import ALERT_UNSTOPPABLE
from hostkeeper_daemon.boot_step import Caller, NotRun, failed_exit
from hostkeeper_daemon.boot_step import run as boot_step_run
from hostkeeper_daemon.builtin_wait import start_and_settle
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.locks import ServiceGuard
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.prune_confirm import confirmed_switch
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target_manifest import manifest as manifest_of
from hostkeeper_daemon.verbs_force_target import ForceTarget

comptime ALERT_FORCE_FAILED = "force_failed"
"""The alert of a force that ended `Failed` once it had begun to change the host."""
comptime REASON_BOOT_STEP_FAILED = "boot_step_failed"
"""The reason of a force whose target's boot step (step 13a) did not exit 0, or could not run."""
comptime REASON_HOOK_NOT_RUN = "hook_not_run"
"""The reason of a force whose target runs no unit and has a hook but no boot step (step 13a): its hook is its whole effect,
and the force ran none of it."""


struct OnDisk(Copyable, Movable):
    """The version directory of a service a host holds whole: where it is, and its tree digest as its seal holds it."""

    var dir: String
    """The version directory."""
    var tree_digest: String
    """The digest of its tree."""

    def __init__(out self, var dir: String, var tree_digest: String):
        self.dir = dir^
        self.tree_digest = tree_digest^


@fieldwise_init
struct Failure(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What failed, once the force had begun to change the host."""

    comptime LINK = Failure(0)
    """Steps 9 to 12: `link_failed`."""
    comptime RELOAD = Failure(1)
    """Step 13: `daemon_reload_failed`."""
    comptime BOOT_STEP = Failure(2)
    """Step 13a: the boot step, `boot_step_failed`."""
    comptime HOOK_NOT_RUN = Failure(3)
    """Step 13a: a hook-only target with no boot step, `hook_not_run`."""
    comptime START = Failure(4)
    """Steps 14 and 15: `start_failed`."""

    var kind: Int

    def recorded(self) -> ForceFailure:
        """What the force record keeps: a failure of step 13a is kept as `start_failed`, one of the tokens an earlier release
        reads (none of the target's units was started)."""
        if self.kind == Self.LINK.kind:
            return ForceFailure.LINK_FAILED
        if self.kind == Self.RELOAD.kind:
            return ForceFailure.DAEMON_RELOAD_FAILED
        return ForceFailure.START_FAILED

    def token(self) -> String:
        """The reason the step record, the reply and the heartbeat give."""
        if self.kind == Self.BOOT_STEP.kind:
            return String(REASON_BOOT_STEP_FAILED)
        if self.kind == Self.HOOK_NOT_RUN.kind:
            return String(REASON_HOOK_NOT_RUN)
        return self.recorded().token()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.LINK.kind:
            writer.write("Link")
        elif self.kind == Self.RELOAD.kind:
            writer.write("Reload")
        elif self.kind == Self.BOOT_STEP.kind:
            writer.write("BootStep")
        elif self.kind == Self.HOOK_NOT_RUN.kind:
            writer.write("HookNotRun")
        else:
            writer.write("Start")


struct Stop(Copyable, Movable, Writable):
    """Why the parts of a force stopped before the end; the error `parts` raises."""

    comptime FAILED: Int = 0
    """A part failed: the force ends `Failed` with `failure`, and `why` says what failed."""
    comptime STUCK: Int = 1
    """The boot step's unit could not be stopped: the force ends `Failed` with `boot_step_failed`, and the service's lock is
    kept for good."""
    comptime JOURNAL: Int = 2
    """The record could not be written: the force stops without a verdict with `reply`, and a resend of the order, or the next
    start, runs it again from its top."""

    var kind: Int
    var failure: Failure
    var why: String
    var reply: Reply

    def __init__(out self, kind: Int, failure: Failure, var why: String, var reply: Reply):
        self.kind = kind
        self.failure = failure
        self.why = why^
        self.reply = reply^

    @staticmethod
    def failed(failure: Failure, why: String) -> Self:
        """`Stop::Failed(failure, why)`."""
        return Self(Self.FAILED, failure, why.copy(), Reply.running())

    @staticmethod
    def stuck(why: String) -> Self:
        """`Stop::Stuck(why)`."""
        return Self(Self.STUCK, Failure.BOOT_STEP, why.copy(), Reply.running())

    @staticmethod
    def journal(var reply: Reply) -> Self:
        """`Stop::Journal(reply)`."""
        return Self(Self.JOURNAL, Failure.LINK, String(), reply^)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FAILED:
            writer.write("Failed(", self.failure, ", ", self.why, ")")
        elif self.kind == Self.STUCK:
            writer.write("Stuck(", self.why, ")")
        else:
            writer.write("Journal(", self.reply, ")")


def _link_failed(error: Some[Writable]) -> Stop:
    """A part of steps 9 to 12 that failed."""
    return Stop.failed(Failure.LINK, String(error))


def run[
    P: DaemonPorts
](ctx: Ctx[P], var held: ServiceGuard, var rec: Record, var force: ForceRecord, target: ForceTarget) -> Reply:
    """Steps 8 to 18 for the force `force` journals in `rec`, to `target`, with `held` the service's lock, which is kept for
    good when the boot step's unit could not be stopped."""
    var service = target.manifest.name.copy()
    var store = ctx.store(service)
    var stuck = False
    var failure = Optional[Failure]()
    var why = String()
    try:
        parts(ctx, store, rec, force, target)
    except stop:
        if stop.kind == Stop.FAILED:
            failure = Optional[Failure](stop.failure)
            why = stop.why.copy()
        elif stop.kind == Stop.STUCK:
            stuck = True
            failure = Optional[Failure](Failure.BOOT_STEP)
            why = stop.why.copy()
        else:
            return stop.reply.copy()
    if failure:
        ctx.alert(
            ALERT_FORCE_FAILED,
            "service=" + service.as_str() + ": " + failure.value().token() + ": " + why,
        )
    var switched = force.phase >= ForcePhase.SWITCHED
    var decided = verdict_of(switched, failure)
    var verdict = decided[0].copy()
    var reason = decided[1].copy()
    if failure:
        force.verdict = Optional[ForceVerdict](ForceVerdict.failed(failure.value().recorded()))
    else:
        force.verdict = Optional[ForceVerdict](ForceVerdict.succeeded())
    force.phase = ForcePhase.VERDICTED
    rec.state = State.finished(verdict.copy(), reason.copy())
    var moved = switched and force.moves_current()
    rec.force = Optional[ForceRecord](force.copy())
    try:
        store.save(rec)
    except error:
        return Reply.interrupted(Refusal.STORE_FAILED, String(error))
    # Step 18: a switch of `current` is confirmed whatever the verdict. A prune that fails is an alert, and the verdict stands.
    if moved:
        ctx.ports.lock_point_port().after_switch_before_prune()
        _ = confirmed_switch(ctx, held, service, target.manifest.version)
    if stuck:
        held^.keep()
    else:
        held^.release()
    return Reply.finished(verdict^, reason^, False)


def verdict_of(switched: Bool, failure: Optional[Failure]) -> Tuple[Verdict, Optional[String]]:
    """The verdict of a force and its reason: a failure after the switch is past the commit, one before it is not; a target
    whose boot step fails, that has none to apply its hook with, or whose units do not start is blamed on the release, a
    failure to link or reload on the host."""
    if not failure:
        return (Verdict.succeeded(False), Optional[String]())
    var phase = Phase.BEFORE_COMMIT
    if switched:
        phase = Phase.AFTER_COMMIT
    var class_ = HookClass.RELEASE
    if failure.value() == Failure.LINK or failure.value() == Failure.RELOAD:
        class_ = HookClass.ENVIRONMENT
    return (Verdict.failed(phase, class_), Optional[String](failure.value().token()))


def journal(store: RecordStore, mut rec: Record, mut force: ForceRecord, phase: ForcePhase) raises Stop:
    """Writes the force record at `phase`, before the part that follows it begins. The recorded phase never goes back: a force
    run again from its top keeps the furthest phase it reached, so that a failure on the second run still counts the switch it
    made on the first."""
    if phase > force.phase:
        force.phase = phase
    rec.force = Optional[ForceRecord](force.copy())
    try:
        store.save(rec)
    except error:
        raise Stop.journal(Reply.interrupted(Refusal.STORE_FAILED, String(error)))


def parts[
    P: DaemonPorts
](ctx: Ctx[P], store: RecordStore, mut rec: Record, mut force: ForceRecord, target: ForceTarget) raises Stop:
    """Steps 8 to 15, 13a among them. Steps 10 and 12 have nothing to do for a version a repository installer staged, which
    places nothing, and stay in the journal as the phases a record of an earlier release names."""
    ref manifest = target.manifest
    var service = manifest.name.copy()
    var placer = ctx.placer()
    journal(store, rec, force, ForcePhase.STARTED)
    try:
        stop_left(ctx, service, force.from_version, manifest.run)
    except why:
        raise _link_failed(why)
    journal(store, rec, force, ForcePhase.UNITS_STOPPED)
    var layout = Layout.package(ctx.dirs.packages + "/" + service.as_str())
    var dir = layout.version_path(manifest.version.as_str())
    journal(store, rec, force, ForcePhase.UNLINKED)
    try:
        layout.check_tree(manifest.version.as_str())
    except unsound:
        raise _link_failed(unsound)
    # A force reports no `drift_repaired`: what its `activate` repaired is dropped. The installer's `activate` installs the
    # package, enables its units and switches `current` once the package manager shows it.
    var repository = ctx.repository()
    var activated = Optional[String]()
    try:
        repository.activate_version(service, manifest.version, dir, target.entry)
    except unswitched:
        activated = Optional[String](String(unswitched))
    _ = repository.take_repaired(service)
    if activated:
        raise Stop.failed(Failure.LINK, activated.value())
    journal(store, rec, force, ForcePhase.SWITCHED)
    journal(store, rec, force, ForcePhase.LINKED)
    try:
        placer.reload()
    except unloaded:
        raise Stop.failed(Failure.RELOAD, String(unloaded))
    journal(store, rec, force, ForcePhase.RELOADED)
    reconcile(ctx, manifest)
    try:
        start(ctx, manifest.run)
    except why:
        raise Stop.failed(Failure.START, why)
    journal(store, rec, force, ForcePhase.UNITS_STARTED)


def reconcile[P: DaemonPorts](ctx: Ctx[P], manifest: Manifest) raises Stop:
    """Step 13a: the boot step of the target `manifest`, which `current` now names, run as a force runs it (`boot_step.run`,
    `Caller.FORCE`). It passes when the step exits 0, or when the manifest names none and the target has a `run` unit or no
    hook command (the built-in steps); a target that runs no unit and has a hook command but no boot step fails
    `hook_not_run`."""
    var service = manifest.name.copy()
    var ran = Optional[StepExit]()
    try:
        ran = boot_step_run(ctx, service, Caller.FORCE)
    except not_run:
        if not_run.kind == NotRun.FAILED:
            raise Stop.failed(Failure.BOOT_STEP, not_run.why)
        ctx.alert(ALERT_UNSTOPPABLE, "service=" + service.as_str() + ": " + not_run.why)
        raise Stop.stuck(not_run.why)
    if ran:
        ref exit = ran.value()
        if exit.code and exit.code.value() == 0:
            return
        raise Stop.failed(Failure.BOOT_STEP, failed_exit(exit))
    if hook_only(manifest):
        raise Stop.failed(
            Failure.HOOK_NOT_RUN,
            service.as_str()
            + " "
            + manifest.version.as_str()
            + " runs no unit and has a hook but no boot step, so a force applies nothing of it",
        )


def hook_only(manifest: Manifest) -> Bool:
    """Whether the whole effect of `manifest` is its hook's: it runs no unit, and it has a hook command (a version with none
    runs the built-in steps, which do nothing but start units)."""
    return len(manifest.run) == 0 and len(manifest.hook.command) != 0


def _add_unit(mut units: List[String], unit: String):
    """Puts `unit` into the sorted list `units`, once (a `BTreeSet<String>`)."""
    var at = 0
    while at < len(units) and units[at] < unit:
        at += 1
    if at < len(units) and units[at] == unit:
        return
    units.insert(at, unit.copy())


def stop_left[
    P: DaemonPorts
](
    ctx: Ctx[P], service: ServiceName, from_version: Optional[String], target_run: List[String]
) raises String:
    """Step 9: stops the `run` units of the version `from_version`, which `current` named when the force began, those its
    manifest names, and the units of `target_run`, the target's own, that are active: a job the target's units share with the
    version left, or one that is running and left no manifest to name it, is stopped too, so that the start that follows is of a
    fresh process. A unit of the target's that the version left does not name and that is not active is not stopped (the
    service manager may not know it yet, and an OpenRC stop of an init script not placed fails). A manifest of `from_version`
    that cannot be read is logged, and the target's active units are stopped alone. The error is the text of the first stop that
    fails."""
    var units = List[String]()
    if from_version:
        var left_version = from_version.value().copy()
        var left = List[String]()
        var unread = Optional[String]()
        try:
            left = left_run(ctx, service, left_version)
        except why:
            unread = Optional[String](why^)
        if unread:
            ctx.log(
                "force of "
                + service.as_str()
                + ": the manifest of "
                + left_version
                + " cannot be read ("
                + unread.value()
                + "); only the target's active run units are stopped"
            )
        for unit in left:
            _add_unit(units, unit)
    var control = ctx.ports.units_port()
    for unit in target_run:
        var active = False
        try:
            active = control.is_active(unit)
        except:
            active = False
        if active:
            _add_unit(units, unit)
    for unit in units:
        try:
            control.stop_unit(unit)
        except error:
            raise String(error)


def left_run[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, version: String) raises String -> List[String]:
    """The `run` units of the manifest of `version` of `service`, read from its version directory."""
    var parsed: Version
    try:
        parsed = Version.parse(version)
    except bad:
        raise String(bad)
    var dir = ctx.dirs.packages + "/" + service.as_str() + "/" + parsed.as_str()
    var expected = Expected(service.copy(), parsed.copy(), Platform.current())
    try:
        var read = manifest_of(dir, expected, ctx.own_version)
        return read.run.copy()
    except refused:
        raise String(refused)


def start[P: DaemonPorts](ctx: Ctx[P], run: List[String]) raises String:
    """Steps 14 and 15: starts each of `run`, then asks after them until one has been seen active (the run set is live), every
    `FORCE_POLL_SECS` on the daemon's clock, within `force_start_secs` of the start; then watches the units seen active for
    `force_settle_secs`, starting one that stops once more (`builtin_wait.start_and_settle`). An answer that is an error counts
    as not active. The error names the unit and what was seen."""
    start_and_settle(
        ctx.ports.units_port(),
        ctx.ports.clock_port(),
        run,
        ctx.config.bounds.force_start_secs,
        "force_start_secs",
        ctx.config.bounds.force_settle_secs,
    )
