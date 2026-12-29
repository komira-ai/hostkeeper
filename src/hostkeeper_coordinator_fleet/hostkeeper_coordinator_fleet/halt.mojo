# =============================================================================
# halt.mojo -- a failure no version can repair: the raising, the lift and the scope of a halt.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/halt.rs (docs/design/host-updates.md, section 3.8). A host whose last update
# to a service `Failed` in the `halt` phase has found something a new release cannot fix. The coordinator raises a halt for
# the service: while its desired version is one the halt was raised for, every host of it is held (`Gate.HALTED`), and a
# new desired version narrows whom it holds to the hosts that reported it (`HaltScope`, `bridge.mojo`), until one of the
# others halts at it too. Who raised a halt says what lifts it (`HaltOrigin`): an updater's halt is lifted by an operator's
# clear and by CI's set of another version (`lift_by_ci`), a hook's by a clear and by the halts that heal themselves
# (`clear_if_absent`, halt_heal.mojo), an operator's (`raise_by_operator`) by a clear alone. A clear acknowledges the
# reports it clears, so a host that keeps reporting the same `last_update` does not raise the halt again; a different
# `last_update` ends the acknowledgement (`end_ack`), written before it is in memory, with no order for the service if the
# write fails (`Noted.held`).
#
# A halt is raised in memory first (`Write.HALT`): a halt that could not be written still stops the service, and is tried
# again at every heartbeat until it lands. A clear is written first (`Write.BEFORE_MEMORY`): a clear that could not be
# written leaves the halt standing. Each is decided on the state it changes, under the writers' lock: a change that finds
# its premise gone (a report already cleared, a halt already standing, an ack already ended) is abandoned.
#
# Differences from the Rust:
# - an `OpsStore` change is the open and land pair (`open_change`, `land`, `abandon`) where the Rust takes a closure; the
#   reasons a change is not made (`Unchanged`) are the codes the inner functions answer;
# - `raise_by_operator` and `raise_by_operator_in` refuse with a `HaltRefused` (already standing, or the store's error)
#   where the Rust is generic over the caller's error;
# - `decide` reads the halt, the generation and the bad versions off the store and hands them to hostkeeper_decide's
#   `halt_decide.decide`; `HaltScope` is the decision's, built by `bridge.halt_scope_of`;
# - the `alert = "halt"` of the log line is a field of it;
# - `origin_of` is `origin_of_report` (`origin_of` is a reserved name of the language);
# - `Noted` is public (the Rust's `pub(crate)`), and times are whole seconds.
# =============================================================================

from log import ArgStr, Field, debug, error

from hostkeeper_wire import Health, Heartbeat, HostId, Outcome, Phase, UpdateResult, Version

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry, Named
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpenChange, OpsStore, Write

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.decide_types import Decision
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.halt_decide import decide as decide_scoped
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.bridge import group_of, group_of_services, halt_scope_of, halt_scope_of_marks
from hostkeeper_coordinator_fleet.consts import CI, COORDINATOR
from hostkeeper_coordinator_fleet.halt_clear import cleared, clear_standing, counted
from hostkeeper_coordinator_fleet.membership import Standing, standing

comptime UNSPECIFIED: StaticString = "unspecified"
"""The check of a halt whose report named none."""

comptime ABSENT_REASON: StaticString = "the host that raised it reports the service absent: nothing is left installed to protect"
"""The reason of the `clear_halt` the coordinator writes when the host that raised a halt reports the service absent."""

comptime OPERATOR_CHECK: StaticString = "operator"
"""The check of a halt an operator raised (`Releases.Halt`)."""

comptime ARTIFACT_CHANGED: StaticString = "artifact_changed"
"""The one reason of a halt the updater raises itself: a staged release whose digest changed after it was verified."""

comptime _CHANGED = 0
comptime _ACKED = 1
comptime _KNOWN = 2
comptime _NO_ACK = 3


def updater_halt_reasons() -> List[String]:
    """The reasons of the halts the updater raises itself, rather than a hook's check (`UPDATER_HALT_REASONS`). A halt of
    any other reason, or of none, is a hook's."""
    var out = List[String]()
    out.append(String(ARTIFACT_CHANGED))
    return out^


def origin_of_report(report: Optional[UpdateResult]) -> HaltOrigin:
    """Who raised the halt `report` reports: the updater for one of `updater_halt_reasons`, a hook for any other, and for
    none."""
    if report and report.value().reason:
        var reason = report.value().reason.value().as_str()
        var reasons = updater_halt_reasons()
        for i in range(len(reasons)):
            if reasons[i] == reason:
                return HaltOrigin.UPDATER
    return HaltOrigin.HOOK


def reported(last: Optional[UpdateResult], id: HostId) -> Optional[Halt]:
    """The halt `last` reports for the node `id`, if it reports one: a failed update in the `halt` phase. The check is the
    report's reason."""
    if not last:
        return Optional[Halt]()
    var report = last.value().copy()
    if report.outcome != Outcome.FAILED or not report.phase or report.phase.value() != Phase.HALT:
        return Optional[Halt]()
    var check = String(UNSPECIFIED)
    if report.reason:
        check = report.reason.value().as_str()
    var target = report.target.copy()
    var origin = origin_of_report(Optional[UpdateResult](report.copy()))
    return Optional[Halt](Halt(id.as_str(), check^, target^, Optional[UpdateResult](report^), origin))


struct Noted(Copyable, Movable):
    """What `note` decided about a heartbeat."""

    var held: List[String]
    """The services for which an acknowledgement should have ended and could not be written: the host is ordered nothing of
    them in this reply."""
    var cleared: List[String]
    """The services whose halt the host's report of the service absent cleared: the caller sets the host's failed report of
    each aside once the fleet has kept the heartbeat."""

    def __init__(out self):
        self.held = List[String]()
        self.cleared = List[String]()


struct _Said(Copyable, Movable):
    """What one heartbeat says of one service: the name, its `last_update`, whether an update runs, its health."""

    var name: String
    var last: Optional[UpdateResult]
    var updating: Bool
    var health: Health

    def __init__(out self, var name: String, var last: Optional[UpdateResult], updating: Bool, health: Health):
        self.name = name^
        self.last = last^
        self.updating = updating
        self.health = health


def _said_by(legacy: Optional[String], beat: Heartbeat) -> List[_Said]:
    """The services `beat` says something of: the legacy service (its top-level facts, when one is set), then each it
    lists."""
    var out = List[_Said]()
    if legacy:
        out.append(_Said(legacy.value().copy(), beat.last_update.copy(), Bool(beat.updating), beat.health))
    if beat.services:
        ref listed = beat.services.value()
        for i in range(len(listed)):
            out.append(_Said(listed[i].name.copy(), listed[i].last_update.copy(), Bool(listed[i].updating), listed[i].health))
    return out^


def note[
    B: Backend
](
    ops: OpsStore[B], services: Services, legacy: Optional[String], id: HostId, beat: Heartbeat, node: Node, now: Int
) -> Noted:
    """Raises the halts the heartbeat `beat` of the host `id` reports, for the `legacy` service (its top-level facts, when
    one is set) and for each service it lists. Before the heartbeat is decided, so the host that reports a halt is ordered
    nothing in the same reply, and under the fleet's lock, which every decision and order is made under: a halt is never
    raised between another heartbeat's decision to order and its order.

    A service whose update the host is running is skipped: its `last_update` is the one before, not a report. Otherwise a
    `last_update` that is not the halt an operator cleared for the host ends that acknowledgement (`end_ack`), and one that
    is a halt is raised unless it is ignored. A service the host reports absent is first checked for a halt that host
    raised (`clear_if_absent`). Answers what it decided (`Noted`)."""
    var state = ops.state()
    var said = _said_by(legacy, beat)
    var noted = Noted()
    for i in range(len(said)):
        var service = said[i].name.copy()
        var def_ = services.get(service)
        if not def_:
            continue
        if standing(def_.value(), id, node, state, now) != Standing.COUNTED or said[i].updating:
            continue
        var group = group_of(def_.value())
        var report = reported(said[i].last, id)
        if not end_ack(ops, group, service, id, report):
            noted.held.append(service.copy())
        if report:
            _raise(ops, group, service, report.take())
        # After the report is raised, so a host that reports its halt and the service absent in one heartbeat is cleared
        # by it; the clear acknowledges the report, so the host's next heartbeat, which repeats it, does not raise it again.
        if said[i].health == Health.ABSENT and clear_if_absent(ops, group, service, id):
            noted.cleared.append(service.copy())
    return noted^


def _first_try(report: Optional[UpdateResult]) -> Bool:
    """Whether the halt `report` reports ended the first try of its order: a report that names no try (an updater that
    predates it) counts as the first. A halt of a later try is the install that a clear ordered again halting again, which
    no clear repeats."""
    if not report or not report.value().order_try:
        return True
    return report.value().order_try.value() <= 1


def _clear_absent[
    B: Backend
](ops: OpsStore[B], group: Optional[GroupName], service: String, node: String) raises OpsError -> Bool:
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.marks_in(group, service)
    var ours = False
    if marks.halt:
        ours = marks.halt.value().node_id == node and _first_try(marks.halt.value().report)
    for i in range(len(marks.halt_seen)):
        if marks.halt_seen[i].node_id != node:
            ours = False
    if not ours:
        ops.abandon(open^)
        return False
    var halt = clear_standing(marks)
    open.state.put_marks_in(group, service, marks^)
    var entry = cleared(Named(String(COORDINATOR)), service, group, halt.value(), String(ABSENT_REASON))
    _ = ops.land(open^, entry^)
    return True


def clear_if_absent[
    B: Backend
](ops: OpsStore[B], group: Optional[GroupName], service: String, id: HostId) -> Bool:
    """Clears the halt of `service` when the host `id` raised it and reports the service absent, as an operator's clear
    does (`clear_standing`), written first so a clear that could not be written leaves the halt standing, and audited
    `clear_halt` by the coordinator (`ABSENT_REASON`). Decided under the writers' lock, on the state it changes: nothing
    changes for no halt, for a halt of another host or of an operator (it names no host), for a halt another host
    reported too while it stood, which that host may still be running, and for a halt of a later try than the first (the
    order a clear gave halted again: a failure the clear did not mend, left to an operator, so a check that fails before
    anything is placed does not clear and retry at every heartbeat). Answers whether a halt was cleared."""
    var node = id.as_str()
    try:
        return _clear_absent(ops, group, service, node)
    except why:
        error["a halt of an absent service could not be cleared: it stands", "hostkeeper_coordinator_fleet.halt"](
            Field("service", ArgStr(service.copy())),
            Field("node_id", ArgStr(node.copy())),
            Field("why", ArgStr(String(why))),
        )
        return False


def _differs(ack: HaltAck, node: String, report: Optional[UpdateResult]) -> Bool:
    """Whether `ack` is the host `node`'s and is not for `report`, the halt the host reports now."""
    if ack.node_id != node:
        return False
    return not (report and ack.matches(node, report.value()))


def _end[
    B: Backend
](
    ops: OpsStore[B], group: Optional[GroupName], service: String, node: String, report: Optional[UpdateResult]
) raises OpsError:
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.marks_in(group, service)
    var before = len(marks.halt_acked)
    var kept = List[HaltAck]()
    for i in range(len(marks.halt_acked)):
        if not _differs(marks.halt_acked[i], node, report):
            kept.append(marks.halt_acked[i].copy())
    marks.halt_acked = kept^
    if len(marks.halt_acked) == before:
        ops.abandon(open^)
        return
    open.state.put_marks_in(group, service, marks^)
    var entry = AuditEntry.new(String(COORDINATOR), String("halt_ack_ended"))
    entry.service = Optional[String](service.copy())
    entry.node_id = Optional[String](node.copy())
    if group:
        entry.host_group = Optional[String](group.value().as_str())
    _ = ops.land(open^, entry^)


def end_ack[
    B: Backend
](
    ops: OpsStore[B], group: Optional[GroupName], service: String, id: HostId, report: Optional[Halt]
) -> Bool:
    """Ends the acknowledgement the host `id` has for `service`, unless `report`, the halt the host reports now, is the
    very one acknowledged: a different `last_update` (another target, reason or class, or no halt at all) is a different
    report, so a halt the host reports from then on is a new failure, even of the same target. Written before it is in
    memory: it removes protection, and one that stays on disk would swallow the new failure after a restart. Decided under
    the writers' lock, on the state it changes. Answers whether it holds: `False` when the write failed and the
    acknowledgement stands, so no order may go out before it is gone."""
    var node = id.as_str()
    var made = Optional[UpdateResult]()
    if report and report.value().report:
        made = report.value().report.copy()
    var acks = ops.state().halt_acked_in(group, service)
    var held = False
    for i in range(len(acks)):
        if _differs(acks[i], node, made):
            held = True
    if not held:
        return True
    try:
        _end(ops, group, service, node, made)
        return True
    except why:
        error["the end of an acknowledgement could not be written: no order for the host", "hostkeeper_coordinator_fleet.halt"](
            Field("service", ArgStr(service.copy())),
            Field("why", ArgStr(String(why))),
        )
        return False


def _raise_change[
    B: Backend
](ops: OpsStore[B], group: Optional[GroupName], service: String, var halt: Halt) raises OpsError -> Int:
    var open = ops.open_change(Write.HALT)
    var marks = open.state.marks_in(group, service)
    if halt.report:
        for i in range(len(marks.halt_acked)):
            if marks.halt_acked[i].matches(halt.node_id, halt.report.value()):
                ops.abandon(open^)
                return _ACKED
    var entry = AuditEntry.new(String(COORDINATOR), String("halt"))
    entry.service = Optional[String](service.copy())
    entry.node_id = Optional[String](halt.node_id.copy())
    if group:
        entry.host_group = Optional[String](group.value().as_str())
    entry.reason = Optional[String](halt.check.copy())
    if not marks.halt:
        marks.halt = Optional[Halt](halt^)
        open.state.put_marks_in(group, service, marks^)
        _ = ops.land(open^, entry^)
        return _CHANGED
    var ack = HaltAck.of_halt(halt)
    var own = marks.halt.value().node_id == ack.node_id and marks.halt.value().report == ack.report
    var known = own
    for i in range(len(marks.halt_seen)):
        if marks.halt_seen[i] == ack:
            known = True
    if known:
        ops.abandon(open^)
        return _KNOWN
    var seen = List[HaltAck]()
    for i in range(len(marks.halt_seen)):
        if marks.halt_seen[i].node_id != ack.node_id:
            seen.append(marks.halt_seen[i].copy())
    seen.append(ack^)
    marks.halt_seen = seen^
    entry.action = String("halt_report")
    open.state.put_marks_in(group, service, marks^)
    _ = ops.land(open^, entry^)
    return _CHANGED


def _raise[B: Backend](ops: OpsStore[B], group: Optional[GroupName], service: String, var halt: Halt):
    """Raises `halt` for `service`, or keeps it for the clear when the service is halted already, unless an operator cleared
    exactly this report: in memory first, then committed under the marker of changes not yet written (`Write.HALT`). Which
    of these it is is decided under the writers' lock, on the state the change is applied to, so a clear or another host's
    halt that got there first is seen. A failed commit is logged and the change stands in memory, pending; it is committed
    again at every heartbeat until it lands (`OpsStore.retry_unwritten`), and the marker stops a restart before then.

    A report made while the halt stands is kept once per host, with the halt (`halt_seen`), for the clear to acknowledge: a
    report the halt itself holds, or one kept already, is not kept again."""
    var node_id = halt.node_id.copy()
    try:
        var code = _raise_change(ops, group, service, halt^)
        if code == _ACKED:
            debug["ignored a halt report: cleared", "hostkeeper_coordinator_fleet.halt"](
                Field("service", ArgStr(service.copy())),
                Field("node_id", ArgStr(node_id.copy())),
            )
    except why:
        error[
            "a halt or a halt report could not be written to the ops file: it stands in memory, and the write is tried again at every heartbeat",
            "hostkeeper_coordinator_fleet.halt",
        ](
            Field("alert", ArgStr(String("halt"))),
            Field("service", ArgStr(service.copy())),
            Field("node_id", ArgStr(node_id.copy())),
            Field("why", ArgStr(String(why))),
        )


struct HaltRefused(Copyable, Movable, Writable):
    """Why an operator's halt was not raised: a halt stands already, or the store could not write it (the halt then stands
    in memory, its write tried again at every heartbeat)."""

    var already: Bool
    """A halt stands already (`already_halted`)."""
    var store: Optional[OpsError]
    """The store's error, for a halt it could not write."""

    def __init__(out self, already: Bool, var store: Optional[OpsError]):
        self.already = already
        self.store = store^

    def write_to(self, mut writer: Some[Writer]):
        if self.already:
            writer.write("a halt stands already")
        elif self.store:
            writer.write(self.store.value())


def _operator_halt(target: Version) -> Halt:
    """The halt an operator raises of a desired version `target`."""
    return Halt(String(), String(OPERATOR_CHECK), target.copy(), Optional[UpdateResult](), HaltOrigin.OPERATOR)


def _open_halt[B: Backend](ops: OpsStore[B]) raises HaltRefused -> OpenChange[B]:
    """Begins the change that raises an operator's halt, its refusal as the store's."""
    try:
        return ops.open_change(Write.HALT)
    except why:
        raise HaltRefused(False, Optional[OpsError](why^))


def raise_by_operator[
    B: Backend, A: AuditBy
](ops: OpsStore[B], service: String, target: Version, by: A, reason: String) raises HaltRefused -> AuditEntry:
    """Raises a halt of `service` for the operator `by`, with `reason`, as a host's halt report raises one (`_raise`): in
    memory first, then committed under the marker of changes not yet written (`Write.HALT`). The halt names no host, the
    check `OPERATOR_CHECK` and the desired version `target`; its origin is `HaltOrigin.OPERATOR`, so only `clear_halt`, or a
    force, lifts it. Decided under the writers' lock: `already` is answered, and nothing changes, when a halt stands.
    Raises `HaltRefused`: `already`; or the store's error when the write failed, the halt then standing in memory and its
    write tried again at every heartbeat."""
    var open = _open_halt(ops)
    var marks = ServiceOps()
    var held = open.state.services.get(service)
    if held:
        marks = held.take()
    if marks.halt:
        ops.abandon(open^)
        raise HaltRefused(True, Optional[OpsError]())
    marks.halt = Optional[Halt](_operator_halt(target))
    _ = open.state.services.insert(service, marks^)
    var entry = AuditEntry.of(by, String("halt"))
    entry.service = Optional[String](service.copy())
    entry.reason = Optional[String](reason.copy())
    try:
        return ops.land(open^, entry^)
    except why:
        raise HaltRefused(False, Optional[OpsError](why^))


struct GroupTarget(Copyable, Movable):
    """A host group and the desired version of a package in it, which a halt is raised at."""

    var group: GroupName
    var version: Version

    def __init__(out self, var group: GroupName, var version: Version):
        self.group = group^
        self.version = version^


def raise_by_operator_in[
    B: Backend, A: AuditBy
](
    ops: OpsStore[B], service: String, targets: List[GroupTarget], by: A, reason: String
) raises HaltRefused -> List[AuditEntry]:
    """`raise_by_operator` for a package of host groups: halts it in each of `targets`, a group with the desired version it
    is halted at, in one change, with one entry for each group that had no halt standing, naming it. A group already halted
    is left as it is. Raises `HaltRefused`: `already` when every group is halted already; or the store's error when the
    write failed."""
    var open = _open_halt(ops)
    var entries = List[AuditEntry]()
    for i in range(len(targets)):
        var group = Optional[GroupName](targets[i].group.copy())
        var marks = open.state.marks_in(group, service)
        if marks.halt:
            continue
        marks.halt = Optional[Halt](_operator_halt(targets[i].version))
        open.state.put_marks_in(group, service, marks^)
        var entry = AuditEntry.of(by, String("halt"))
        entry.service = Optional[String](service.copy())
        entry.host_group = Optional[String](targets[i].group.as_str())
        entry.reason = Optional[String](reason.copy())
        entries.append(entry^)
    if len(entries) == 0:
        ops.abandon(open^)
        raise HaltRefused(True, Optional[OpsError]())
    try:
        return ops.land_many(open^, entries^)
    except why:
        raise HaltRefused(False, Optional[OpsError](why^))


struct Lifted(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What CI's set of a version for a service did to its halt."""

    var _lifted: Bool

    comptime NOTHING = Lifted(False)
    """There is no halt, or it stays: a hook raised it, or it is of the version itself."""
    comptime LIFTED = Lifted(True)
    """The halt the updater raised was lifted, and its generation counted."""

    def __init__(out self, lifted: Bool):
        self._lifted = lifted

    def __eq__(self, other: Self) -> Bool:
        return self._lifted == other._lifted

    def __ne__(self, other: Self) -> Bool:
        return self._lifted != other._lifted

    def write_to(self, mut writer: Some[Writer]):
        if self._lifted:
            writer.write("Lifted")
        else:
            writer.write("Nothing")


def lift_by_ci[
    B: Backend
](ops: OpsStore[B], service: String, version: Version, workflow: String) raises OpsError -> Lifted:
    """Lifts the halt of `service` when the updater raised it and CI has set a version other than its target, `version`, in
    the run of `workflow`: written first, like the operator's clear, and audited as CI's (`lift_halt`). As a clear does, it
    acknowledges the halt's report and every report kept while it stood, and counts the generation, so the agents lift
    their hold. A halt with a report kept while it stood that a hook raised is not lifted: that report is a hook's halt of
    the service, which a CI write does not lift: `clear_halt` does, and the coordinator's own rules of halt_heal.mojo.
    Raises `OpsError`: the ops file could not be written; the halt stands."""
    return lift_by_setter(ops, Optional[GroupName](), service, version, Named(String(CI)), workflow)


def lift_by_setter[
    B: Backend, A: AuditBy
](
    ops: OpsStore[B], group: Optional[GroupName], service: String, version: Version, actor: A, set_by: String
) raises OpsError -> Lifted:
    """`lift_by_ci` for any setter of the desired version: the audit entry `lift_halt` is by `actor`, and its reason says
    the version was set by `set_by`."""
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var entry = lift(open.state, group, service, version, actor, set_by)
    if not entry:
        ops.abandon(open^)
        return Lifted.NOTHING
    _ = ops.land(open^, entry.take())
    return Lifted.LIFTED


def lift[
    A: AuditBy
](
    mut state: OpsState, group: Optional[GroupName], service: String, version: Version, actor: A, set_by: String
) -> Optional[AuditEntry]:
    """Lifts the halt of `service` in `state` as `lift_by_setter` does, and answers the audit entry of the lift; none when
    there is no halt to lift."""
    var marks = state.marks_in(group, service)
    var liftable = False
    if marks.halt:
        liftable = marks.halt.value().origin == HaltOrigin.UPDATER and marks.halt.value().target != version
    for i in range(len(marks.halt_seen)):
        if origin_of_report(marks.halt_seen[i].report) != HaltOrigin.UPDATER:
            liftable = False
    if not liftable:
        return Optional[AuditEntry]()
    var halt = marks.halt.take()
    var entry = AuditEntry.of(actor, String("lift_halt"))
    entry.service = Optional[String](service.copy())
    entry.node_id = Optional[String](halt.node_id.copy())
    if group:
        entry.host_group = Optional[String](group.value().as_str())
    entry.reason = Optional[String](String(version, " set by ", set_by))
    var reports = List[HaltAck]()
    reports.append(HaltAck.of_halt(halt))
    for i in range(len(marks.halt_seen)):
        reports.append(marks.halt_seen[i].copy())
    marks.halt_seen = List[HaltAck]()
    for i in range(len(reports)):
        var kept = List[HaltAck]()
        for j in range(len(marks.halt_acked)):
            if marks.halt_acked[j].node_id != reports[i].node_id:
                kept.append(marks.halt_acked[j].copy())
        kept.append(reports[i].copy())
        marks.halt_acked = kept^
    marks.halt_generation = counted(marks.halt_generation)
    state.put_marks_in(group, service, marks^)
    return Optional[AuditEntry](entry^)


def standing_halt(state: OpsState, group: Optional[GroupName], service: String) -> Optional[Halt]:
    """The standing halt of `service` in `state`, if any: the halt in `group`, when it is a service made for one
    (`standing`)."""
    return state.halt_in(group, service)


def stops(marks: ServiceOps, version: Version) -> Bool:
    """Whether the standing halt in `marks`, if any, holds every host while `version` is desired
    (`HaltScope.holds_every_host`): what stops an update plan."""
    var scope = halt_scope_of_marks(marks)
    return Bool(scope) and scope.value().holds_every_host(Optional[Version](version.copy()))


def decide[
    B: Backend
](
    ops: OpsStore[B],
    services: Services,
    wants: SMap[Desired],
    service: String,
    fleet: Fleet,
    id: HostId,
    now: Int,
) -> Decision:
    """`Gate.HALTED` for a host a standing halt of the service holds (`HaltScope.holds`: every host while the desired
    version is one the halt was raised for, else the hosts that reported it); for a host that holds a halt of the service of
    its own (its beat's `local_halt`), `Gate.HALTED_HERE`, or `Gate.STALE_HALT_HERE` when the generation it holds is above
    the service's (the one this coordinator issued last, which only grows); and `decide_marked` (which holds the versions
    marked bad) for the rest. A halt is checked first, so that a halted host is told nothing: not an order, and not the
    reason a version is bad. The halt, the generation and the bad versions are read under one lock. A host's own halt comes
    next: it refuses every order of the service (`halted`), so it is told why it is held, never the `failed_here` its
    refusal would read as."""
    var def_ = services.get(service)
    var group = Optional[GroupName]()
    if def_:
        group = group_of(def_.value())
    var state = ops.state()
    var scope = halt_scope_of(state.halt_in(group, service), state.halt_seen_in(group, service))
    var issued = state.halt_generation_in(group, service)
    var bad = List[Version]()
    var marks = state.services.get(service)
    if marks:
        bad = marks.value().bad.copy()
    return decide_scoped(scope, issued, bad, services, wants, service, fleet, id, now)


def generations[B: Backend](ops: OpsStore[B], services: Services) -> SMap[UInt64]:
    """The generation of every service an operator has cleared a halt of, by name, of the services `services` defines (in a
    group, the generations of the group's packages). The ops file keeps the generation of a service that is no longer
    defined (it counts on if the service comes back), but an agent reads at most a services file's worth of them and
    refuses an answer with more, so only the defined ones are told."""
    var group = group_of_services(services)
    var state = ops.state()
    var out = SMap[UInt64]()
    var names = services.names()
    for i in range(len(names)):
        var generation = state.halt_generation_in(group, names[i])
        if generation > 0:
            out.put(names[i], generation)
    return out^
