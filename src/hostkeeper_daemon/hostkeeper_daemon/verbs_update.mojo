# =============================================================================
# verbs_update.mojo -- `update`, and through the same path `force_rollback` and `install`: a hooked order (design section 5.2).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/update.rs lines 1-247 and 541-570, of install.rs and of force_rollback.rs.
#
# In order: the service's lock, never waited for (another package's order is `busy`, the same package's a resend that runs
# nothing); the held halt generation, which must read; the step record and the try rules (`checks.try_rule`); where the service
# is in its life (`checks.installed_rule`: nothing while it is being uninstalled, `install` only with no release installed,
# `update` and `force_rollback` only with one); an `update` below the running version is refused; the order's entry, which it
# must carry (`order_invalid` otherwise), judged by `entry.check` (nothing is fetched for an entry that fails); the version
# staged by the entry's installer (`Repository.stage`), outside the step lock; its manifest, read from its `target.json` for the
# order's service and version and this daemon's version; the release it replaces, none for an `install`; then the step lock and
# `StepRunner.run()`, whose verdict is the reply (`verbs_prepare` makes the checks from the entry on). Every refusal before the
# runner writes nothing. An order that ends `Succeeded`, `promotion_pending` or not, confirms its switch: under its locks, before
# a pending promotion is watched, the service's package directory is pruned to what the host keeps (`prune_confirm`): `current`,
# `previous`, the pin and the newest `--keep-versions` others, keeping the order's target. A resend answered from the record
# prunes nothing.
#
# An `install` is the update path with no previous release: no `updater.previous_*` key in the params file and no
# `previous_digest` in the step record. The exception is an `install` of a package the host's package manager already has and
# `placed.json` does not record: it is adopted (`repository`, "adoption"), and the order replaces the installed version, so it has
# a previous release, which a failure puts back. The runner's switch (`place.hooked_switch`) installs the package and points
# `current` at it immediately before `cutover`; before `rollback` it takes an install off the host, and puts an update back on
# the release it replaced.
#
# Deviations from the Rust:
#   * `locked(ctx, verb, order, |guard| steps(..))` is two functions the self-update calls the same way: `take_package` (the
#     lock, the first half) and `settle_guard` (what is done with it, the second half); `hooked` is the two around `steps`.
#   * `Result<Reply, Reply>` is `raises Reply -> Reply`: a raised reply is the reply.
#   * `install` and `force_rollback` (install.rs and force_rollback.rs) are here, each a call of `hooked`.
#   * `steps` holds the step lock to its end by ending its guard explicitly (`step^.release()`): Mojo ends a value after its last
#     use, not at the end of the scope. An early return before the lock is taken needs no release.
#   * `answer`'s `last` and `forgets_halt`'s `last` are `Optional[Record]`, where Rust has `Option<&Record>`.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import VerdictKind
from hostkeeper_install.repository_outcome import DRIFT_REPAIRED
from hostkeeper_steps.order import RunError
from hostkeeper_steps.record import Finished, Loaded, Record, State
from hostkeeper_steps.record_store import RecordError

from hostkeeper_daemon.checks import OrderKey, TryRule, same_package, try_rule
from hostkeeper_daemon.ctx import Ctx, DaemonRunner
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.installed import CURRENT, linked_version, tombstoned
from hostkeeper_daemon.locks import Held, Holder, Package, ServiceGuard
from hostkeeper_daemon.order_types import Hooked, HookedVerb
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.prune_confirm import confirmed_switch
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.verbs_clear_halt import lift
from hostkeeper_daemon.verbs_prepare import Prepared, prepare


def run[P: DaemonPorts](ctx: Ctx[P], order: Hooked) -> Reply:
    """`update`: refused below the running version, and for a service with no release installed."""
    return hooked(ctx, HookedVerb.UPDATE, order)


def install[P: DaemonPorts](ctx: Ctx[P], order: Hooked) -> Reply:
    """`install`: add a service the coordinator assigned, by the update path with no previous version (design sections 4.1 and
    5.7, step 6). It is refused for a service that has a release installed (`already_installed`) and while the service's
    uninstall is unfinished (`uninstalling`). A first install whose `rollback` declines with `no_previous_release` ends `Failed`
    with that reason, never in a halt, and the service is absent again, so that a later order is accepted. A package the host's
    package manager already has, which hostkeeper did not install, is no first install: it is adopted and the order is an update
    from the installed version, so its failure puts that version back and never removes it."""
    return hooked(ctx, HookedVerb.INSTALL, order)


def force_rollback[P: DaemonPorts](ctx: Ctx[P], order: Hooked) -> Reply:
    """`force_rollback`: a hooked update to any version, lower ones included (design section 4.1). It is `update` without the
    refusal below the running version. The service `hostkeeper` never gets here: it is handed back to the version by its own
    path (`selfupdate`)."""
    return hooked(ctx, HookedVerb.FORCE_ROLLBACK, order)


def hooked[P: DaemonPorts](ctx: Ctx[P], verb: HookedVerb, order: Hooked) -> Reply:
    """A hooked order of `verb`: `steps` of `order` under its service's lock, taken for `verb` and the order's package and never
    waited for: another package's order is `busy`, the same package's a resend that runs nothing. A step that could not be
    stopped keeps the lock."""
    var guard: ServiceGuard
    try:
        guard = take_package(ctx, verb, order)
    except held:
        return held^
    var reply: Reply
    try:
        reply = steps(ctx, verb, order, guard)
    except refused:
        reply = refused^
    return settle_guard(guard^, reply^)


def take_package[P: DaemonPorts](ctx: Ctx[P], verb: HookedVerb, order: Hooked) raises Reply -> ServiceGuard:
    """The lock of the order's service, taken for `verb` and the order's package (the first half of `locked`). The raised reply is
    `while_held`'s: a resend of the order that holds the lock runs nothing, any other is `busy`."""
    var package = Package(verb, order.version, order.digest)
    try:
        return ctx.locks.take(order.service, package)
    except held:
        raise while_held(order.service, held, Holder.of_package(package))


def settle_guard(var guard: ServiceGuard, var reply: Reply) -> Reply:
    """What is done with the service's lock once `reply` is known (the second half of `locked`): a step that could not be stopped
    keeps it, and the service stays locked until `abort` clears it; any other reply lets it go. Returns `reply`."""
    var cause = reply.refusal()
    if cause and cause.value() == Refusal.UNSTOPPED:
        guard^.keep()
    else:
        guard^.release()
    return reply^


def while_held(service: ServiceName, held: Held, holder: Holder) -> Reply:
    """The answer to an order for a service whose lock is held: a resend of the order that holds it runs nothing, any other is
    `busy`."""
    if held.holder == holder:
        return Reply.running()
    return Reply.refused(Refusal.BUSY, service.as_str() + " is locked by " + String(held.holder))


def last_record[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply -> Optional[Record]:
    """The step record of a service, or the refusal of an order while it cannot be read."""
    var loaded: Loaded
    try:
        loaded = ctx.store(service).load()
    except e:
        if e.kind == RecordError.CORRUPT:
            raise Reply.refused(Refusal.RECORD_UNREADABLE, e.text)
        raise Reply.refused(Refusal.STORE_FAILED, String(e))
    if loaded.kind == Loaded.ABSENT:
        return Optional[Record]()
    if loaded.kind == Loaded.NEWER:
        raise Reply.refused(
            Refusal.RECORD_NEWER,
            "the step record of "
            + service.as_str()
            + " has schema "
            + String(loaded.schema)
            + ", newer than this daemon",
        )
    return loaded.record.take()


def steps[
    P: DaemonPorts
](ctx: Ctx[P], verb: HookedVerb, order: Hooked, guard: ServiceGuard) raises Reply -> Reply:
    """The steps of `order`, in the order of the module's list; a raised reply is the order's reply. The step lock is held from
    the runner's start to the end of the reply."""
    var service = order.service.copy()
    try:
        _ = ctx.halts.get(service)
    except e:
        raise Reply.refused(Refusal.HALT_UNREADABLE, String(e))
    var last = last_record(ctx, service)
    if forgets_halt(ctx, verb, order, last):
        last = last_record(ctx, service)
    var replied = answer(verb, order, last)
    if replied:
        return replied.take()
    var prepared = prepare(ctx, verb, order, last)
    try:
        make_private(ctx.service_dir(service))
    except e:
        raise Reply.refused(Refusal.STORE_FAILED, String(e))
    var runner = ctx.runner(service)
    var step = guard.step(ctx.step_lock)
    var reply: Reply
    try:
        reply = _run_locked(ctx, guard, service, order, prepared, runner)
    except refused:
        reply = refused^
    step^.release()
    return reply^


def _run_locked[
    P: DaemonPorts
](
    ctx: Ctx[P],
    guard: ServiceGuard,
    service: ServiceName,
    order: Hooked,
    prepared: Prepared,
    runner: ArcPointer[DaemonRunner[P]],
) raises Reply -> Reply:
    """The part of `steps` under the step lock: the adoption, the runner, the prune that confirms the switch."""
    if prepared.adoption:
        ref planned = prepared.adoption.value()
        ctx.repository().adopt_installed(planned.native, service, planned.adoption)
    # The runner stops where a pending promotion hands the record to the post-success watcher: the update has ended
    # `Succeeded` there, and its switch is confirmed before the watcher runs, so the prune never waits for the promotion. The
    # watcher then runs here, under the same locks, and its end is the reply.
    #
    # Only this update's own `activate` may make it `drift_repaired`: what an earlier force or a resumed update left is dropped.
    _ = ctx.repository().take_repaired(service)
    var ended: Finished
    try:
        ended = runner[].run_until_watching(prepared.update)
    except error:
        return repaired(ctx, service, interrupted(error))
    if ended.verdict.kind == VerdictKind.SUCCEEDED:
        var watching = ended.verdict.promotion_pending
        _ = confirmed_switch(ctx, guard, service, order.version)
        if watching:
            try:
                ended = runner[].run(prepared.update)
            except error:
                return repaired(ctx, service, interrupted(error))
            return repaired(ctx, service, ran(ended))
    return repaired(ctx, service, ran(ended))


def repaired[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, var reply: Reply) -> Reply:
    """`reply` with the reason `drift_repaired` when the update `Succeeded` with no reason of its own and its `activate` found the
    package at a version hostkeeper did not set and installed the desired one over it (packages-repositories.md section 4.4).
    The drift is taken either way, so a later update never reports it."""
    var drift = ctx.repository().take_repaired(service)
    if (
        reply.kind == Reply.FINISHED
        and reply.verdict.kind == VerdictKind.SUCCEEDED
        and not reply.reason
        and drift
    ):
        reply.reason = Optional[String](String(DRIFT_REPAIRED))
    return reply^


def forgets_halt[
    P: DaemonPorts
](ctx: Ctx[P], verb: HookedVerb, order: Hooked, last: Optional[Record]) raises Reply -> Bool:
    """Lifts the halt of an absent service from its step record: a `Finished{Halt}` record holds every other order of the
    service, but an `install` of a service that is absent (no release installed, not being uninstalled) has nothing left to
    protect: the halted order's own rollback took the package off the host, or it was removed by hand. The record is turned into
    the `halt_cleared` deferral and its held-halt file removed, as `clear_halt` does (`verbs_clear_halt.lift`), and the order goes
    on to the try rules and runs. A resend of the halted order itself (the same package and try) is still answered from the
    record, and a service that has a release installed stays halted. `True` when the record was cleared."""
    if not last:
        return False
    ref rec = last.value()
    var halted = rec.state.kind == State.FINISHED and rec.state.verdict.kind == VerdictKind.HALT
    var key = OrderKey(verb, order.version.copy(), order.digest.copy(), order.order_try)
    var resend = same_package(rec, key) and rec.order_try.or_else(0) == key.order_try
    if not halted or verb != HookedVerb.INSTALL or resend:
        return False
    # Not `Ctx.lifecycle`: the service's own lock is held here, which that reads as an order under way.
    var gone: Bool
    try:
        gone = tombstoned(ctx.placer(), order.service)
    except e:
        raise Reply.refused(Refusal.of_placed(e), String(e))
    var running = linked_version(ctx.dirs.packages, order.service, CURRENT)
    if gone or running:
        return False
    # The record was read as a halt under the service's lock, which this order holds: nothing else clears it first, so the clear
    # always lifts it, and the record is read again.
    try:
        _ = lift(ctx, order.service)
    except refused:
        raise Reply.refused(refused.refusal, refused.detail)
    ctx.log(
        "level=warn alert=halt_forgotten service="
        + order.service.as_str()
        + ": the step record held a halt, and the service is absent: the halt is lifted for the install of "
        + order.version.as_str()
    )
    return True


def answer(verb: HookedVerb, order: Hooked, last: Optional[Record]) raises Reply -> Optional[Reply]:
    """The try rules (`checks.try_rule`) for `order`, given the service's step record `last`: `Some` reply for a resend of an
    order that ended, answered from the record, `None` to run it, and the refusal otherwise."""
    var key = OrderKey(verb, order.version.copy(), order.digest.copy(), order.order_try)
    var rule = try_rule(last, key)
    if rule.kind == TryRule.RUN:
        return Optional[Reply]()
    if rule.kind == TryRule.ANSWER:
        ref finished = rule.answer.value()
        return Optional[Reply](Reply.finished(finished.verdict.copy(), finished.reason.copy(), True))
    var held = UInt64(0)
    if last:
        held = last.value().order_try.or_else(0)
    raise Reply.refused(
        rule.refusal.value(),
        verb.name()
        + " "
        + order.version.as_str()
        + " try "
        + String(order.order_try)
        + " of "
        + order.service.as_str()
        + "; the step record holds try "
        + String(held),
    )


def ran(finished: Finished) -> Reply:
    """The reply for a runner that ended with `finished`."""
    return Reply.finished(finished.verdict.copy(), finished.reason.copy(), False)


def interrupted(error: RunError) -> Reply:
    """The reply for a runner that stopped without a verdict: its error as a token, and its text."""
    var refusal = Refusal.INVALID_ORDER
    if error.kind == RunError.UNSTOPPED:
        refusal = Refusal.UNSTOPPED
    elif error.kind == RunError.LAUNCH:
        refusal = Refusal.LAUNCHER_FAILED
    elif error.kind == RunError.RECORD:
        refusal = Refusal.STORE_FAILED
    elif error.kind == RunError.UNREADABLE:
        refusal = Refusal.RELEASE_UNREADABLE
    elif error.kind == RunError.BUSY:
        refusal = Refusal.BUSY
    elif error.kind == RunError.RECORD_NEWER:
        refusal = Refusal.RECORD_NEWER
    elif error.kind == RunError.SWITCH:
        refusal = Refusal.LINK_FAILED
    return Reply.interrupted(refusal, String(error))
