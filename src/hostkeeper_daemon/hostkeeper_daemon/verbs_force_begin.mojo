# =============================================================================
# verbs_force_begin.mojo -- what a force does before its switch: the lifecycle rule, the lock, the halt, the record it journals.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/force/mod.rs, the parts of lines 98-135 and 327-547 that neither `verbs_force`
# (`run`, `resume`, `fresh`, `resume_with`, `obtain`) nor `verbs_force_target` hold: `lifecycle_check`, `on_disk`,
# `read_manifest`, `lift_halt`, `locked` (steps 4 to 6), `stop_running`, `Journal` and `begin` (step 8's record). `verbs_activate`
# imports the same names (`hostkeeper activate` is a force root runs on the host).
#
# Deviations from the Rust:
#   * `Result<X, Reply>` is `raises Reply -> X`; the `(Record, ForceRecord)` that `begin` returns is the struct `Journaled`.
#   * `Journal` owns its fields (Rust borrows them from the order) and has the plain constructor `Journal(service, version,
#     digest, order_try, halt_generation, order_id)` `activate` uses beside `Journal.of(order)`.
#   * `locked` takes the guard as `Optional[ServiceGuard]` by value and returns the guard it holds; a guard it does not return
#     is let go of when it is dropped, as in Rust.
#   * `on_disk` returns `Optional[OnDisk]` (`verbs_force_switch.OnDisk`) where Rust returns `Option<(PathBuf, String)>`.
#   * `store_failed` takes anything that writes (Rust: `impl Display`).
# =============================================================================

from hostkeeper_config.manifest import Expected
from hostkeeper_config.names import ServiceName, Version
from hostkeeper_config.platform import Platform
from hostkeeper_hook import Class as HookClass, Phase, Step, Verdict
from hostkeeper_steps.force import ForcePhase, ForceRecord, ForceVerdict
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record import HookSel, Progress, Record, SCHEMA, State
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.alerts import ALERT_UNSTOPPABLE
from hostkeeper_daemon.builtin_wait import FORCE_POLL_SECS
from hostkeeper_daemon.checks import force_allowed
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.installed import CURRENT, Lifecycle, linked_version
from hostkeeper_daemon.locks import Holder, Package, ServiceGuard
from hostkeeper_daemon.order_types import Forced, PackageDigest
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.target_manifest import EntryAndManifest, entry_and_manifest
from hostkeeper_daemon.verbs_clear_halt import lift
from hostkeeper_daemon.verbs_force_switch import OnDisk
from hostkeeper_daemon.verbs_force_target import ForceTarget, ManifestClass, failed_before
from hostkeeper_daemon.verbs_update import last_record, while_held


def lifecycle_check[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply:
    """The lifecycle rule of a force (`checks.force_allowed`): a force of a service whose first install is under way, or whose
    uninstall is unfinished, is refused, and nothing changes. A `placed.json` that cannot be read refuses it too."""
    var lifecycle: Lifecycle
    try:
        lifecycle = ctx.lifecycle(service)
    except unread:
        raise Reply.refused(Refusal.of_placed(unread), String(unread))
    try:
        force_allowed(lifecycle)
    except refusal:
        raise Reply.refused(refusal, "force of " + service.as_str() + ": it is " + String(lifecycle))


def on_disk[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, version: Version, digest: PackageDigest) -> Optional[OnDisk]:
    """The version directory of `service` at `version`, and its tree digest, when the host holds it whole: its tree has the
    digest its seal holds (`Layout.check_tree`), and the seal names the package digest `digest`."""
    var layout = Layout.package(ctx.dirs.packages + "/" + service.as_str())
    try:
        layout.check_tree(version.as_str())
    except:
        return Optional[OnDisk]()
    # `check_tree` read and parsed the seal a moment ago: a seal that cannot be read or parsed now was changed since, and the
    # directory is not held whole.
    var bytes: List[UInt8]
    try:
        bytes = read_seal(layout.seal_path(version.as_str()))
    except:
        return Optional[OnDisk]()
    var seal: Seal
    try:
        seal = Seal.parse(Span(bytes))
    except:
        return Optional[OnDisk]()
    if seal.package_digest() == digest.as_str():
        return Optional[OnDisk](OnDisk(layout.version_path(version.as_str()), seal.tree_digest()))
    return Optional[OnDisk]()


def read_manifest[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, version: Version, dir: String) raises Reply -> EntryAndManifest:
    """The entry and the manifest of the version directory `dir`, read for `service` at `version` and this daemon's version. A
    refusal is `Failed` before the commit, with its class and token."""
    var expected = Expected(service.copy(), version.copy(), Platform.current())
    try:
        return entry_and_manifest(dir, expected, ctx.own_version)
    except error:
        raise failed_before(ManifestClass.of(error.class_()), Refusal.of_manifest(error).token())


def lift_halt[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply:
    """Lifts the standing halt of `service` as `clear_halt` does (`verbs_clear_halt.lift`): a `Halt` record cleared, then its
    held-halt file removed."""
    try:
        _ = lift(ctx, service)
    except refused:
        raise Reply.refused(refused.refusal, refused.detail)


def locked[
    P: DaemonPorts
](
    ctx: Ctx[P], service: ServiceName, package: Package, var guard: Optional[ServiceGuard]
) raises Reply -> ServiceGuard:
    """Steps 4 to 6, and the service's lock: a watcher of the service is stopped; then, until the lock is had, an unfinished
    hooked update is flagged and its running unit stopped, and the force waits on the daemon's clock for the update's runner to
    yield the lock. `guard` is the lock when the force already holds it."""
    _ = ctx.watchers.stop(service)
    var holder = Holder.of_package(package)
    var clock = ctx.ports.clock_port()
    while True:
        stop_running(ctx, service)
        if guard:
            return guard.take()
        try:
            return ctx.locks.take_over(service, package)
        except held:
            if held.is_force():
                raise while_held(service, held, holder)
        clock.sleep_secs(FORCE_POLL_SECS)


def stop_running[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply:
    """Flags an unfinished hooked update of `service` `forced`, and stops the unit of its running step by name. It is called at
    every poll while the force waits, so a unit the runner started just after a stop of its name is stopped at the next poll. A
    stop that fails is tried once more; when that one fails too, the force ends `Failed`, `unstopped`, with an alert."""
    var marked: Optional[Record]
    try:
        marked = ctx.store(service).mark_forced()
    except error:
        raise Reply.refused(Refusal.STORE_FAILED, String(error))
    if not marked:
        return
    ref rec = marked.value()
    if rec.state.kind != State.RUNNING:
        return
    var unit = rec.unit(rec.step)
    var launcher = ctx.ports.launcher_port()
    var failed = Optional[String]()
    try:
        launcher.stop(unit)
    except _first:
        try:
            launcher.stop(unit)
        except second:
            failed = Optional[String](String(second))
    if failed:
        ctx.alert(
            ALERT_UNSTOPPABLE,
            "service=" + service.as_str() + ": a force could not stop " + unit + ": " + failed.value(),
        )
        raise Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, HookClass.ENVIRONMENT),
            Optional[String](Refusal.UNSTOPPED.token()),
            False,
        )


struct Journal(Copyable, Movable):
    """What a force journals of the order it runs for, or of the `hostkeeper activate` it runs for."""

    var service: ServiceName
    var version: Version
    var digest: PackageDigest
    var order_try: Optional[UInt64]
    """The order's try; none for an activate, which keeps the try of the service's last record so that the coordinator's tries
    go on past it."""
    var halt_generation: UInt64
    var order_id: Optional[String]

    def __init__(
        out self,
        service: ServiceName,
        version: Version,
        digest: PackageDigest,
        var order_try: Optional[UInt64],
        halt_generation: UInt64,
        var order_id: Optional[String],
    ):
        self.service = service.copy()
        self.version = version.copy()
        self.digest = digest.copy()
        self.order_try = order_try^
        self.halt_generation = halt_generation
        self.order_id = order_id^

    @staticmethod
    def of(order: Forced) -> Self:
        """What the force `order` journals."""
        return Self(
            order.package.service,
            order.package.version,
            order.package.digest,
            Optional[UInt64](order.package.order_try),
            order.halt_generation,
            order.package.order_id.copy(),
        )


struct Journaled(Copyable, Movable):
    """The two records `begin` makes, not yet written: the step record and the force record it holds."""

    var rec: Record
    var force: ForceRecord

    def __init__(out self, var rec: Record, var force: ForceRecord):
        self.rec = rec^
        self.force = force^


def store_failed(error: Some[Writable]) -> Reply:
    """The refusal of a force whose own files cannot be written."""
    return Reply.refused(Refusal.STORE_FAILED, String(error))


def begin[P: DaemonPorts](ctx: Ctx[P], journal: Journal, target: ForceTarget) raises Reply -> Journaled:
    """Step 8's record, before it is written: a hooked update the record still holds unfinished (its runner gone, or the daemon
    stopped mid-step) is closed `forced_over` first, as its runner would have closed it, and its params file removed."""
    var service = journal.service.copy()
    var store = ctx.store(service)
    var last = last_record(ctx, service)
    var generation = UInt64(0)
    var last_try = Optional[UInt64]()
    if last:
        generation = last.value().generation
        last_try = last.value().order_try.copy()
    var order_try = journal.order_try.copy()
    if not order_try:
        order_try = last_try
    if Bool(last) and not Bool(last.value().force) and last.value().state.kind != State.FINISHED:
        var left = last.take()
        left.close_forced_over()
        try:
            store.save(left)
        except error:
            raise store_failed(error)
        try:
            store.remove_params()
        except error:
            raise store_failed(error)
    try:
        make_private(ctx.service_dir(service))
    except error:
        raise store_failed(error)
    var from_version = Optional[String]()
    var linked = linked_version(ctx.dirs.packages, service, CURRENT)
    if linked:
        from_version = Optional[String](linked.value().as_str())
    var tried = UInt64(0)
    if order_try:
        tried = order_try.value()
    var force = ForceRecord(
        journal.version.as_str(),
        journal.digest.as_str(),
        from_version^,
        ForcePhase.STARTED,
        tried,
        journal.halt_generation,
        journal.order_id.copy(),
        Optional[ForceVerdict](),
    )
    var rec = Record(
        SCHEMA,
        service.as_str(),
        journal.version.as_str(),
        target.tree_digest.copy(),
        journal.digest.as_str(),
        Optional[String](),
        generation,
        store.params_path(),
        Step.PREPARE,
        1,
        State.pending(),
        HookSel.NEW,
        Progress(),
    )
    rec.order_try = order_try^
    return Journaled(rec^, force^)
