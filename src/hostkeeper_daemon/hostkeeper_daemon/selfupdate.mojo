# =============================================================================
# selfupdate.mojo -- the update of hostkeeper itself: an `update`, an `install` or a `force_rollback` of the service `hostkeeper`.
# =============================================================================
#
# The port of the order path of crates/hostkeeper-daemon/src/selfupdate.rs (lines 249-510): `run`, its `steps`, `below_installer`,
# `activate_waiting`, `activated`, `follow_refusal`, `waiting_for`, `others_idle` and `unfinished_other`
# (docs/design/hostkeeper-design.md, section 6.6; docs/design/two-programs.md, 4.3; docs/design/packages-native.md, 10.4). The
# constants and the pure rules (`judge`, `release_binary`, `binary_dir`, ...) are `selfupdate_consts`, the leaf below `ctx`; the
# start's settlement (`settle_self_update`, `activate_own_package`) is `selfupdate_start`. `executor` is the one importer.
#
# Under the service's lock, in this order (the tests pin it): the held halt; the step record; the local list of bad versions
# (an order for a version on it runs nothing and is answered `Failed` after the commit, class release, `self_update_fallback`);
# a wait for the restart (a resend is answered `Deferred` `awaiting_restart`, any other order `busy`); a wait for the `activate`
# of the own package (an order for that version runs it again, any other is `busy`); the try rules; the step record of every
# other service (`busy` while any holds an unfinished update); a release older than an installer of what the host holds
# (`rollback_below_installer`); the checks and the package; the step lock; the release judged; the hook's steps through the
# step runner, which holds the success back; and the follow-on, which stages the new binary, points `next` at it, records the
# wait and asks the daemon to exit with status 0 (`Restart`). The step lock is released only after the hand-over.
#
# Deviations from the Rust:
#   * `update::locked(ctx, verb, order, |guard| steps(...))` is two calls (`take_package`, `settle_guard` of `verbs_update`)
#     around `_steps`; the `Result<Reply, Reply>` of `steps` is `raises Reply -> Reply` and `unwrap_or_else(|r| r)` a `try`.
#   * The `&dyn Fn(&ServiceName) -> Result<Loaded, RecordError>` of `unfinished_other` is the trait `StepRecordLoader`;
#     `_CtxLoader[P]` is the one the order path passes.
#   * `Daemon::settle_self_update` and `Daemon::activate_own_package` are free functions of `selfupdate_start`, not here.
#   * The seam of the step-lock test (`StoreSeam.PARKING`, held at the first write of the record of hostkeeper, which the Rust
#     does in a hook of the record store's crash gate) is run here: `_park` holds the order, under the step lock, just before the
#     steps run (the first write of the record), and `_note_waiting` notes `awaiting` once the record that waits for the restart is
#     written. The seam holds one order: a second order of hostkeeper through here would wait for a second release.
#   * The `_step` guards of the Rust (`let _step = ...`) are released explicitly as the last use of the value (`step^.release()`),
#     where Mojo would end them at their last use; an early return drops the guard, which releases it.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Class, Phase, Verdict, VerdictKind
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_steps._sys import IoError, read_text
from hostkeeper_steps.artifact import ArtifactError
from hostkeeper_steps.bad import BadVersions
from hostkeeper_steps.layout import Layout, SelfUpdateError
from hostkeeper_steps.record import (
    AwaitingRestart,
    Finished,
    Loaded,
    PendingActivate,
    REASON_SELF_UPDATE_FALLBACK,
    State,
)
from hostkeeper_steps.record_store import RecordError
from hostkeeper_steps.selfupdate import FollowOn, follow_on

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.locks import ServiceGuard
from hostkeeper_daemon.order_types import SELF_SERVICE, Hooked, HookedVerb
from hostkeeper_daemon.own_package import activate_pending
from hostkeeper_daemon.own_package_rules import (
    DEFER_SECS,
    REASON_ACTIVATE_PENDING,
    OwnActivate,
    deferred,
)
from hostkeeper_daemon.ports import DaemonPorts, StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.rollback_floor import REASON_ROLLBACK_BELOW_INSTALLER, below
from hostkeeper_daemon.selfupdate_consts import (
    ALERT_SELF_UPDATE,
    REASON_AWAITING_RESTART,
    REASON_PROTOCOL_UNSUPPORTED,
    REASON_SELF_BINARY_MISSING,
    Judgement,
    binary_dir,
    fallback_verdict,
    judge,
    release_binary,
)
from hostkeeper_daemon.verbs_prepare import prepare
from hostkeeper_daemon.verbs_update import answer, interrupted, last_record, ran, settle_guard, take_package


def _awaiting_restart(resent: Bool) -> Reply:
    """The answer while the new binary has not run: `Deferred` `awaiting_restart`; `resent` for the order's own resend."""
    return Reply.finished(
        Verdict.deferred(Optional[UInt64]()), Optional[String](String(REASON_AWAITING_RESTART)), resent
    )


def _failed(class_: Class, reason: String) -> Reply:
    """The reply of a self-update refused before anything was staged or written: `Failed` before the commit."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason.copy()), False)


def run[P: DaemonPorts](ctx: Ctx[P], verb: HookedVerb, var order: Hooked) -> Reply:
    """An `update`, an `install` or a `force_rollback` (`verb`) of the service `hostkeeper`, under its lock: a lock held by
    another order answers as `verbs_update.while_held` does; a reply that says `UNSTOPPED` keeps the lock for good."""
    var hold: ServiceGuard
    try:
        hold = take_package(ctx, verb, order)
    except held:
        return held^
    var reply: Reply
    try:
        reply = _steps(ctx, verb, order, hold)
    except refused:
        reply = refused^
    return settle_guard(hold^, reply^)


def _steps[P: DaemonPorts](ctx: Ctx[P], verb: HookedVerb, order: Hooked, hold: ServiceGuard) raises Reply -> Reply:
    """The steps of a self-update, in the order of the module's list; an `Err` of the Rust is the raised reply."""
    var service = order.service.copy()
    var version = order.version.as_str()
    try:
        _ = ctx.halts.get(service)
    except e:
        raise Reply.refused(Refusal.HALT_UNREADABLE, String(e))
    var last = last_record(ctx, service)
    var bad: BadVersions
    try:
        bad = BadVersions.load(ctx.service_dir(service))
    except e:
        raise Reply.refused(Refusal.BAD_VERSIONS_UNREADABLE, String(e))
    if bad.contains(version):
        return Reply.finished(
            fallback_verdict(), Optional[String](String(REASON_SELF_UPDATE_FALLBACK)), True
        )
    if last and last.value().progress.awaiting_restart:
        return _waiting_for(last.value().progress.awaiting_restart.value(), version)
    if last and last.value().progress.activate:
        return _activate_waiting(ctx, hold, service, last.value().progress.activate.value(), version)
    var replied = answer(verb, order, last)
    if replied:
        return replied.take()
    _others_idle(ctx, service)
    var placed = _below_installer(ctx, version)
    var prepared = prepare(ctx, verb, order, last)
    try:
        make_private(ctx.service_dir(service))
    except e:
        raise Reply.refused(Refusal.STORE_FAILED, String(e))
    var runner = ctx.runner(service)
    var step = hold.step(ctx.step_lock)
    _others_idle(ctx, service)
    var binary = release_binary(prepared.entry)
    try:
        _ = prepared.dir.check(binary)
    except error:
        if error.kind == ArtifactError.BAD_HOOK_PATH or error.kind == ArtifactError.HOOK_MISSING:
            return _failed(Class.RELEASE, String(REASON_SELF_BINARY_MISSING))
        # The tree cannot be read now, or is not the one verified: nothing runs from it.
        raise Reply.refused(Refusal.RELEASE_UNREADABLE, String(error))
    var running = String(ctx.own_version)
    if judge(ctx.own_version, version) == Judgement.UNSUPPORTED:
        return _failed(Class.RELEASE, String(REASON_PROTOCOL_UNSUPPORTED))
    var finished: Finished
    _park(ctx.stores, service)
    try:
        finished = runner[].run(prepared.update)
    except error:
        return interrupted(error)
    var layout = Layout.new(binary_dir(ctx.dirs.state))
    try:
        make_private(layout.dir())
    except e:
        raise Reply.refused(Refusal.STORE_FAILED, String(e))
    var store = ctx.store(service)
    var order_id = order.order_id.copy()
    # `placed.json` as the rollback's check read it: only this order, under the service's lock, changes hostkeeper's installer.
    var left = deferred(True, placed)
    if running == version and left and finished.verdict.kind == VerdictKind.SUCCEEDED:
        # The version that runs needs no restart: its package is activated now, the record waiting for it first so that a crash
        # in between is resumed by the next start. The runner held the success back, so the record holds this update unfinished.
        try:
            _ = store.pend_activate(version, finished.verdict.promotion_pending, order_id)
        except e:
            raise Reply.refused(Refusal.STORE_FAILED, String(e))
        var done = _activated(ctx, service)
        step^.release()
        return done^
    var reply: Reply
    try:
        var follow = follow_on(finished, store, layout, running, version, prepared.dir, binary, order_id)
        if follow == FollowOn.RESTART:
            _note_waiting(ctx.stores)
            ctx.restart.request()
            reply = _awaiting_restart(False)
        else:
            reply = ran(finished)
    except error:
        reply = Reply.interrupted(_follow_refusal(error), String(error))
    # The step lock is released only after the hand-over, so a step of another service that waits for it starts after it.
    step^.release()
    return reply^


def _park(stores: StoreSeam, service: ServiceName):
    """The seam that parks the first write of the record of `service`: the order waits here, under the step lock, until the
    test releases it."""
    if stores.kind == StoreSeam.PARKING and stores.service == service.as_str() and stores.first_write:
        stores.first_write.value().park()


def _note_waiting(stores: StoreSeam):
    """The seam that parks notes `awaiting` once the record the seam looks at holds the wait for the restart."""
    if stores.kind != StoreSeam.PARKING or not stores.log:
        return
    try:
        if read_text(stores.record_path).find("awaiting_restart").or_else(-1) >= 0:
            stores.log.value().add("awaiting")
    except:
        pass


def _below_installer[P: DaemonPorts](ctx: Ctx[P], version: String) raises Reply -> PlacedRecord:
    """A rollback of hostkeeper below an installer of what the host holds (`rollback_floor.below`): `Failed` before the commit,
    of class release, `REASON_ROLLBACK_BELOW_INSTALLER`, with nothing staged; `placed.json` that cannot be read refuses the order
    (`store_failed`). Otherwise `placed.json` as it read it."""
    var record: PlacedRecord
    try:
        record = ctx.placer().store().load()
    except e:
        raise Reply.refused(Refusal.STORE_FAILED, String(e))
    var why = below(record, ctx.own_version, version)
    if why:
        ctx.alert(String(ALERT_SELF_UPDATE), "service=" + String(SELF_SERVICE) + ": " + why.value())
        raise _failed(Class.RELEASE, String(REASON_ROLLBACK_BELOW_INSTALLER))
    return record^


def _activate_waiting[
    P: DaemonPorts
](
    ctx: Ctx[P], hold: ServiceGuard, service: ServiceName, pending: PendingActivate, version: String
) raises Reply -> Reply:
    """The answer while the `activate` of hostkeeper's own package at `pending.version` waits: an order for that version tries it
    again now, under the step lock, and is answered with how it went; any other is `busy`."""
    if pending.version != version:
        raise Reply.refused(
            Refusal.BUSY,
            String(SELF_SERVICE) + " waits for the activate of its package " + pending.version,
        )
    var step = hold.step(ctx.step_lock)
    var out = _activated(ctx, service)
    step^.release()
    return out^


def _activated[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Reply:
    """The `activate` of hostkeeper's own package the record waits for, run now, as the reply of the order: its verdict, or
    `Deferred` `REASON_ACTIVATE_PENDING` while it is to be tried again."""
    var deferred_reply = Reply.finished(
        Verdict.deferred(Optional[UInt64](DEFER_SECS)), Optional[String](String(REASON_ACTIVATE_PENDING)), False
    )
    var out = activate_pending(ctx, service)
    if not (Bool(out) and out.value().kind == OwnActivate.ENDED):
        return deferred_reply^
    # The verdict as the record now holds it, the promotion it kept included.
    var loaded: Loaded
    try:
        loaded = ctx.store(service).load()
    except:
        return deferred_reply^
    if loaded.kind == Loaded.CURRENT:
        var rec = loaded.record.take()
        if rec.state.kind == State.FINISHED:
            return Reply.finished(rec.state.verdict.copy(), rec.state.reason.copy(), False)
    return deferred_reply^


def _follow_refusal(error: SelfUpdateError) -> Refusal:
    """The token of a follow-on that stopped: the release changed or cannot be read (`package_failed`), the binary directory
    could not be changed (`link_failed`), and the record or the list of bad versions could not be used (`store_failed`). A resend
    runs it again."""
    if error.kind == SelfUpdateError.ARTIFACT:
        return Refusal.PACKAGE_FAILED
    if error.kind == SelfUpdateError.IO:
        return Refusal.LINK_FAILED
    return Refusal.STORE_FAILED


def _waiting_for(awaiting: AwaitingRestart, version: String) raises Reply -> Reply:
    """The answer while the update to `awaiting.version` waits for the restart: `Deferred` `awaiting_restart` to its own order,
    `busy` to any other."""
    if awaiting.version == version:
        return _awaiting_restart(True)
    raise Reply.refused(Refusal.BUSY, String(SELF_SERVICE) + " waits for its restart into " + awaiting.version)


trait StepRecordLoader(Copyable, Movable, Deinitable):
    """How a service's step record is read (the `load` closure of `unfinished_other`)."""

    def load_record(self, service: ServiceName) raises RecordError -> Loaded:
        """The step record of `service` as it reads."""
        ...


struct _CtxLoader[P: DaemonPorts](StepRecordLoader, Copyable, Movable):
    """The loader of the order path: the step record store the context makes for the service."""

    var ctx: Ctx[Self.P]

    def __init__(out self, ctx: Ctx[Self.P]):
        self.ctx = ctx.copy()

    def load_record(self, service: ServiceName) raises RecordError -> Loaded:
        return self.ctx.store(service).load()


def _others_idle[P: DaemonPorts](ctx: Ctx[P], own: ServiceName) raises Reply:
    """Nothing when no service but `own` has an unfinished update in its step record; `busy` naming the first that has, or whose
    record cannot be read, or when the records cannot be listed."""
    var detail: Optional[String]
    try:
        detail = unfinished_other(ctx.dirs.state, own.as_str(), _CtxLoader[P](ctx))
    except e:
        raise Reply.refused(Refusal.BUSY, "the step records cannot be listed: " + String(e))
    if detail:
        raise Reply.refused(Refusal.BUSY, detail.value())


def _unfinished(loaded: Loaded) -> Optional[String]:
    """Why the record `loaded` is an unfinished update; none for an absent record or a finished one."""
    if loaded.kind == Loaded.NEWER:
        return Optional[String](String("written by a newer daemon"))
    if loaded.kind == Loaded.CURRENT and Bool(loaded.record):
        var kind = loaded.record.value().state.kind
        if kind == State.PENDING:
            return Optional[String](String("pending"))
        if kind == State.RUNNING:
            return Optional[String](String("running"))
        if kind == State.DONE:
            return Optional[String](String("between two steps"))
    return Optional[String]()


def unfinished_other[
    S: StepRecordLoader
](state: String, own: String, load: S) raises IoError -> Optional[String]:
    """The first service of the state directory `state` but `own` whose step record, as `load` reads it, holds an unfinished
    update (or cannot be read), in the words of the refusal; none when there is none. Raises when the records cannot be listed.
    The rule of the self-update order (`run`)."""
    var names = service_dirs(state)
    for i in range(len(names)):
        if names[i].as_str() == own:
            continue
        var unfinished = Optional[String]()
        try:
            unfinished = _unfinished(load.load_record(names[i]))
        except:
            unfinished = Optional[String](String("unreadable"))
        if unfinished:
            return Optional[String](
                "the step record of "
                + names[i].as_str()
                + " is "
                + unfinished.value()
                + ": "
                + String(SELF_SERVICE)
                + " updates itself only while no other update is unfinished"
            )
    return Optional[String]()
