# =============================================================================
# reconcile.mojo -- rolling a service back by itself: what the coordinator records about a version and what it does when a
# release fails on enough hosts.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/reconcile.rs (docs/design/host-updates.md, sections 3.8 and 5.3). `plan` is
# a pure function of a service's definition, its desired state, the marks the ops store holds for it, the fleet and the
# time; it says what to change and changes nothing. `reconcile` applies the answer after every heartbeat (`apply`), then
# enters the stages of the service's update plan it may enter by itself (`advance`, rollouts_advance.mojo).
#
# `Rollback`, `FailThreshold` and the definition fields are hostkeeper_decide's (settings.mojo, services.mojo);
# `is_release_failure_beat` is release_beat.mojo's; `COORDINATOR` and `CI` are consts.mojo's; `entry` is acks.mojo's
# `audit_entry`.
#
# Differences from the Rust:
# - the fleet is the `FleetState` (the verdicts the plan counts are the state's, not the pure fleet's), and a plan reads the
#   desired state as the decision's `Desired`; `apply` writes the store's own (the `set` of a version keeps the digest or the
#   release index CI registered for the version gone back to);
# - the commit the convergence names is not read by the plan, so it is left empty;
# - `apply` answers a `Failed` (the text of the Rust error) where the Rust returns its `Failed` enum;
# - a change of the ops store is the open and land pair; `Change` is a struct with a `kind`.
# =============================================================================

from log import ArgStr, Field, error, warn

from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.errors import OpsError, StoreError
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet, HostEntry
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import Rollback

from hostkeeper_coordinator_fleet.acks import audit_entry, drop_ack, stale_acks
from hostkeeper_coordinator_fleet.bridge import desired_of, group_of
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.converge_types import State
from hostkeeper_coordinator_fleet.convergence_of import convergence_of
from hostkeeper_coordinator_fleet.desired_groups import of_def
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.membership import Standing, standing
from hostkeeper_coordinator_fleet.rollouts_advance import advance


struct Change(Copyable, Equatable, Movable, Writable):
    """One thing `plan` says to do for a service."""

    comptime LAST_GOOD = 0
    """Records `version` as the last good one."""
    comptime CLEAR_LAST_GOOD = 1
    """Forgets the last good version."""
    comptime MARK_BAD = 2
    """Marks `version` bad: it is never ordered again, and CI cannot set it again; only the operator's unmark or a force
    lifts the mark."""
    comptime ROLL_BACK_TO = 3
    """Sets the desired version to `version`, the other desired fields as they are."""
    comptime DROP_ACK = 4
    """Drops the failure ack of the host with node id `node_id`."""
    comptime CANARY_FAILED = 5
    """The canary host `node_id` failed the release of `version`: noted in the fleet (`FleetState.note_failed_canary`), an
    alert while the version stays marked bad."""

    var kind: Int
    var version: Optional[Version]
    var node_id: String

    def __init__(out self, kind: Int, var version: Optional[Version], var node_id: String):
        self.kind = kind
        self.version = version^
        self.node_id = node_id^

    @staticmethod
    def last_good(var version: Version) -> Self:
        return Self(Self.LAST_GOOD, Optional[Version](version^), String())

    @staticmethod
    def clear_last_good() -> Self:
        return Self(Self.CLEAR_LAST_GOOD, Optional[Version](), String())

    @staticmethod
    def mark_bad(var version: Version) -> Self:
        return Self(Self.MARK_BAD, Optional[Version](version^), String())

    @staticmethod
    def roll_back_to(var version: Version) -> Self:
        return Self(Self.ROLL_BACK_TO, Optional[Version](version^), String())

    @staticmethod
    def drop_ack(var node_id: String) -> Self:
        return Self(Self.DROP_ACK, Optional[Version](), node_id^)

    @staticmethod
    def canary_failed(var node_id: String, var version: Version) -> Self:
        return Self(Self.CANARY_FAILED, Optional[Version](version^), node_id^)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.version == other.version and self.node_id == other.node_id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.LAST_GOOD:
            writer.write("LastGood(", self.version.value(), ")")
        elif self.kind == Self.CLEAR_LAST_GOOD:
            writer.write("ClearLastGood")
        elif self.kind == Self.MARK_BAD:
            writer.write("MarkBad(", self.version.value(), ")")
        elif self.kind == Self.ROLL_BACK_TO:
            writer.write("RollBackTo(", self.version.value(), ")")
        elif self.kind == Self.DROP_ACK:
            writer.write("DropAck(", self.node_id, ")")
        else:
            writer.write("CanaryFailed(", self.node_id, ", ", self.version.value(), ")")


def changes_text(changes: List[Change]) -> String:
    """The changes in order, written as the Rust `Debug` writes them, `;` between."""
    var out = String()
    for i in range(len(changes)):
        if i > 0:
            out += "; "
        out += String(changes[i])
    return out^


def _live(def_: ServiceDef, state: FleetState, ops: OpsState, now: Int) -> List[HostEntry]:
    """The hosts the service counts: those of its roles heard within the silence bound, but a pair an operator holds (never
    counted towards a rollback), an excluded host and one its selector leaves out."""
    var out = List[HostEntry]()
    var hosts = state.fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if not def_.roles.contains(hosts[i].host.role_name()) or not hosts[i].host.is_live(now):
            continue
        if state.fleet.is_held(def_.name, hosts[i].id):
            continue
        var node = state.fleet.node(hosts[i].id)
        if node and standing(def_, hosts[i].id, node.value(), ops, now) == Standing.DROPPED:
            continue
        out.append(hosts[i].copy())
    return out^


def plan(
    def_: ServiceDef, want: Desired, marks: ServiceOps, state: FleetState, ops: OpsState, now: Int
) -> List[Change]:
    """What to change for `def_` given its desired state `want`, the marks `marks` the ops store holds for it, and the fleet
    at `now`.

    Nothing for a `manual` service (a farm that never asks for a rollback keeps its files as they were), nothing in the
    quiet start (the coordinator has not heard the hosts that would outvote a few failures), nothing while the service is
    halted and nothing while a force of it stands. A pair an operator holds is not counted, as a failure or as a live host.
    Otherwise, the first that applies:

    1. the desired version has converged and baked and nothing holds a slot: record it as the last good version (unless it
       is, or is marked bad);
    2. the desired version is `min_version` and an older last good version is recorded: forget it, since the version before
       the first release with hooks is no rollback target;
    3. an older last good version is recorded, and the desired version is marked bad or failed its release on
       `FailThreshold.hosts` live hosts, or on a canary: mark it bad (unless it already is), then set the desired version
       to the last good one (only if that is `min_version` or later, else it is only marked). The mark comes first, so a
       stop between the two leaves a marked desired version, which this finishes on the next beat. The failures are the
       verdicts the fleet has counted, each once per host, order id and try; failure reports acked by an override do not
       count. A canary's release failure meets the threshold on its own, whatever `min_hosts` says, and is noted as a
       failed canary: a canary is a live host of a service with a canary that failed while the canary gate was still
       closed (fewer than its `count` hosts had baked at the desired version), when only the plan's first stage is
       ordered.

    Acks that no longer match their host's report are dropped whatever else is planned."""
    var changes = List[Change]()
    var stale = stale_acks(def_.name, marks, state)
    for i in range(len(stale)):
        changes.append(Change.drop_ack(stale[i].copy()))
    var rest = _decide(def_, want, marks, state, ops, now)
    for i in range(len(rest)):
        changes.append(rest[i].copy())
    return changes^


def _decide(
    def_: ServiceDef, want: Desired, marks: ServiceOps, state: FleetState, ops: OpsState, now: Int
) -> List[Change]:
    var none = List[Change]()
    # A force that stands suspends the automatic rollback of its service: the operator chose the version, and only CI's next
    # version or another force ends it.
    if def_.rollback != Rollback.AUTOMATIC or state.fleet.is_quiet(now) or marks.halt or marks.force:
        return none^
    var wanted = want.version.copy()
    var service = def_.name.copy()
    var live = _live(def_, state, ops, now)
    var older = Optional[Version]()
    if marks.last_good and marks.last_good.value() != wanted:
        older = marks.last_good.copy()
    var marked = False
    for i in range(len(marks.bad)):
        if marks.bad[i] == wanted:
            marked = True
    var settled = convergence_of(def_, Optional[Desired](want.copy()), state.fleet, ops, now, String()).state == State.CONVERGED
    if settled:
        for i in range(len(live)):
            if state.fleet.holds_slot(service, live[i].id, live[i].host, now):
                settled = False
                break
    var recorded = Bool(marks.last_good) and marks.last_good.value() == wanted
    if settled and not recorded and not marked:
        var out = List[Change]()
        out.append(Change.last_good(wanted.copy()))
        return out^
    var floored = Bool(def_.min_version) and def_.min_version.value().same_release(wanted)
    if floored:
        var out = List[Change]()
        if older:
            out.append(Change.clear_last_good())
        return out^
    if not older:
        return none^
    var back = older.take()
    var counted = List[HostId]()
    var verdicts = state.verdicts_of(service, wanted)
    for i in range(len(verdicts)):
        var is_live = False
        for j in range(len(live)):
            if live[j].id == verdicts[i].host:
                is_live = True
        if not is_live:
            continue
        var node = verdicts[i].host.as_str()
        var acked = False
        for j in range(len(marks.failure_acked)):
            if marks.failure_acked[j].node_id == node and marks.failure_acked[j].report == verdicts[i].report:
                acked = True
        if not acked:
            counted.append(verdicts[i].host.copy())
    var canary = Optional[String]()
    if len(counted) > 0 and canary_open(def_, want, state.fleet, now):
        canary = Optional[String](counted[0].as_str())
    if not marked and not canary and len(counted) < def_.rollback_after_failed.hosts(len(live)):
        return none^
    var changes = List[Change]()
    if not marked:
        if canary:
            changes.append(Change.canary_failed(canary.take(), wanted.copy()))
        changes.append(Change.mark_bad(wanted.copy()))
    # The last good version is a target only at or above the floor.
    if not def_.min_version or back.at_least(def_.min_version.value()):
        changes.append(Change.roll_back_to(back^))
    return changes^


def canary_open(def_: ServiceDef, want: Desired, fleet: Fleet, now: Int) -> Bool:
    """Whether the canary gate of `def_` is still closed for `want`: the service has a canary and fewer than its `count`
    member hosts have baked at the desired version. While it is, only the canary hosts, the first stage of the plan, are
    ordered the desired version."""
    if not def_.canary:
        return False
    var baked = 0
    var hosts = fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if not def_.roles.contains(hosts[i].host.role_name()) or fleet.is_held(def_.name, hosts[i].id):
            continue
        if (
            hosts[i].host.beat.version == want.version
            and fleet.is_up(def_.name, hosts[i].id, hosts[i].host, now)
            and fleet.bake_beats(def_.name, hosts[i].id, want.version) >= def_.bake_beats
        ):
            baked += 1
    return baked < def_.canary.value().count


struct Failed(Copyable, Movable, Writable):
    """Why a change `plan` asked for was not made: the ops file or the desired state could not be written."""

    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    @staticmethod
    def ops(why: OpsError) -> Self:
        """`the ops file could not be written: {why}`."""
        return Self(String("the ops file could not be written: ", why))

    @staticmethod
    def desired(why: StoreError) -> Self:
        """`the desired state could not be written: {why}`."""
        return Self(String("the desired state could not be written: ", why))

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _audited(def_: ServiceDef, action: String, reason: String) -> AuditEntry:
    """The entry of `action` by the coordinator for the service of `def_`, in its group, with `reason`."""
    var audit = audit_entry(String(COORDINATOR), action, def_.name, reason)
    var group = group_of(def_)
    if group:
        audit.host_group = Optional[String](group.value().as_str())
    return audit^


def _set_last_good[
    B: Backend
](ops: OpsStore[B], def_: ServiceDef, last_good: Optional[Version], var audit: AuditEntry) raises OpsError:
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.marks_in(group_of(def_), def_.name)
    marks.last_good = last_good.copy()
    open.state.put_marks_in(group_of(def_), def_.name, marks^)
    _ = ops.land(open^, audit^)


def _mark_bad[
    B: Backend
](ops: OpsStore[B], def_: ServiceDef, version: Version, var audit: AuditEntry) raises OpsError:
    # Raising: in memory first, so that a failed write still stops the orders.
    var open = ops.open_change(Write.AFTER_MEMORY)
    # The versions marked bad are the package's in every group: its own marks, not the group's.
    var marks = ServiceOps()
    var held = open.state.services.get(def_.name)
    if held:
        marks = held.take()
    marks.bad.append(version.copy())
    _ = open.state.services.insert(def_.name, marks^)
    _ = ops.land(open^, audit^)


def apply[
    B: Backend
](
    def_: ServiceDef,
    want: StoreDesired,
    change: Change,
    ops: OpsStore[B],
    store: DesiredStore[B],
    mut state: FleetState,
) raises Failed:
    """Makes one change `plan` asked for: the marks and the audit in the ops store, the desired state in the desired store,
    the canary in the fleet."""
    var service = def_.name.copy()
    var group = group_of(def_)
    if change.kind == Change.LAST_GOOD:
        var version = change.version.value().copy()
        try:
            _set_last_good(ops, def_, Optional[Version](version.copy()), _audited(def_, String("last_good"), version.as_str()))
        except why:
            raise Failed.ops(why)
    elif change.kind == Change.CLEAR_LAST_GOOD:
        var why_text = String("the desired version is the first with update hooks")
        try:
            _set_last_good(ops, def_, Optional[Version](), _audited(def_, String("clear_last_good"), why_text))
        except why:
            raise Failed.ops(why)
    elif change.kind == Change.MARK_BAD:
        var version = change.version.value().copy()
        var audit = _audited(def_, String("mark_bad"), String(version, " failed its release on enough hosts"))
        try:
            _mark_bad(ops, def_, version, audit^)
        except why:
            raise Failed.ops(why)
    elif change.kind == Change.ROLL_BACK_TO:
        var version = change.version.value().copy()
        warn["rolling back", "hostkeeper_coordinator_fleet.reconcile"](
            Field("service", ArgStr(service.copy())),
            Field("from", ArgStr(want.version.as_str())),
            Field("to", ArgStr(version.as_str())),
        )
        try:
            if group:
                _ = store.set_group_version(group.value(), service, version)
                return
            var back = want.copy()
            # The release of the version gone back to (its package digest or its release index), as CI registered it, if it
            # did: the hosts of each platform are ordered that version's own package.
            back.set_release(store.digests(service).get(version))
            back.version = version^
            store.set(service, back^)
        except why:
            raise Failed.desired(why)
    elif change.kind == Change.CANARY_FAILED:
        state.note_failed_canary(service, change.version.value().copy(), change.node_id)
    else:
        var why_text = String(change.node_id, " reports something else now")
        try:
            drop_ack(ops, service, change.node_id, why_text, Write.AFTER_MEMORY)
        except why:
            raise Failed.ops(why)


def reconcile[
    B: Backend
](def_: ServiceDef, ops: OpsStore[B], store: DesiredStore[B], mut state: FleetState, now: Int):
    """Plans and makes the changes for `def_` at `now`, after a heartbeat, then enters the stages of its update plan it may
    enter by itself (`advance`). A change that fails is logged and the rest are left for the next beat: the heartbeat is
    answered either way. A service with no desired state has nothing to plan."""
    var held = of_def(store, def_)
    if not held:
        return
    var want = desired_of(held.value())
    var snapshot = ops.state()
    var marks = snapshot.marks_in(group_of(def_), def_.name)
    var changes = plan(def_, want, marks, state, snapshot, now)
    for i in range(len(changes)):
        try:
            apply(def_, held.value(), changes[i], ops, store, state)
        except why:
            error["a rollback change was not made", "hostkeeper_coordinator_fleet.reconcile"](
                Field("service", ArgStr(def_.name.copy())),
                Field("why", ArgStr(String(why))),
            )
            return
    # The plan reads the desired state the changes above left: a rollback starts it over.
    var after = of_def(store, def_)
    if after:
        advance(def_, desired_of(after.value()), ops, state, now)
