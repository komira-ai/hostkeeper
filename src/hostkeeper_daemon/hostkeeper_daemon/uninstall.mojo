# =============================================================================
# uninstall.mojo -- the uninstall of a service (design section 4.7, "Uninstall"), in the order of the design, each step durable
# before the next.
# =============================================================================
#
# The port of the upper half of crates/hostkeeper-daemon/src/uninstall.rs (lines 1 to 176 and 534 to 554): the refusals before
# anything changes, the tombstone, the entry `uninstall` and the start's `resume_all`; steps 3 to 6 are `uninstall_resume`.
#
#   1. refused before anything changes: the service `hostkeeper` (the package manager removes it), a release whose manifest has no
#      `[hook.timeout_secs] uninstall` (`uninstall_unsupported`), an unfinished order in the step record (`busy`), a halt in it
#      (`halted`), a held halt generation or a release that cannot be read;
#   2. the tombstone `uninstalling` of the service written in `placed.json` (temporary file, fsync, rename, under the lock of
#      `placed.json`);
#   3. every unit of `[units] run` stopped; one still active after its stop bound ends the uninstall `Failed`, class environment,
#      `unit_stuck`, with nothing removed;
#   4. the hook's `uninstall` step, from `current`, bounded by `[hook.timeout_secs] uninstall`: exit 0 is recorded in the
#      tombstone (`hook_done`) and the uninstall goes on; exit 1, a timeout or a signal is `Failed`; 75 is `Deferred`; 76 is a
#      halt, recorded in the tombstone (`halted`), and nothing more of the uninstall runs;
#   5. the `remove` of the service's installer: for a repository installer, the package unheld and purged, its enablement links
#      removed and `daemon-reload` run, and the record dropped; a service with no installer recorded has nothing to remove here;
#   6. last, in this order: `current`, `previous`, the seals, the version directories and what else is in the package directory,
#      then the step record, the params file and the rest of the service's state directory; then the tombstone.
#
# The position is read from disk only: no tombstone is step 1; a tombstone is step 3, or step 5 once it says `hook_done`. The
# daemon never touches `/var/lib/<service>` or `/etc/<service>`: that is the hook's business. A service with no release installed
# has no unit to stop and no hook to run: its tombstone is written with `hook_done`, and what an install left goes.
#
# Deviations from the Rust:
#   * `Result<X, Reply>` is `raises Reply -> X`.
#   * `tombstoned` is `installed.tombstoned` (a leaf over the `Placer`), not defined here.
#   * `resume_all` answers `List[ServiceReply]` (`ServiceReply` is the Rust's `(ServiceName, Reply)`), and takes the service's lock
#     itself (`_locked`, the same body as `verbs_uninstall.locked`, which imports this module and so cannot be called from here).
#   * "A directory that exists" is a `stat` (a link followed, `Path::exists`), not an `lstat`.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Verdict, VerdictKind
from hostkeeper_placed.store import PlacedRecord, Tombstone

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.alerts import ALERT_START
from hostkeeper_daemon.checks import finished_of
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installed import CURRENT, linked_version
from hostkeeper_daemon.locks import Holder, ServiceGuard
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.uninstall_resume import (
    Release,
    current_release,
    finished,
    resume,
    write_tombstone,
)
from hostkeeper_daemon.verbs_update import last_record, settle_guard, while_held

comptime HOSTKEEPER = "hostkeeper"
"""The service no uninstall removes: the package manager does."""


struct ServiceReply(Copyable, Movable):
    """How the uninstall of one service ended at the daemon's start (the Rust `(ServiceName, Reply)`)."""

    var service: ServiceName
    var reply: Reply

    def __init__(out self, var service: ServiceName, var reply: Reply):
        self.service = service^
        self.reply = reply^


def uninstall[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Reply:
    """The uninstall of `service`, under its lock (the caller holds it): begun, or resumed from its tombstone. The reply is the
    uninstall's verdict, a refusal before anything changed, or an interruption that a later order or start resumes."""
    var record: PlacedRecord
    try:
        record = ctx.placer().store().load()
    except error:
        return Reply.refused(Refusal.of_placed(error), String(error))
    var there = record.tombstone(service.as_str())
    if there:
        return resume(ctx, service, there.value())
    try:
        var begun = begin(ctx, service)
        if begun:
            return resume(ctx, service, begun.value())
        return finished(Verdict.succeeded(False), Optional[String]())
    except refused:
        return refused^


def begin[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Reply -> Optional[Tombstone]:
    """Steps 1 and 2: the refusals, then the tombstone. `None` when nothing of the service is on the host: there is nothing to
    uninstall, and nothing is written."""
    var name = service.as_str()
    if name == HOSTKEEPER:
        raise _unsupported(String(HOSTKEEPER) + " is not uninstalled by its daemon: the package manager removes it")
    try:
        _ = ctx.halts.get(service)
    except error:
        raise Reply.refused(Refusal.HALT_UNREADABLE, String(error))
    var last = last_record(ctx, service)
    if last:
        ref rec = last.value()
        var ended = finished_of(rec)
        if not ended:
            raise Reply.refused(
                Refusal.BUSY,
                "the step record of " + name + " holds an unfinished order to " + rec.target_version,
            )
        if ended.value().verdict.kind == VerdictKind.HALT:
            raise Reply.refused(Refusal.HALTED, name + " is held by a halt until `clear_halt`")
    var hook_done = False
    var version = linked_version(ctx.dirs.packages, service, CURRENT)
    if version:
        var release: Release
        try:
            release = current_release(ctx, service, version.value())
        except why:
            raise Reply.refused(Refusal.RELEASE_UNREADABLE, why)
        if not release.builtin() and not release.bound():
            raise _unsupported(
                "the manifest of "
                + name
                + " "
                + version.value().as_str()
                + " has no [hook.timeout_secs] uninstall"
            )
    else:
        if not (_exists(ctx.dirs.packages + "/" + name) or _exists(ctx.service_dir(service))):
            return Optional[Tombstone]()
        hook_done = True
    try:
        var tombstone = write_tombstone(ctx, service, hook_done, False)
        return Optional[Tombstone](tombstone^)
    except error:
        raise Reply.refused(Refusal.of_placed(error), String(error))


def _unsupported(why: String) -> Reply:
    """The refusal of an uninstall that cannot be done."""
    return Reply.refused(Refusal.UNINSTALL_UNSUPPORTED, why)


def _exists(path: String) -> Bool:
    """Whether something is at `path`, a link followed (`Path::exists`): a path that cannot be looked at is not there."""
    try:
        return Bool(stat_follow(path))
    except:
        return False


def _locked[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Reply:
    """The uninstall of `service` under its lock for the start's resume (order try 0): the body of `verbs_uninstall.locked`."""
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take_for(service, Holder.uninstall())
    except held:
        return while_held(service, held, Holder.uninstall())
    var reply = uninstall(ctx, service)
    ctx.record_uninstall(service, reply, 0)
    return settle_guard(guard^, reply^)


def resume_all[P: DaemonPorts](ctx: Ctx[P]) -> List[ServiceReply]:
    """At the daemon's start, after the boot id is written: every tombstoned uninstall resumed under its service's lock, without
    waiting for an order. Each reply, by service."""
    var out = List[ServiceReply]()
    var record: PlacedRecord
    try:
        record = ctx.placer().store().load()
    except error:
        ctx.alert(
            String(ALERT_START),
            "placed.json cannot be read, so no uninstall resumes: " + String(error),
        )
        return out^
    for name in record.tombstone_services():
        var service: ServiceName
        try:
            service = ServiceName.parse(name)
        except:
            continue
        var reply = _locked(ctx, service)
        out.append(ServiceReply(service^, reply^))
    return out^
