# =============================================================================
# boot.mojo -- the start pass: step records against the boot id, unfinished updates run to a verdict, watchers restarted.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/boot.rs, lines 526-812 (the `impl Daemon` of the start pass). `boot_pass_into` does steps 1
# to 7 of the module's list in this order: every step record is read (a record that cannot be read, is newer, or names another service
# holds its service, and the other services go on); the host's boot is told from the boot id; each record is resumed for its cell of
# the table and rewritten when it changed; the boot id is written once every record has been read under it; the uninstalls a
# tombstone left are resumed; a force under way runs again from the top of its record; each unfinished update runs to its verdict
# (`run_update`), and the post-success watchers restart (`restart_watcher`). `after_boot` then starts the run units, runs the `boot`
# step of each service whose update is not unfinished or held, and sends the readiness notice exactly once.
#
# Deviations from the Rust:
#   * `impl Daemon` is free functions over `Daemon[P]` (the module header of `ctx` and API_startup A1): the Rust `self.x(..)` is `x(daemon, ..)`;
#     `Daemon::ctx()` is the field `daemon.ctx`. The run-unit functions of `run_units` take the `Ctx[P]`.
#   * `Result<_, BootError>` is `raises BootError`; the closure `stop: &dyn Fn(WriteStep) -> bool` is a `WriteGate` (`files`).
#   * The pairs and triples of the Rust walk (`Vec<(ServiceName, Record)>`, ...) are three small structs: `_Loaded`, `_Unfinished`,
#     `_Forced`. `BTreeMap` iteration is the sorted list `service_dirs` gives.
#   * The tests' `run_update` / `restart_watcher` / `halt_changed` are the module's functions of the same names (the Rust methods were
#     private to the crate).
#   * Thread bodies hold `Ctx[P]` only: `ctx.start_watcher` builds the watcher's own state, so no thread holds a `Daemon`.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Verdict
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.force import ForceRecord
from hostkeeper_steps.order import REASON_ARTIFACT_CHANGED
from hostkeeper_steps.record import Finished, Loaded, Record, State
from hostkeeper_steps.record_store import RecordError
from hostkeeper_steps.resume import ResumeAction, resume

from hostkeeper_daemon.alerts import (
    ALERT_ARTIFACT_CHANGED,
    ALERT_BOOT_STEP,
    ALERT_JOURNAL,
    ALERT_START,
    ALERT_UNSTOPPABLE,
)
from hostkeeper_daemon.boot_error import BootError
from hostkeeper_daemon.boot_id import boot_changed, commit_boot_stopping
from hostkeeper_daemon.boot_rebuild import NotRebuilt, Rebuilt, forced, journal, ran, rebuild
from hostkeeper_daemon.boot_step import Caller, NotRun, failed_exit
from hostkeeper_daemon.boot_step import run as run_boot_step
from hostkeeper_daemon.boot_types import BootReport, BootStep, Outcome, ReadyResult, ServiceBoot, Stage
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.files import WriteGate
from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.locks import ServiceGuard
from hostkeeper_daemon.notify import ReadyNotifier
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.run_units import start_run_units
from hostkeeper_daemon.uninstall import resume_all
from hostkeeper_daemon.verbs_force import resume as resume_force
from hostkeeper_daemon.watchers import WatchEnd


struct _Loaded(Copyable, Movable):
    """A service whose step record was read, and the record."""

    var service: ServiceName
    var rec: Record

    def __init__(out self, var service: ServiceName, var rec: Record):
        self.service = service^
        self.rec = rec^


struct _Unfinished(Copyable, Movable):
    """A service with an update to run (or a watcher to restart): its record as resumed, and its cell of the table."""

    var service: ServiceName
    var rec: Record
    var action: ResumeAction

    def __init__(out self, var service: ServiceName, var rec: Record, var action: ResumeAction):
        self.service = service^
        self.rec = rec^
        self.action = action^


struct _Forced(Copyable, Movable):
    """A service whose force is under way: its record and the force it holds."""

    var service: ServiceName
    var rec: Record
    var force: ForceRecord

    def __init__(out self, var service: ServiceName, var rec: Record, var force: ForceRecord):
        self.service = service^
        self.rec = rec^
        self.force = force^


def boot_pass[P: DaemonPorts](daemon: Daemon[P]) raises BootError -> BootReport:
    """The start pass: steps 1 to 7 of the module's list. Raises only when the state directory cannot be listed; everything that
    goes wrong for one service is in its entry of the report, and the other services go on."""
    var report = BootReport()
    boot_pass_into(daemon, report, WriteGate.never())
    return report^


def _read_records[
    P: DaemonPorts
](daemon: Daemon[P], mut report: BootReport) raises BootError -> List[_Loaded]:
    """Step 1: every service's step record read. A service whose record is absent, newer, corrupt, unreadable, or names another
    service is in the report with its outcome and is not returned; the others are, with their records."""
    ref ctx = daemon.ctx
    var state = ctx.dirs.state.copy()
    report.stages.append(Stage.READ_RECORDS)
    var names: List[ServiceName]
    try:
        names = service_dirs(state)
    except source:
        raise BootError(state, source)
    var loaded = List[_Loaded]()
    for i in range(len(names)):
        var rec = Optional[Record]()
        var outcome = Outcome.idle()
        try:
            var loaded_record = ctx.store(names[i]).load()
            if loaded_record.kind == Loaded.CURRENT:
                var found = loaded_record.record.take()
                # A record of another service is not this service's: it is held as corrupt.
                if found.service != names[i].as_str():
                    outcome = Outcome.corrupt("the step record names the service " + debug_str(found.service))
                else:
                    rec = Optional[Record](found^)
            elif loaded_record.kind == Loaded.NEWER:
                outcome = Outcome.record_newer(loaded_record.schema)
        except error:
            if error.kind == RecordError.CORRUPT:
                outcome = Outcome.corrupt(error.text)
            else:
                outcome = Outcome.unreadable(String(error))
        if rec:
            loaded.append(_Loaded(names[i].copy(), rec.take()))
            continue
        report.services.set(names[i].as_str(), ServiceBoot.of(Optional[ResumeAction](), outcome^))
    return loaded^


def _unsettled(report: BootReport) -> Bool:
    """Whether a record was not read, or not rewritten: the boot id must not be written over it."""
    var names = report.services.names()
    for i in range(len(names)):
        var kind = report.services.at(i).outcome.kind
        if kind == Outcome.UNREADABLE or kind == Outcome.JOURNAL_UNAVAILABLE:
            return True
    return False


def boot_pass_into[
    P: DaemonPorts
](daemon: Daemon[P], mut report: BootReport, gate: WriteGate) raises BootError:
    """`boot_pass` into `report`, the write of the boot id stopped where `gate` says, as a crash would. The stages are pushed in
    the order they run: `READ_RECORDS`, `WRITE_BOOT_ID`, `RESUME_UNINSTALLS`, `RUN_UPDATES`, `RESTART_WATCHERS`."""
    ref ctx = daemon.ctx
    var state = ctx.dirs.state.copy()
    var loaded = _read_records(daemon, report)
    var clock = ctx.ports.clock_port()
    var rebooted = boot_changed(state, clock)
    report.rebooted = rebooted
    var unfinished = List[_Unfinished]()
    # A force under way is not in the resume table: it runs again from the top of its record.
    var forces = List[_Forced]()
    for i in range(len(loaded)):
        var service = loaded[i].service.copy()
        var rec = loaded[i].rec.copy()
        if rec.force and not rec.force.value().verdict:
            var force = rec.force.value().copy()
            forces.append(_Forced(service^, rec^, force^))
            continue
        var resumed = resume(rec, rebooted, clock)
        var action = resumed.action.copy()
        var outcome = Outcome.idle()
        var written = True
        if resumed.changed:
            try:
                ctx.store(service).save(rec)
            except error:
                written = False
                outcome = journal(ctx, service, String(error))
        if written and action.kind != ResumeAction.NOTHING_FINISHED:
            unfinished.append(_Unfinished(service^, rec^, action^))
            continue
        report.services.set(service.as_str(), ServiceBoot.of(Optional[ResumeAction](action^), outcome^))
    report.stages.append(Stage.WRITE_BOOT_ID)
    # A record not read, or not rewritten, must be read as after a boot by the next start.
    var write_error = Optional[String]()
    if _unsettled(report):
        write_error = Optional[String](
            String(IoError.other("a step record could not be read or rewritten, so the old boot id is kept"))
        )
    else:
        try:
            commit_boot_stopping(state, clock, gate)
        except error:
            write_error = Optional[String](String(error))
    report.boot_id_written = not write_error
    if write_error:
        var why = "the boot id is not written: " + write_error.value()
        ctx.alert(String(ALERT_JOURNAL), why + "; no hook runs in this start")
        for i in range(len(unfinished)):
            var outcome = journal(ctx, unfinished[i].service, why)
            report.services.set(
                unfinished[i].service.as_str(),
                ServiceBoot.of(Optional[ResumeAction](unfinished[i].action.copy()), outcome^),
            )
        for i in range(len(forces)):
            var outcome = journal(ctx, forces[i].service, why)
            report.services.set(
                forces[i].service.as_str(), ServiceBoot.of(Optional[ResumeAction](), outcome^)
            )
        unfinished = List[_Unfinished]()
        forces = List[_Forced]()
    report.stages.append(Stage.RESUME_UNINSTALLS)
    if report.boot_id_written:
        resume_uninstalls(daemon, report)
    report.stages.append(Stage.RUN_UPDATES)
    for i in range(len(forces)):
        var reply = resume_force(ctx, forces[i].service, forces[i].rec.copy(), forces[i].force.copy())
        var outcome = forced(forces[i].service, reply)
        report.services.set(forces[i].service.as_str(), ServiceBoot.of(Optional[ResumeAction](), outcome^))
    var watch = List[_Unfinished]()
    for i in range(len(unfinished)):
        var outcome: Outcome
        if unfinished[i].action.kind == ResumeAction.WATCHER_RESTART:
            outcome = Outcome.watching()
        else:
            outcome = run_update(daemon, unfinished[i].service, unfinished[i].rec)
        if outcome.kind == Outcome.WATCHING:
            watch.append(unfinished[i].copy())
        else:
            report.services.set(
                unfinished[i].service.as_str(),
                ServiceBoot.of(Optional[ResumeAction](unfinished[i].action.copy()), outcome^),
            )
    report.stages.append(Stage.RESTART_WATCHERS)
    for i in range(len(watch)):
        var outcome = restart_watcher(daemon, watch[i].service, watch[i].rec)
        report.services.set(
            watch[i].service.as_str(), ServiceBoot.of(Optional[ResumeAction](watch[i].action.copy()), outcome^)
        )


def resume_uninstalls[P: DaemonPorts](daemon: Daemon[P], mut report: BootReport):
    """The uninstalls a tombstone in `placed.json` left unfinished, resumed before any update (design section 4.7), each reply the
    service's outcome."""
    var replies = resume_all(daemon.ctx)
    for i in range(len(replies)):
        ref service = replies[i].service
        ref reply = replies[i].reply
        var outcome: Outcome
        if reply.kind == Reply.FINISHED:
            outcome = Outcome.uninstall(Finished(reply.verdict.copy(), reply.reason.copy()))
        else:
            var refusal = Refusal.BUSY
            var asked = reply.refusal()
            if asked:
                refusal = asked.value()
            outcome = Outcome.interrupted(
                refusal, "service=" + service.as_str() + ": the uninstall did not finish: " + String(reply)
            )
        report.services.set(service.as_str(), ServiceBoot.of(Optional[ResumeAction](), outcome^))


def run_update[P: DaemonPorts](daemon: Daemon[P], service: ServiceName, rec: Record) -> Outcome:
    """Runs the unfinished update `rec` holds to its verdict, or to the post-success watcher."""
    ref ctx = daemon.ctx
    var rebuilt: Rebuilt
    try:
        rebuilt = rebuild(ctx, service, rec)
    except not_rebuilt:
        if not_rebuilt.kind == NotRebuilt.CHANGED:
            return halt_changed(daemon, service, rec, not_rebuilt.text)
        return Outcome.unresumable(not_rebuilt.text)
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take(service, rebuilt.package)
    except held:
        return Outcome.interrupted(
            Refusal.BUSY, "service=" + service.as_str() + ": locked by " + String(held.holder)
        )
    var end: WatchEnd
    var step = guard.step(ctx.step_lock)
    var runner = ctx.runner(service)
    try:
        end = WatchEnd.ok(runner[].run_until_watching(rebuilt.order))
    except error:
        end = WatchEnd.failed(error.copy())
    step^.release()
    var outcome = ran(ctx, service, end^)
    # The step could not be stopped: the service stays locked, and its record running.
    if outcome.kind == Outcome.INTERRUPTED and outcome.refusal == Refusal.UNSTOPPED:
        guard^.keep()
    else:
        guard^.release()
    return outcome^


def restart_watcher[P: DaemonPorts](daemon: Daemon[P], service: ServiceName, rec: Record) -> Outcome:
    """Starts the post-success watcher of the update `rec` holds."""
    try:
        var rebuilt = rebuild(daemon.ctx, service, rec)
        _ = daemon.ctx.start_watcher(service, rebuilt.order, rebuilt.package)
        return Outcome.watching()
    except not_rebuilt:
        if not_rebuilt.kind == NotRebuilt.CHANGED:
            return halt_changed(daemon, service, rec, not_rebuilt.text)
        return Outcome.unresumable(not_rebuilt.text)


def halt_changed[P: DaemonPorts](daemon: Daemon[P], service: ServiceName, rec: Record, why: String) -> Outcome:
    """Ends the update `rec` holds as the runner ends one whose release changed after it was verified: `Halt` with the reason
    `artifact_changed`, an alert. The unit of its step is stopped first, in case it runs."""
    ref ctx = daemon.ctx
    try:
        ctx.ports.launcher_port().stop(rec.unit(rec.step))
    except error:
        return Outcome.interrupted(Refusal.LAUNCHER_FAILED, "service=" + service.as_str() + ": " + String(error))
    ctx.alert(String(ALERT_ARTIFACT_CHANGED), "service=" + service.as_str() + ": " + why)
    var finished = Finished(Verdict.halt(), Optional[String](String(REASON_ARTIFACT_CHANGED)))
    var halted = rec.copy()
    halted.state = State.finished(finished.verdict, finished.reason)
    try:
        ctx.store(service).save(halted)
    except error:
        return journal(ctx, service, String(error))
    return Outcome.finished_with(finished^)


def after_boot[
    P: DaemonPorts, N: ReadyNotifier
](daemon: Daemon[P], mut report: BootReport, notifier: N):
    """After the start pass: the `boot` step of every service with a package directory whose update is not unfinished or held,
    from `current`, one after another; then the readiness notice, exactly once."""
    ref ctx = daemon.ctx
    start_run_units(ctx, report)
    report.stages.append(Stage.BOOT_STEPS)
    var names = List[ServiceName]()
    try:
        names = service_dirs(ctx.dirs.packages)
    except error:
        ctx.alert(
            String(ALERT_START), "the package directory cannot be listed, so no boot step runs: " + String(error)
        )
    var written = report.boot_id_written
    for i in range(len(names)):
        var at = report.services.entry_or_idle(names[i].as_str())
        var entry = report.services.at(at)
        var free = entry.outcome.kind == Outcome.IDLE or entry.outcome.kind == Outcome.FINISHED
        if written and free:
            entry.boot_step = boot_step_of(daemon, names[i])
        else:
            entry.boot_step = BootStep.held()
        report.services.put_at(at, entry^)
    report.stages.append(Stage.READY)
    var sent = ReadyResult(True, String())
    try:
        notifier.ready()
    except error:
        sent = ReadyResult(False, String(error))
        ctx.alert(String(ALERT_START), "the readiness notice was not sent: " + sent.error)
    report.ready = Optional[ReadyResult](sent^)


def _failed[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, why: String) -> BootStep:
    """A `boot` step that failed: an alert, and the step's end."""
    ctx.alert(String(ALERT_BOOT_STEP), "service=" + service.as_str() + ": " + why)
    return BootStep.failed(why)


def boot_step_of[P: DaemonPorts](daemon: Daemon[P], service: ServiceName) -> BootStep:
    """The `boot` step of `service`, run and judged (`boot_step.run`). A unit that could not be stopped keeps the service locked
    for the life of the daemon (`unstoppable_unit`)."""
    ref ctx = daemon.ctx
    try:
        var ended = run_boot_step(ctx, service, Caller.START)
        if not ended:
            return BootStep.not_run()
        ref done = ended.value()
        if done.code and done.code.value() == 0:
            return BootStep.succeeded()
        return _failed(ctx, service, failed_exit(done))
    except not_run:
        if not_run.kind == NotRun.FAILED:
            return _failed(ctx, service, not_run.why)
        if not_run.package:
            try:
                var guard = ctx.locks.take(service, not_run.package.value())
                guard^.keep()
            except:
                pass
        ctx.alert(String(ALERT_UNSTOPPABLE), "service=" + service.as_str() + ": " + not_run.why)
        return _failed(ctx, service, not_run.why)
