# =============================================================================
# verbs_force.mojo -- `force`: the switch of a service to a version with no step of an update (design section 5.6, the host's half).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/force/mod.rs, lines 1-362 (`run`, `resume`, `fresh`, `resume_with`, `obtain`). No
# `prepare`, `cutover`, `verify`, `rollback` or `cleanup` runs, the step lock is never taken, and running work is cut: a force is
# the one sanctioned exception to "drains never cut work". The one step of the hook a force runs is the target's reconcile, its
# `[hook] boot` step, once `current` names the target and before its units start (step 13a of `verbs_force_switch`): what a
# daemon's start would run, told by `updater.after_force` that an update was stopped, so that the service and what its hook keeps
# are put right without a restart of the daemon.
#
# In order:
#
#   * Refused before any lock, fetch or write: the service `hostkeeper` (`self_service`: it updates itself by its own path); a
#     service whose first install is under way (`installing`) or whose uninstall is unfinished (`uninstalling`), by
#     `checks.force_allowed`; an order whose fields break their grammars, an empty or malformed digest included (refused as the
#     order is decoded, `verb`); a held halt generation or a step record that cannot be read; and the try rules
#     (`checks.try_rule_with` held to `Checks.for_force`): a resend of a force that ended is answered from its record,
#     `try_conflict` and `stale_try` are as for any order, and neither `busy` (for a hooked update of the service) nor `halted`
#     applies. A version below the running one is not refused: the host keeps no floor of its own. An order with no entry is
#     `order_invalid`: a version is staged from the entry alone. The order's entry is judged next by `entry.check`, as for any
#     order that names a package.
#   * Steps 1 to 3, before anything on the host changes (`obtain`): the version directory, staged by the entry's installer, or as
#     the host holds it when its tree still has its seal's digest and the seal names the order's package digest (the start pass's
#     resume, which has no entry); and its manifest read for the order's service and version and this daemon's version. A failure
#     is the verdict `Failed` before the commit with the reason the stage or the loader gives, and nothing is written.
#   * The standing halt: an order whose halt generation is greater than the held one lifts it as `clear_halt` does: a `Halt`
#     record cleared (`StepRunner.clear_halt`), then the held-halt file removed; a lower or equal one leaves the hold as it is,
#     and the force goes on.
#   * Steps 4 to 6 (`verbs_force_begin.locked`): a post-success watcher of the service is stopped; an unfinished hooked update in
#     the record is flagged `forced` under the record lock and the unit of its running step stopped by name (tried twice; then
#     the verdict `Failed`, `unstopped`, and nothing else changed); then the force waits, polling on the daemon's clock, for the
#     service's lock, which the update's runner yields once it has closed its record `forced_over`. A lock held for good by a step
#     that could not be stopped is taken over.
#   * Steps 7 to 18 under the service's lock only (`verbs_force_switch.run`): the force record, then the switch, each part
#     journaled in the record before the next begins, and the target's boot step before its units start.
#
# A force record with no verdict is the journal of a force under way. A resend of the same order, and the start pass (`resume`),
# run steps 7 to 16 again from its top with the recorded target: a resend stages it again from the entry only when its directory is
# gone or no longer whole; the start pass, whose record keeps no entry, needs the directory and fails the force `Failed` before the
# commit when it is gone.
#
# Deviations from the Rust:
#   * The Rust file is split over four modules (`verbs_force_target`, `verbs_force_switch`, `verbs_force_begin` and this one): a
#     module of Mojo imports only modules above it. `SELF_SERVICE` is `order_types`'s, `FORCE_POLL_SECS` is `builtin_wait`'s.
#   * `Result<X, Reply>` is `raises Reply -> X`; `Result<(), Reply>` is `raises Reply`.
#   * The Rust `fetch_failed` closure of `obtain` is the struct `ForceFetchFailed`, a `FetchFailed`.
#   * The checks of `run` before the lock is let go are one function (`_judged`) that borrows the guard, so the lock the force
#     holds (when it took it) stays held until they are over, as a Rust guard does; Mojo would destroy it at its last use.
#   * The Rust tuple `(Record, ForceRecord)` is a `Record` and a `ForceRecord`, and `(&Package, Option<&Entry>)` is a `Package`
#     and an `Optional[Target]`.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_proto.release import Target
from hostkeeper_steps.force import ForceRecord
from hostkeeper_steps.record import Record

from hostkeeper_daemon.checks import Checks, OrderKey, TryRule, try_rule_with
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.entry import check as check_entry
from hostkeeper_daemon.locks import Holder, Package, ServiceGuard
from hostkeeper_daemon.order_types import SELF_SERVICE, Forced, HookedVerb, PackageDigest
from hostkeeper_daemon.packages import PackageError
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_verdict import FetchFailed, Native, native_of_entry
from hostkeeper_daemon.verbs_force_begin import Journal, begin, lift_halt, lifecycle_check, locked, on_disk, read_manifest
from hostkeeper_daemon.verbs_force_switch import run as run_switch
from hostkeeper_daemon.verbs_force_target import (
    ForceTarget,
    ManifestClass,
    failed_before,
    force_reply,
    package_class,
)
from hostkeeper_daemon.verbs_update import last_record, while_held


struct ForceFetchFailed(FetchFailed, Copyable, Movable):
    """What a force answers a refusal of the package store with: the verdict `Failed` before the commit, with the class the
    error carries and the refusal's token (the Rust closure of `obtain`)."""

    def __init__(out self):
        pass

    def reply(self, error: PackageError) -> Reply:
        return failed_before(package_class(error), error.refusal().token())


def run[P: DaemonPorts](ctx: Ctx[P], order: Forced) -> Reply:
    """A `force`."""
    var service = order.package.service.copy()
    if service.as_str() == SELF_SERVICE:
        return Reply.refused(
            Refusal.SELF_SERVICE, service.as_str() + " updates itself by its own path, never by a force"
        )
    try:
        lifecycle_check(ctx, service)
    except refused:
        return refused^
    var held_halt: UInt64
    try:
        held_halt = ctx.halts.get(service)
    except error:
        return Reply.refused(Refusal.HALT_UNREADABLE, String(error))
    var package = Package(HookedVerb.FORCE, order.package.version.copy(), order.package.digest.copy())
    # The same force under way is a resend that runs nothing; another force is `busy`. A hooked order, or a step that could not
    # be stopped (a force's boot step among them), is stopped below, or its lock taken over. The record is read once the lock is
    # had, so that a resend arriving just as the force ends reads its verdict.
    var guard = Optional[ServiceGuard]()
    try:
        guard = Optional[ServiceGuard](ctx.locks.take(service, package.copy()))
    except held:
        if held.is_force() and not held.stuck:
            return while_held(service, held, Holder.of_package(package))
    var last: Optional[Record]
    try:
        last = _judged(ctx, order, guard)
    except reply:
        return reply^
    # The try rules let through a force record with no verdict only for this very order.
    if last and last.value().force and not last.value().force.value().verdict:
        var rec = last.take()
        var force = rec.force.value().copy()
        var taken: ServiceGuard
        try:
            taken = locked(ctx, service, package, guard^)
        except reply:
            return reply^
        return resume_with(ctx, taken^, service, rec^, force^, package, order.package.entry)
    return fresh(ctx, order, held_halt, package, guard^)


def _judged[
    P: DaemonPorts
](ctx: Ctx[P], order: Forced, guard: Optional[ServiceGuard]) raises Reply -> Optional[Record]:
    """The checks of a force that are made with the lock held, when it was had: the service's step record and the try rules
    over it, the order's entry, and the entry's checks. Returns the record. `guard` is borrowed, so that it is held until the
    checks are over."""
    ref service = order.package.service
    var last = last_record(ctx, service)
    var key = OrderKey(
        HookedVerb.FORCE,
        order.package.version.copy(),
        order.package.digest.copy(),
        order.package.order_try,
    )
    var rule = try_rule_with(last, key, Checks.for_force())
    if rule.kind == TryRule.ANSWER:
        ref ended = rule.answer.value()
        raise Reply.finished(ended.verdict.copy(), ended.reason.copy(), True)
    if rule.kind == TryRule.REFUSE:
        var held: UInt64 = 0
        if last:
            held = last.value().order_try.or_else(0)
        raise Reply.refused(
            rule.refusal.value(),
            "force "
            + order.package.version.as_str()
            + " try "
            + String(order.package.order_try)
            + " of "
            + service.as_str()
            + "; the step record holds try "
            + String(held),
        )
    # The entry of the order is judged before anything is staged; an order with none names no package this daemon can stage.
    if not order.package.entry:
        raise Reply.refused(
            Refusal.ORDER_INVALID,
            "the force of " + service.as_str() + " carries no entry to stage the version from",
        )
    check_entry(ctx.own_version, ctx.installers(), service, order.package.digest, order.package.entry.value())
    return last^


def resume[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, var rec: Record, var force: ForceRecord) -> Reply:
    """The start pass's resume of the force `rec` holds with no verdict (design section 6.5): steps 7 to 16 again from the top of
    the record, under the service's lock."""
    var version: Version
    try:
        version = Version.parse(force.target_version)
    except:
        return _names_nothing(service)
    var digest = PackageDigest.new(force.target_digest)
    if not digest:
        return _names_nothing(service)
    var package = Package(HookedVerb.FORCE, version^, digest.take())
    var held: ServiceGuard
    try:
        held = locked(ctx, service, package, Optional[ServiceGuard]())
    except reply:
        return reply^
    return resume_with(ctx, held^, service, rec^, force^, package, Optional[Target]())


def _names_nothing(service: ServiceName) -> Reply:
    """The refusal of a force record that names no version and digest to switch to."""
    return Reply.refused(
        Refusal.RECORD_UNREADABLE,
        "the force record of " + service.as_str() + " names no version and digest to switch to",
    )


def fresh[
    P: DaemonPorts
](
    ctx: Ctx[P],
    order: Forced,
    held_halt: UInt64,
    package: Package,
    var guard: Optional[ServiceGuard],
) -> Reply:
    """A force with no record of its own yet: steps 1 to 3, the halt, steps 4 to 6, then the switch."""
    ref service = order.package.service
    try:
        var target = obtain(ctx, service, order.package.version, order.package.digest, order.package.entry)
        if order.halt_generation > held_halt:
            lift_halt(ctx, service)
        var held = locked(ctx, service, package, guard^)
        var journaled = begin(ctx, Journal.of(order), target)
        return run_switch(ctx, held^, journaled.rec.copy(), journaled.force.copy(), target)
    except reply:
        return reply^


def resume_with[
    P: DaemonPorts
](
    ctx: Ctx[P],
    var guard: ServiceGuard,
    service: ServiceName,
    var rec: Record,
    var force: ForceRecord,
    package: Package,
    entry: Optional[Target],
) -> Reply:
    """The force under way that `rec` and `force` hold, to the version and digest of `package`, which the record names: steps 7
    to 16 again, its target read from its version directory, or fetched again under the checks of steps 1 to 3 when that
    directory is gone or no longer whole."""
    try:
        var target = obtain(ctx, service, package.version, package.digest, entry)
        return run_switch(ctx, guard^, rec^, force^, target)
    except reply:
        return reply^


def obtain[
    P: DaemonPorts
](
    ctx: Ctx[P],
    service: ServiceName,
    version: Version,
    digest: PackageDigest,
    entry: Optional[Target],
) raises Reply -> ForceTarget:
    """Steps 1 to 3: the package and its manifest. A version the entry's installer stages, or finds sealed on the host for the
    same entry, is used; with no entry (the start pass's resume) the version already on the host whole, under a seal of the
    order's digest, is, and one that is gone fails the force before anything on the host changes. Nothing changes but what the
    stage itself writes."""
    var native = Optional[Native]()
    if entry:
        native = native_of_entry(entry.value())
    var dir: String
    var tree_digest: String
    if native:
        # A native entry is staged, or found sealed for the same entry, by its installer.
        try:
            var staged = ctx.repository().stage_with(
                native.value(), service, version, entry.value(), ForceFetchFailed()
            )
            dir = staged.dir()
            tree_digest = staged.digest()
        except reply:
            raise force_reply(reply)
    else:
        var found = on_disk(ctx, service, version, digest)
        if not found:
            raise failed_before(ManifestClass(ManifestClass.ENVIRONMENT), Refusal.RELEASE_UNREADABLE.token())
        dir = found.value().dir.copy()
        tree_digest = found.value().tree_digest.copy()
    var both = read_manifest(ctx, service, version, dir)
    return ForceTarget(both.manifest.copy(), both.entry.copy(), tree_digest^)
