# =============================================================================
# prune_confirm.mojo -- the prune after a confirmed switch: what a service keeps, and the call of the host's prune with it.
# =============================================================================
#
# The port of `confirmed_switch`, `on_trial`, `protected` and `sealed_as` of crates/hostkeeper-daemon/src/prune.rs (lines 114 to
# 233); the alert, the constants, the `Prune` port and the lock point are `prune` (below `ctx`).
#
# A prune keeps the versions `current` and `previous` name; the version the service's pin names; what the service's records say
# is still in use (of an unfinished step record, the release it replaces and its target; the target of a force record with no
# verdict; the version the confirmed switch went to); and the newest `Ctx.keep_versions` others that are whole. A prune never runs
# during a trial: while the service's step record holds an update that is not over, and not in the post-success watch, it deletes
# nothing, as such an update may still switch `current` to its target or back.
#
# Deviations from the Rust:
#   * `Result<_, String>` is `raises String`; a `Display` of an error is `String(error)`.
#   * `protected` and `sealed_as` build `Protected`'s sets as lists that `_add` keeps free of a repeat (the Rust `BTreeSet`); the
#     versions of `sealed_as` come in the order of the prune inputs' seals, which are sorted by version.
#   * The closure `failed` of `confirmed_switch` is the private `_failed`.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_placed.store import PlacedRecord
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Protected, PruneInputs, PruneReport, prune_inputs
from hostkeeper_steps.record import Loaded, Record, State
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installers import steps_for
from hostkeeper_daemon.locks import ServiceGuard
from hostkeeper_daemon.pin import Look, look as pin_look, path as pin_path
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.prune import ALERT_PRUNE, PruneError


def _failed[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, why: String):
    """The alert of a prune that failed for `why`."""
    var error = PruneError(service.as_str(), why)
    ctx.alert(String(ALERT_PRUNE), "service=" + service.as_str() + ": " + String(error))


def _add(mut list: List[String], value: String):
    """Adds `value` to `list` unless it is there (the Rust sets)."""
    if value not in list:
        list.append(value.copy())


def confirmed_switch[
    P: DaemonPorts
](ctx: Ctx[P], held: ServiceGuard, service: ServiceName, to: Version) -> Optional[PruneReport]:
    """The prune after the switch of `service` to `to` was confirmed, with `held` its lock: the versions `protected` names, `to`
    and the newest `Ctx.keep_versions` others are kept besides `current` and `previous`. A failure is the alert `ALERT_PRUNE`.
    The report is `None` when nothing was pruned: nothing could be read (with the alert), or an update of the service is on trial
    (with none)."""
    var layout = Layout.package(ctx.dirs.packages + "/" + service.as_str())
    var protect: Protected
    try:
        var found = protected(ctx, layout, service)
        if not found:
            return Optional[PruneReport]()
        protect = found.take()
    except why:
        _failed(ctx, service, why)
        return Optional[PruneReport]()
    _add(protect.switch_targets, to.as_str())
    protect.newest = Int(ctx.keep_versions())
    try:
        var report = ctx.ports.prune_port().prune(layout, protect, held)
        var each = String()
        for i in range(len(report.failed)):
            if i > 0:
                each += "; "
            each += report.failed[i].name + ": " + report.failed[i].error
        if len(report.failed) > 0:
            _failed(ctx, service, each)
        return Optional[PruneReport](report^)
    except error:
        _failed(ctx, service, String(error))
        return Optional[PruneReport]()


def on_trial(rec: Record) -> Bool:
    """Whether `rec` holds an update on trial: not over, and not in the post-success watch."""
    return rec.state.kind != State.FINISHED and not rec.progress.watching


def protected[
    P: DaemonPorts
](ctx: Ctx[P], layout: Layout, service: ServiceName) raises String -> Optional[Protected]:
    """What `service` keeps besides `current`, `previous` and the newest: of an unfinished step record in the post-success watch,
    its target and the release it replaces (the version whose seal holds the record's `previous_digest`); the target of a force
    record with no verdict; and the version its pin names. `None` when an update of the service is on trial (`on_trial`): nothing
    is to be pruned. An error, with nothing pruned, when a record or the pin cannot be read, or `placed.json` names an installer
    of the service this daemon has no steps of: what they hold cannot be known, or not undone."""
    var protect = Protected()
    var loaded: Loaded
    try:
        loaded = ctx.store(service).load()
    except error:
        raise String(error)
    if loaded.kind == Loaded.NEWER:
        raise "the step record has schema " + String(loaded.schema) + ", newer than this daemon"
    if loaded.kind == Loaded.CURRENT:
        ref rec = loaded.record.value()
        if on_trial(rec):
            return Optional[Protected]()
        if rec.state.kind != State.FINISHED:
            _add(protect.switch_targets, rec.target_version)
            if rec.previous_digest:
                protect.previous_releases = sealed_as(layout, rec.previous_digest.value())
        if rec.force and not rec.force.value().verdict:
            _add(protect.switch_targets, rec.force.value().target_version)
    var placed: PlacedRecord
    try:
        placed = ctx.placer().store().load()
    except error:
        raise String(error)
    _ = steps_for(placed, service)
    var looked = pin_look(pin_path(ctx.dirs.state, service))
    if looked.kind == Look.PINNED:
        _add(protect.pinned, looked.version.value().as_str())
    elif looked.kind == Look.NOT_A_PIN or looked.kind == Look.UNREADABLE:
        raise looked.text.copy()
    return Optional[Protected](protect^)


def sealed_as(layout: Layout, digest: String) raises String -> List[String]:
    """The versions of `layout` whose seal holds the tree digest `digest`. A seal that cannot be read names no version."""
    var inputs: PruneInputs
    try:
        inputs = prune_inputs(layout, Protected())
    except error:
        raise String(error)
    var out = List[String]()
    for sealed in inputs.seals:
        var bytes: List[UInt8]
        try:
            bytes = read_seal(layout.seal_path(sealed.version))
        except:
            continue
        var seal: Seal
        try:
            seal = Seal.parse(Span(bytes))
        except:
            continue
        if seal.tree_digest() == digest:
            _add(out, sealed.version)
    return out^
