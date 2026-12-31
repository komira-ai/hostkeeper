# =============================================================================
# testing_host_groups.mojo -- what the tests of the `HostGroups` calls share.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/host_groups_support.rs: a coordinator over an in-memory store and an enrollment
# over in-memory records (both can be told to fail), enrolled hosts, groups put and their desired versions and marks seeded, and
# the state a refused call must leave as it was. A call that refuses is read back as the number of its refusal.
#
# Differences from the Rust: the enrollment is the `FakeEnrolled` (testing.mojo), whose hosts are enrolled by `enroll`; the
# desired versions are seeded without a release (the CI set route is the Releases calls', a later step).
# =============================================================================

from hostkeeper_proto.hostgroups import (
    GetHostGroupRequest,
    HostGroup as ProtoHostGroup,
    ListHostGroupsRequest,
    MoveHostRequest,
    MoveHostResponse,
    PutHostGroupRequest,
    PutHostGroupResponse,
    RemoveHostGroupRequest,
    RolloutPolicy,
    RollbackMode,
    Canary,
    DeferBackoff,
    FailThreshold,
    MaintenancePolicy,
    PolicyStage,
    FailedHosts as ProtoFailedHosts,
)
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Heartbeat, HostId, Identity, ServiceBeat, ServiceReply, UpdateResult, Version

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE, TARGET_FEATURE

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Held
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.rollouts import Pause
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.assignment import ServiceAssignments
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step
from hostkeeper_coordinator_store.ops_state import Exclusion, HostOps, OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing_forces import set_with_release
from hostkeeper_coordinator_fleet.testing import beat_of, heartbeat_request, new_daemon, runs, service_beat, who
from hostkeeper_decide.testing import digest

from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_coordinator_groups.host_move import host_groups_move
from hostkeeper_coordinator_groups.host_group_put import host_groups_put
from hostkeeper_coordinator_groups.operator_host_groups import HostGroupsRefused
from hostkeeper_coordinator_groups.testing import FakeEnrolled, GroupsRig, caller

comptime REASON: StaticString = "for the tests"
comptime SELF: StaticString = "hostkeeper"
"""The package every group lists."""


struct World(Movable):
    """A coordinator at 2000 s over a fake, with an enrollment of in-memory records."""

    var rig: GroupsRig
    var enrolled: FakeEnrolled
    var seams: NoSeams

    def __init__(out self) raises:
        self.rig = GroupsRig()
        self.rig.at(2000)
        self.enrolled = FakeEnrolled()
        self.seams = NoSeams()

    def enroll(self, host: String):
        """Enrolls the host `host`, in no group."""
        self.enrolled.enroll(host, "storage", "")

    def put_with(
        mut self,
        name: String,
        packages: List[String],
        policy: Optional[RolloutPolicy] = Optional[RolloutPolicy](),
        if_generation: Optional[UInt64] = Optional[UInt64](),
    ) raises HostGroupsRefused -> PutHostGroupResponse:
        """Puts the group `name` listing `packages` with `policy`, replacing generation `if_generation`."""
        return host_groups_put(self.rig.c, self.seams, self.enrolled, caller(), put_of(body(name, packages, policy), if_generation))

    def put(
        mut self, name: String, packages: List[String], if_generation: Optional[UInt64] = Optional[UInt64]()
    ) raises HostGroupsRefused -> PutHostGroupResponse:
        """`put_with` with no policy."""
        return self.put_with(name, packages, Optional[RolloutPolicy](), if_generation)

    def move_to(mut self, host: String, group: String) raises HostGroupsRefused -> MoveHostResponse:
        """Moves the host `host` into the group `group` (empty: none)."""
        return host_groups_move(self.rig.c, self.seams, self.enrolled, caller(), move_of(host, group))

    def seed_desired(mut self, group: String, package: String, version: String) raises:
        """Gives the group `group` the desired version `version` of `package`, as an audited change of the operations state."""
        var staged = self.rig.c.core.desired.stage_open()
        var held = staged.after.host_groups.groups.get(group).value().copy()
        _ = held.desired.insert(
            package, GroupDesired(Version.parse(version), 1, Optional[String](), Optional[Version]())
        )
        _ = staged.after.host_groups.groups.insert(group, held^)
        var open = self.rig.c.core.ops.open_change_staged(staged^)
        var entries = List[AuditEntry]()
        entries.append(AuditEntry.new("test", "seed"))
        _ = self.rig.c.core.ops.land_staged(open^, entries^)

    def seed_min_version(mut self, group: String, package: String, version: String) raises:
        """Sets the minimum version of `package` in the group `group`, as an audited change of the operations state."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
        var marks = packages.get(package).or_else(GroupMarks())
        marks.min_version = Optional[Version](Version.parse(version))
        _ = packages.insert(package, marks^)
        _ = open.state.host_groups.groups.insert(group, packages^)
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def flag(mut self, n: Int) raises:
        """The coordinator's `--live-rollouts` set to `n`: the most services that roll at once in the whole cluster, which a
        group's `live_rollouts` can only lower."""
        self.rig.c.core.lock_fleet(self.seams)
        var state = self.rig.c.core.take_state()
        state.fleet.set_live_rollouts(n)
        self.rig.c.core.put_state(state^)
        self.rig.c.core.unlock_fleet()

    def seed_pause(mut self, group: String, package: String, paused: Bool) raises:
        """Pauses (or resumes) the rollout of `package` in the group `group`, as an audited change of the operations state."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
        var marks = packages.get(package).or_else(GroupMarks())
        marks.rollout.paused = Optional[Pause]()
        if paused:
            marks.rollout.paused = Optional[Pause](Pause(String("operator"), String("looking")))
        _ = packages.insert(package, marks^)
        _ = open.state.host_groups.groups.insert(group, packages^)
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def seed_halt(mut self, group: String, package: String, version: String, halted: Bool) raises:
        """Halts (or clears the halt of) `package` in the group `group` at `version`, as an audited change."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
        var marks = packages.get(package).or_else(GroupMarks())
        marks.halt = Optional[Halt]()
        if halted:
            marks.halt = Optional[Halt](
                Halt(String("x"), String("artifact_changed"), Version.parse(version), Optional[UpdateResult](), HaltOrigin.UPDATER)
            )
        _ = packages.insert(package, marks^)
        _ = open.state.host_groups.groups.insert(group, packages^)
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def seed_bad(mut self, package: String, version: String, marked: Bool) raises:
        """Marks `version` of `package` bad (or lifts every mark), as an audited change of the operations state."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        var marks = open.state.services.get(package).or_else(ServiceOps())
        marks.bad = List[Version]()
        if marked:
            marks.bad.append(Version.parse(version))
        _ = open.state.services.insert(package, marks^)
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def group_seams(self) raises -> GroupSeams[FakeEnrolled]:
        """The seams a heartbeat is decided over: the groups, the operations state and the enrollment as they are now."""
        return GroupSeams[FakeEnrolled](
            self.enrolled.copy(),
            self.rig.c.core.desired.held_copy(),
            self.rig.c.core.ops.state(),
            self.rig.c.core.services.copy(),
        )

    def beat(mut self, host: String, services: List[String]) raises:
        """The host `host` (of the role `storage`) heartbeats that it runs each of `services` at 1.0, healthy, as a daemon of this
        release that lists the installer `apt`."""
        var listed = List[Tuple[String, String]]()
        for i in range(len(services)):
            listed.append((services[i].copy(), String("1.0")))
        _ = self.told(host, listed)

    def told(mut self, host: String, running: List[Tuple[String, String]]) raises -> String:
        """What the host `host` (of the role `storage`) is told when it heartbeats that it lists `hostkeeper` and runs each
        `(package, version)` of `running`, healthy, as a daemon of this release that lists the installer `apt` and takes the
        rollback: `install svc`, `update svc`, `uninstall svc`, `force_rollback svc`, or an empty text for no order."""
        var listed = List[ServiceBeat]()
        listed.append(runs(String(SELF), "1.0"))
        for i in range(len(running)):
            listed.append(runs(running[i][0], running[i][1]))
        return self.told_beats(host, listed^)

    def told_beats(mut self, host: String, var listed: List[ServiceBeat], role: String = "storage") raises -> String:
        """What the host `host` is told when it heartbeats the services `listed` (`told`)."""
        var names = List[String]()
        for i in range(len(listed)):
            names.append(listed[i].name.copy())
        var identity = who(host, role)
        var features = new_daemon()
        features.append(String("install-v1"))
        features.append(String(FORCE_ROLLBACK_FEATURE))
        hear_installers(self.rig.c.core, identity, names, features.copy())
        var made = beat_of(features, listed^)
        var seams = self.group_seams()
        var answered = heartbeat_with_orders(self.rig.c.core, seams, identity.copy(), made^, TrustedRootSaid())
        if answered.order:
            ref order = answered.order.value()
            if order.kind == Order.INSTALL:
                return "install " + order.service
            if order.kind == Order.UNINSTALL:
                return "uninstall " + order.service
            if order.kind == Order.UPDATE:
                return "update " + order.service
            if order.kind == Order.FORCE_ROLLBACK:
                return "force_rollback " + order.service
            if order.kind == Order.ABORT:
                return "abort " + order.service + " " + order.order_id
            return "other"
        if answered.answer.reply == ServiceReply.nothing():
            return String()
        return "update"

    def set_json(mut self, service: String, body: String, n: Int = 1) raises:
        """CI sets `service` from `body` (a JSON desired state) with the release whose one platform lists the entry `apt` pinned
        by the digest `n`, in a coordinator without host groups."""
        var wanted = StoreDesired.parse(body)
        var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(n), '"}]}}')
        var release = Kept.new(parse_document(targets), Optional[Digest]())
        _ = self.rig.c.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))
        self.rig.c.core.waits.changed()

    def deploy(mut self, named: String, package: String, version: String, n: Int) raises:
        """CI registers the release `n` of `package` at `version`, and the operator sets it as the desired version in the group
        `named` (empty: each group that lists the package)."""
        set_with_release(self.rig.c.core.desired, package, version, n)
        var groups = self.rig.c.core.desired.held_copy().host_groups.groups.copy()
        for i in range(len(groups)):
            var listed = False
            for j in range(len(groups.value_at(i).packages)):
                if groups.value_at(i).packages[j] == package:
                    listed = True
            if listed and (named == "" or named == groups.key_at(i)):
                self.seed_desired(groups.key_at(i), package, version)

    def host(mut self, host: String, group: String) raises:
        """The enrolled host `host`, in the group `group` and not moving."""
        self.enroll(host)
        _ = self.move_to(host, group)
        _ = self.enrolled.set_membership(host, group, Optional[String]())
        self.rig.c.core.lock_fleet(self.seams)
        var state = self.rig.c.core.take_state()
        state.fleet.moves.drop(HostId.parse(host))
        self.rig.c.core.put_state(state^)
        self.rig.c.core.unlock_fleet()

    def role_of(self, host: String, package: String) raises -> String:
        """The role the fleet recorded for the host `host` under `package`."""
        var fleet = self.rig.c.core.fleet_state().fleet.copy()
        var found = fleet.get_in(package, HostId.parse(host))
        if not found:
            return "unheard"
        return found.value().role.copy()

    def moving(self, host: String) raises -> Bool:
        """Whether the fleet holds the host `host` back for its move."""
        return self.rig.c.core.fleet_state().fleet.holds_moving(HostId.parse(host))

    def seed_last_good(mut self, group: String, package: String, version: String, force_generation: UInt64) raises:
        """Marks `version` as the last good version of `package` in the group `group`, and its force generation `force_generation`."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        var packages = open.state.host_groups.groups.get(group).or_else(OrderedMap[GroupMarks]())
        var marks = packages.get(package).or_else(GroupMarks())
        marks.last_good = Optional[Version](Version.parse(version))
        marks.force_generation = force_generation
        _ = packages.insert(package, marks^)
        _ = open.state.host_groups.groups.insert(group, packages^)
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def seed_uninstall_generation(mut self, package: String, generation: UInt64) raises:
        """Gives the package `package` the uninstall generation `generation`, as an audited change of the operations state."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        var entries = open.state.assignments.get(package).or_else(ServiceAssignments())
        entries.uninstall_generation = generation
        _ = open.state.assignments.insert(package, entries^)
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def set_labels(mut self, node_id: String, pairs: List[Tuple[String, String]]) raises:
        """An operator's `set_labels` of the host `node_id`: its labels become `pairs` (none: no labels), as an audited change
        that raises the host's facts generation."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        if len(pairs) == 0:
            _ = open.state.hosts.remove(node_id)
        else:
            var labels = OrderedMap[String]()
            for i in range(len(pairs)):
                _ = labels.insert(pairs[i][0], pairs[i][1])
            _ = open.state.hosts.insert(node_id, HostOps(labels^))
        var entry = AuditEntry.new("operator", "set_labels")
        entry.node_id = Optional[String](node_id.copy())
        _ = self.rig.c.core.ops.land(open^, entry^)

    def exclude(mut self, service: String, node_id: String) raises:
        """An operator's exclusion of the host `node_id` from `service`, as an audited change of the operations state."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.excluded.append(Exclusion(service.copy(), node_id.copy(), String("disk replaced")))
        var entry = AuditEntry.new("operator", "exclude")
        entry.service = Optional[String](service.copy())
        entry.node_id = Optional[String](node_id.copy())
        _ = self.rig.c.core.ops.land(open^, entry^)

    def seed_record(mut self, host: String, role: String, group: String) raises:
        """Adds an inventory record of `host` that names the group `group` (and the role `role`)."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.inventory.append(
            InventoryRecord(
                host.copy(), role.copy(), group.copy(), List[String](), String(), String(), String(), "alice", 1, 0,
                Optional[RecordUse](), Optional[Platform](),
            )
        )
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def seed_run(mut self, host: String, group: String, step: Step) raises:
        """Replaces the maintenance runs by one run `r1` that holds `host` of `group` at `step`."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.maintenance_runs = List[Run]()
        open.state.maintenance_runs.append(self._run(host, group, step))
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def interleave_run(mut self, host: String, group: String, step: Step):
        """Another coordinator starts a run that holds `host` at `step`, unseen until the next change reads the state."""
        var rival = self.ops()
        rival.maintenance_runs.append(self._run(host, group, step))
        self.rig.c.core.ops.interleave(rival^)

    def _run(self, host: String, group: String, step: Step) -> Run:
        var run = Run("r1", "test", "alice", 1)
        var row = RunHost(host.copy(), step, 0)
        row.host_group = group.copy()
        run.hosts.append(row^)
        return run^

    def clear_records(mut self) raises:
        """Drops every inventory record."""
        var open = self.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.inventory = List[InventoryRecord]()
        _ = self.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def group(self, name: String) -> HostGroup:
        """The group `name` as the store holds it."""
        return self.rig.c.core.desired.held_copy().host_groups.groups.get(name).value().copy()

    def ops(self) -> OpsState:
        """The operations state."""
        return self.rig.c.core.ops.state()

    def audit(self) raises -> List[AuditEntry]:
        """Every audit entry, oldest first."""
        return self.rig.c.core.ops.audit_after(0)

    def audit_after(self, skip: Int) raises -> List[AuditEntry]:
        """The audit entries after the first `skip`."""
        var all = self.audit()
        var out = List[AuditEntry]()
        for i in range(skip, len(all)):
            out.append(all[i].copy())
        return out^

    def membership(self, host: String) -> String:
        """The record of the host as text: its group, then the group it moves from when it does."""
        var found = self.enrolled.get(host)
        if not found:
            return "none"
        var text = found.value().host_group
        if found.value().moving_from:
            text += " <- " + found.value().moving_from.value()
        return text^

    def intents(self) -> List[String]:
        """The uninstall intents as `package host generation`, by package then host."""
        var out = List[String]()
        var all = self.ops().assignments.copy()
        for i in range(len(all)):
            var held = all.value_at(i).uninstall.copy()
            for j in range(len(held)):
                out.append(all.key_at(i) + " " + held.key_at(j) + " " + String(held.value_at(j)))
        return out^

    def state(self) raises -> Snapshot:
        """What a refused call must leave as it was: the desired state and the operations state the fake holds, and the record of
        each enrolled host."""
        var members = String()
        var all = self.enrolled.enrolled_hosts()
        for i in range(len(all)):
            members += all[i].node_id + "=" + self.membership(all[i].node_id) + ";"
        return Snapshot(self.rig.fake.desired(), self.rig.fake.ops(), members^)


struct Snapshot(Copyable, Movable):
    """The desired state, the operations state and the enrolled hosts' records at a moment."""

    var desired: Held
    var ops: OpsState
    var members: String

    def __init__(out self, var desired: Held, var ops: OpsState, var members: String):
        self.desired = desired^
        self.ops = ops^
        self.members = members^

    def same(self, other: Self) -> Bool:
        """Whether nothing differs between the two."""
        return self.desired == other.desired and self.ops == other.ops and self.members == other.members


def body(name: String, packages: List[String], policy: Optional[RolloutPolicy] = Optional[RolloutPolicy]()) -> ProtoHostGroup:
    """The body of a group."""
    return ProtoHostGroup(name.copy(), packages.copy(), policy.copy())


def empty_policy() -> RolloutPolicy:
    """A policy that names nothing (`RolloutPolicy::default()`)."""
    return RolloutPolicy(
        List[PolicyStage](),
        Optional[Canary](),
        0,
        RollbackMode(0),
        Optional[FailThreshold](),
        Optional[DeferBackoff](),
        Optional[UInt32](),
        0,
        Optional[UInt32](),
        Optional[MaintenancePolicy](),
        ProtoFailedHosts(0),
        False,
    )


def put_of(body: ProtoHostGroup, if_generation: Optional[UInt64]) -> PutHostGroupRequest:
    """A `Put` of `body`."""
    return PutHostGroupRequest(Optional[ProtoHostGroup](body.copy()), if_generation.copy(), String(REASON))


def move_of(host: String, group: String) -> MoveHostRequest:
    """A `Move` of `host` into `group`."""
    return MoveHostRequest(host.copy(), group.copy(), String(REASON))


def remove_of(group: String) -> RemoveHostGroupRequest:
    """A `Remove` of `group`."""
    return RemoveHostGroupRequest(group.copy(), String(REASON))


def list_of(limit: UInt32, page_token: String) -> ListHostGroupsRequest:
    """A `List` of `limit` groups after `page_token`."""
    return ListHostGroupsRequest(limit, page_token.copy())


def get_of(group: String, limit: UInt32, page_token: String) -> GetHostGroupRequest:
    """A `Get` of `group`: `limit` hosts after `page_token`."""
    return GetHostGroupRequest(group.copy(), limit, page_token.copy())


def packages_of(*names: String) -> List[String]:
    """The list of packages `names`."""
    var out = List[String]()
    for n in names:
        out.append(String(n))
    return out^


def operator_entry(seq: UInt64, action: String, group: Optional[String], node: Optional[String], reason: String) -> AuditEntry:
    """The audit entry `seq` of `action` by the operator about `group` and `node`, with `reason`."""
    var entry = AuditEntry.new("operator", action)
    entry.seq = seq
    entry.node_id = node.copy()
    entry.host_group = group.copy()
    entry.reason = Optional[String](reason.copy())
    return entry^


def cancelled(seq: UInt64, group: String, service: String, node: String) -> AuditEntry:
    """The entry `uninstall_cancelled` the coordinator writes for the intent of `node` for `service`, naming `group`."""
    var entry = AuditEntry.new("coordinator", "uninstall_cancelled")
    entry.seq = seq
    entry.service = Optional[String](service.copy())
    entry.node_id = Optional[String](node.copy())
    entry.host_group = Optional[String](group.copy())
    return entry^


def hear_installers[B: Backend](core: Core[B], identity: Identity, packages: List[String], var features: List[String]) raises:
    """Notes that the daemon of `identity` announces `target-v1`, lists `apt` and runs each package of `packages` with it, as its
    heartbeat over gRPC says it."""
    var services = List[ProtoServiceBeat]()
    for i in range(len(packages)):
        services.append(service_beat(packages[i], Optional[String](String("apt"))))
    var installers = List[String]()
    installers.append(String("apt"))
    _ = core.hear_installers(
        identity.host_id.copy(), heartbeat_request(features^, installers^, services^, Optional[UInt64]())
    )


comptime NONE: Int = -1
"""What `refusal_of_*` answers for a call that was not refused."""


def refusal_of_put(mut world: World, name: String, packages: List[String], if_generation: Optional[UInt64] = Optional[UInt64]()) -> Int:
    """The number of the refusal of a `Put` of the group `name`, or `NONE` when it was made."""
    try:
        _ = world.put(name, packages, if_generation)
    except refused:
        return refused.number
    return NONE


def refusal_of_move(mut world: World, host: String, group: String) -> Int:
    """The number of the refusal of a `Move` of `host` into `group`, or `NONE` when it was made."""
    try:
        _ = world.move_to(host, group)
    except refused:
        return refused.number
    return NONE
