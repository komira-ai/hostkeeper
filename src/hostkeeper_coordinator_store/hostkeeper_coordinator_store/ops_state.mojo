# =============================================================================
# ops_state.mojo -- everything the operations state holds.
# =============================================================================
#
# The port of the data, the serde form and the default of crates/hostkeeper-coordinator/src/ops.rs up to `OpsState`
# (lines 114-430): `HostOps` (an operator's labels of a host), `Exclusion` (a host taken out of a service), `ServiceOps`
# (the marks of one service) and `OpsState` (the hosts, the exclusions, the services, the ring of the last changes, the
# holds, the assignments, the inventory, the plan positions, the groups' marks and the maintenance runs) with `SCHEMA`,
# `is_empty`, `without_defaults` and the default. Each denies unknown fields, and each key a build added is left out of
# the JSON while it holds nothing, so a file that never held one keeps the shape the release before reads.
#
# `rollouts` is `#[serde(skip)]` in Rust (the halts file beside the ops file keeps it): it is held, compared and
# defaulted here, never read from nor written to the ops state's JSON.
#
# Also here: the per-group accessors of `OpsState` (host_groups.rs, lines 633-810: `group_marks`, `drop_group_packages`,
# `drop_group`, `marks_in`, `halt_in`, `halt_acked_in`, `halt_seen_in`, `halt_generation_in`, `edit_marks_in`, `put_marks_in`,
# `rollout_in`, `set_rollout_in`). They answer copies where the Rust answers references; `edit_marks_in` takes a `MarksEdit`
# in place of the closure; `put_marks_in` is public.
#
# Not ported: `OpsStore` is ops_store.mojo's, the audit trait `AuditBy` and `announce` are audit.mojo's, the `OpsError` enum is
# errors.mojo's; `parse` (the reader of the ops file, which only the files backend calls), the file, the halts file and the
# marker's ... are the files backend's. The caps `MAX_HOSTS`, `MAX_EXCLUDED`, `MAX_LABELS`, `MAX_LABEL_BYTES` and
# `MAX_REASON_BYTES` are kept as constants; the service layer's changes check them.
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    expect_object,
    field_names,
    json_array,
    member,
    opt_string,
    present,
    read_array,
    read_string,
    req_string,
    req_u32,
    struct_object,
    u64_or,
)
from hostkeeper_coordinator_store.assignment import ServiceAssignments, read_version
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.groups_marks import GroupMarks, GroupsMarks, distinct_keys
from hostkeeper_coordinator_store.halts import FailureAck, Halt, HaltAck, acks_to_json, read_acks
from hostkeeper_coordinator_store.holds import HoldMark
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.maintenance_runs import Run
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.rollouts import Rollout
from hostkeeper_coordinator_store.trusted_publishers import TrustedPublisher


comptime SCHEMA: UInt32 = 1
"""The schema of the ops state this build writes and the newest it reads."""

comptime MAX_HOSTS: Int = 4096
"""The most hosts with labels the state holds."""

comptime MAX_EXCLUDED: Int = 4096
"""The most exclusions the state holds."""

comptime MAX_LABELS: Int = 8
"""The most labels one host has."""

comptime MAX_LABEL_BYTES: Int = 32
"""The most bytes a label's key or value has."""

comptime MAX_REASON_BYTES: Int = 256
"""The most bytes of a reason."""


struct HostOps(Copyable, Equatable, Movable, Writable):
    """The labels of one host. `deny_unknown_fields`."""

    var labels: OrderedMap[String]
    """Label key to value, set by an operator only."""

    def __init__(out self):
        """No labels: what `HostOps::default()` is."""
        self.labels = OrderedMap[String]()

    def __init__(out self, var labels: OrderedMap[String]):
        self.labels = labels^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The host `value` spells: `labels` optional, a member this type does not name refused."""
        var obj = struct_object(value, "struct HostOps", "labels?", strict)
        deny_unknown(obj, field_names(String("labels")))
        var labels = OrderedMap[String]()
        var found = member(obj, "labels", strict)
        if found:
            var table = found.take()
            expect_object(table, "a map")
            var keys = distinct_keys(table)
            for i in range(len(keys)):
                var one = member(table, keys[i], False)
                _ = labels.insert(keys[i], read_string(one.take()))
        return Self(labels^)

    def to_json(self) -> JsonValue:
        """The host as serde writes it: `labels` always, its keys in order."""
        var table = ObjectWriter(True)
        for i in range(len(self.labels)):
            table.put_string(self.labels.key_at(i), self.labels.value_at(i))
        var w = ObjectWriter(False)
        w.put("labels", table^.build())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.labels == other.labels

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HostOps { labels: ", len(self.labels), " }")


struct Exclusion(Copyable, Equatable, Movable, Writable):
    """A host an operator took out of a service. `deny_unknown_fields`, every field required."""

    var service: String
    """The service."""
    var node_id: String
    """The node id."""
    var reason: String
    """Why, in the operator's words."""

    def __init__(out self, var service: String, var node_id: String, var reason: String):
        self.service = service^
        self.node_id = node_id^
        self.reason = reason^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The exclusion `value` spells."""
        var obj = struct_object(value, "struct Exclusion", "service node_id reason", strict)
        deny_unknown(obj, field_names(String("service node_id reason")))
        var service = req_string(obj, "service", strict)
        var node_id = req_string(obj, "node_id", strict)
        var reason = req_string(obj, "reason", strict)
        return Self(service^, node_id^, reason^)

    def to_json(self) -> JsonValue:
        """The exclusion as serde writes it."""
        var w = ObjectWriter(False)
        w.put_string("service", self.service)
        w.put_string("node_id", self.node_id)
        w.put_string("reason", self.reason)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.service == other.service and self.node_id == other.node_id and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Exclusion { service: ", self.service, ", node_id: ", self.node_id, " }")


def _versions_of(obj: JsonValue, key: String, strict: Bool) raises JsonError -> List[Version]:
    var out = List[Version]()
    var found = member(obj, key, strict)
    if found:
        var items = read_array(found.take())
        for i in range(len(items)):
            out.append(read_version(items[i]))
    return out^


def _versions_json(versions: List[Version]) -> JsonValue:
    var items = List[JsonValue]()
    for i in range(len(versions)):
        items.append(versions[i].to_json())
    return json_array(items^)


def _nullable(version: Optional[Version]) -> Optional[JsonValue]:
    if version:
        return Optional[JsonValue](version.value().to_json())
    return Optional[JsonValue]()


struct ServiceOps(Copyable, Equatable, Movable, Writable):
    """The marks of one service. `deny_unknown_fields`; every field has a default."""

    var halt: Optional[Halt]
    """The standing halt, if any."""
    var halt_acked: List[HaltAck]
    """The halt reports an operator cleared: one per host, the latest."""
    var halt_seen: List[HaltAck]
    """The other halt reports received while the standing halt stood. Empty unless a halt stands; not written when empty."""
    var halt_generation: UInt64
    """How many halts an operator has cleared; written only once it is not zero."""
    var last_good: Optional[Version]
    """The newest version that converged and baked, as the coordinator recorded it."""
    var bad: List[Version]
    """The versions never to order again."""
    var failure_acked: List[FailureAck]
    """The failure reports standing when a bad version was lifted by hand; not written when empty."""
    var force: Optional[ForceRecord]
    """The force that stands; written only while one does."""
    var force_generation: UInt64
    """How many times the service was forced; written only once it is not zero."""
    var bad_by_force: List[Version]
    """Of `bad`, the versions a force left; written only when there are any."""
    var repository: Optional[String]
    """The repository of the registry the service is installed from; written only while one is set."""
    var trusted_publishers: Optional[List[TrustedPublisher]]
    """The CI runs that may set the service's desired version; written only once it is `Some`, an empty list included."""

    def __init__(out self):
        """No marks at all: what `ServiceOps::default()` is."""
        self.halt = Optional[Halt]()
        self.halt_acked = List[HaltAck]()
        self.halt_seen = List[HaltAck]()
        self.halt_generation = 0
        self.last_good = Optional[Version]()
        self.bad = List[Version]()
        self.failure_acked = List[FailureAck]()
        self.force = Optional[ForceRecord]()
        self.force_generation = 0
        self.bad_by_force = List[Version]()
        self.repository = Optional[String]()
        self.trusted_publishers = Optional[List[TrustedPublisher]]()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The marks `value` spells: every field optional, a member this type does not name refused."""
        var fields = String(
            "halt? halt_acked? halt_seen? halt_generation? last_good? bad? failure_acked? force? force_generation?"
            " bad_by_force? repository? trusted_publishers?"
        )
        var obj = struct_object(value, "struct ServiceOps", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var marks = Self()
        var halt = present(obj, "halt", strict)
        if halt:
            marks.halt = Optional[Halt](Halt.from_json(halt.take(), strict))
        marks.halt_acked = read_acks(obj, "halt_acked", strict)
        marks.halt_seen = read_acks(obj, "halt_seen", strict)
        marks.halt_generation = u64_or(obj, "halt_generation", 0, strict)
        var last_good = present(obj, "last_good", strict)
        if last_good:
            marks.last_good = Optional[Version](read_version(last_good.take()))
        marks.bad = _versions_of(obj, "bad", strict)
        var acked = member(obj, "failure_acked", strict)
        if acked:
            var items = read_array(acked.take())
            for i in range(len(items)):
                marks.failure_acked.append(FailureAck.from_json(items[i], strict))
        var force = present(obj, "force", strict)
        if force:
            marks.force = Optional[ForceRecord](ForceRecord.from_json(force.take(), strict))
        marks.force_generation = u64_or(obj, "force_generation", 0, strict)
        marks.bad_by_force = _versions_of(obj, "bad_by_force", strict)
        marks.repository = opt_string(obj, "repository", strict)
        var publishers = present(obj, "trusted_publishers", strict)
        if publishers:
            var listed = List[TrustedPublisher]()
            var items = read_array(publishers.take())
            for i in range(len(items)):
                listed.append(TrustedPublisher.from_json(items[i], strict))
            marks.trusted_publishers = Optional[List[TrustedPublisher]](listed^)
        return marks^

    def to_json(self) -> JsonValue:
        """The marks as serde writes them: `halt`, `halt_acked`, `last_good` and `bad` always; the others only when they hold
        something, all in declaration order."""
        var w = ObjectWriter(False)
        if self.halt:
            w.put("halt", self.halt.value().to_json())
        else:
            w.put_nullable("halt", Optional[JsonValue]())
        w.put("halt_acked", acks_to_json(self.halt_acked))
        w.put_unless_empty("halt_seen", acks_to_json(self.halt_seen))
        if self.halt_generation != 0:
            w.put_u64("halt_generation", self.halt_generation)
        w.put_nullable("last_good", _nullable(self.last_good))
        w.put("bad", _versions_json(self.bad))
        var failures = List[JsonValue]()
        for i in range(len(self.failure_acked)):
            failures.append(self.failure_acked[i].to_json())
        w.put_unless_empty("failure_acked", json_array(failures^))
        if self.force:
            w.put("force", self.force.value().to_json())
        if self.force_generation != 0:
            w.put_u64("force_generation", self.force_generation)
        w.put_unless_empty("bad_by_force", _versions_json(self.bad_by_force))
        if self.repository:
            w.put_string("repository", self.repository.value())
        if self.trusted_publishers:
            var listed = List[JsonValue]()
            var held = self.trusted_publishers.value().copy()
            for i in range(len(held)):
                listed.append(held[i].to_json())
            w.put("trusted_publishers", json_array(listed^))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.halt == other.halt
            and self.halt_acked == other.halt_acked
            and self.halt_seen == other.halt_seen
            and self.halt_generation == other.halt_generation
            and self.last_good == other.last_good
            and self.bad == other.bad
            and self.failure_acked == other.failure_acked
            and self.force == other.force
            and self.force_generation == other.force_generation
            and self.bad_by_force == other.bad_by_force
            and self.repository == other.repository
            and self.trusted_publishers == other.trusted_publishers
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ServiceOps { halt_acked: ", len(self.halt_acked), ", halt_seen: ", len(self.halt_seen),
            ", halt_generation: ", self.halt_generation, ", bad: ", len(self.bad), ", force_generation: ",
            self.force_generation, " }",
        )


trait MarksEdit:
    """An edit of the marks `OpsState.edit_marks_in` hands out (the Rust closure)."""

    def edit(mut self, mut marks: ServiceOps):
        ...


struct OpsState(Copyable, Equatable, Movable, Writable):
    """Everything the ops state holds. `deny_unknown_fields`; `schema` is required, the others have defaults, and each key a
    build added is left out of the JSON while it holds nothing. The fields are the Rust struct's, in its order."""

    var schema: UInt32
    """The schema of the state; `SCHEMA` for a state made here."""
    var hosts: OrderedMap[HostOps]
    """Per node id."""
    var excluded: List[Exclusion]
    """The hosts taken out of a service."""
    var services: OrderedMap[ServiceOps]
    """Per service name."""
    var audit: List[AuditEntry]
    """The last `AUDIT_RING` changes, oldest first."""
    var holds: List[HoldMark]
    """The operator's holds; written only when there are any."""
    var assignments: OrderedMap[ServiceAssignments]
    """The operator's assignments of each service, by service name; written only when one holds something."""
    var inventory: List[InventoryRecord]
    """The host inventory; written only when there is a record."""
    var rollouts: OrderedMap[Rollout]
    """Where each service's update plan stands, by service name: never read from nor written to the JSON."""
    var host_groups: GroupsMarks
    """The marks of each (host group, package); written only when there are any."""
    var maintenance_runs: List[Run]
    """The maintenance runs, oldest first; written only when there are any."""

    def __init__(out self):
        """The state of a coordinator with no ops file: what `OpsState::default()` is, its schema `SCHEMA`."""
        self.schema = SCHEMA
        self.hosts = OrderedMap[HostOps]()
        self.excluded = List[Exclusion]()
        self.services = OrderedMap[ServiceOps]()
        self.audit = List[AuditEntry]()
        self.holds = List[HoldMark]()
        self.assignments = OrderedMap[ServiceAssignments]()
        self.inventory = List[InventoryRecord]()
        self.rollouts = OrderedMap[Rollout]()
        self.host_groups = GroupsMarks()
        self.maintenance_runs = List[Run]()

    def is_empty(self) -> Bool:
        """Nothing has been changed: the state of a coordinator with no ops file."""
        return self == Self()

    def without_defaults(self) -> Self:
        """The state with every entry at its default left out (a host with no labels, a service's marks, assignments and plan
        position that hold nothing): the code reads a missing entry as its default, and this is the one a backend that
        stores no such entry gives back."""
        var out = self.copy()
        out.hosts = OrderedMap[HostOps]()
        for i in range(len(self.hosts)):
            if self.hosts.value_at(i) != HostOps():
                _ = out.hosts.insert(self.hosts.key_at(i), self.hosts.value_at(i))
        out.services = OrderedMap[ServiceOps]()
        for i in range(len(self.services)):
            if self.services.value_at(i) != ServiceOps():
                _ = out.services.insert(self.services.key_at(i), self.services.value_at(i))
        out.assignments = OrderedMap[ServiceAssignments]()
        for i in range(len(self.assignments)):
            if self.assignments.value_at(i) != ServiceAssignments():
                _ = out.assignments.insert(self.assignments.key_at(i), self.assignments.value_at(i))
        out.rollouts = OrderedMap[Rollout]()
        for i in range(len(self.rollouts)):
            if self.rollouts.value_at(i) != Rollout():
                _ = out.rollouts.insert(self.rollouts.key_at(i), self.rollouts.value_at(i))
        out.host_groups = self.host_groups.without_defaults()
        return out^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The state `value` spells (the reading of `serde_json::from_value` when `strict` is False, of the text itself when
        it is True): `schema` required, every other key optional, a key this build does not know refused, `rollouts`
        included. The schema's number is not judged here."""
        var fields = String(
            "schema hosts? excluded? services? audit? holds? assignments? inventory? host_groups? maintenance_runs?"
        )
        var obj = struct_object(value, "struct OpsState", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var state = Self()
        state.schema = req_u32(obj, "schema", strict)
        var hosts = member(obj, "hosts", strict)
        if hosts:
            var table = hosts.take()
            expect_object(table, "a map")
            var keys = distinct_keys(table)
            for i in range(len(keys)):
                var one = member(table, keys[i], False)
                _ = state.hosts.insert(keys[i], HostOps.from_json(one.take(), strict))
        var excluded = member(obj, "excluded", strict)
        if excluded:
            var items = read_array(excluded.take())
            for i in range(len(items)):
                state.excluded.append(Exclusion.from_json(items[i], strict))
        var services = member(obj, "services", strict)
        if services:
            var table = services.take()
            expect_object(table, "a map")
            var keys = distinct_keys(table)
            for i in range(len(keys)):
                var one = member(table, keys[i], False)
                _ = state.services.insert(keys[i], ServiceOps.from_json(one.take(), strict))
        var audit = member(obj, "audit", strict)
        if audit:
            var items = read_array(audit.take())
            for i in range(len(items)):
                state.audit.append(AuditEntry.from_json(items[i], strict))
        var holds = member(obj, "holds", strict)
        if holds:
            var items = read_array(holds.take())
            for i in range(len(items)):
                state.holds.append(HoldMark.from_json(items[i], strict))
        var assignments = member(obj, "assignments", strict)
        if assignments:
            var table = assignments.take()
            expect_object(table, "a map")
            var keys = distinct_keys(table)
            for i in range(len(keys)):
                var one = member(table, keys[i], False)
                _ = state.assignments.insert(keys[i], ServiceAssignments.from_json(one.take(), strict))
        var inventory = member(obj, "inventory", strict)
        if inventory:
            var items = read_array(inventory.take())
            for i in range(len(items)):
                state.inventory.append(InventoryRecord.from_json(items[i], strict))
        var groups = member(obj, "host_groups", strict)
        if groups:
            state.host_groups = GroupsMarks.from_json(groups.take(), strict)
        var runs = member(obj, "maintenance_runs", strict)
        if runs:
            var items = read_array(runs.take())
            for i in range(len(items)):
                state.maintenance_runs.append(Run.from_json(items[i], strict))
        return state^

    def to_json(self) -> JsonValue:
        """The state as serde writes it: `schema`, `hosts`, `excluded`, `services` and `audit` always, the later keys only
        when they hold something; `rollouts` never."""
        var w = ObjectWriter(False)
        w.put_u32("schema", self.schema)
        var hosts = ObjectWriter(True)
        for i in range(len(self.hosts)):
            hosts.put(self.hosts.key_at(i), self.hosts.value_at(i).to_json())
        w.put("hosts", hosts^.build())
        var excluded = List[JsonValue]()
        for i in range(len(self.excluded)):
            excluded.append(self.excluded[i].to_json())
        w.put("excluded", json_array(excluded^))
        var services = ObjectWriter(True)
        for i in range(len(self.services)):
            services.put(self.services.key_at(i), self.services.value_at(i).to_json())
        w.put("services", services^.build())
        var audit = List[JsonValue]()
        for i in range(len(self.audit)):
            audit.append(self.audit[i].to_json())
        w.put("audit", json_array(audit^))
        var holds = List[JsonValue]()
        for i in range(len(self.holds)):
            holds.append(self.holds[i].to_json())
        w.put_unless_empty("holds", json_array(holds^))
        var any_assignment = False
        for i in range(len(self.assignments)):
            if not self.assignments.value_at(i).is_empty():
                any_assignment = True
        if any_assignment:
            var assignments = ObjectWriter(True)
            for i in range(len(self.assignments)):
                assignments.put(self.assignments.key_at(i), self.assignments.value_at(i).to_json())
            w.put("assignments", assignments^.build())
        var inventory = List[JsonValue]()
        for i in range(len(self.inventory)):
            inventory.append(self.inventory[i].to_json())
        w.put_unless_empty("inventory", json_array(inventory^))
        if not self.host_groups.is_empty():
            w.put("host_groups", self.host_groups.to_json())
        var runs = List[JsonValue]()
        for i in range(len(self.maintenance_runs)):
            runs.append(self.maintenance_runs[i].to_json())
        w.put_unless_empty("maintenance_runs", json_array(runs^))
        return w^.build()

    # ---- the marks of a package in a group, as a decision in the group reads them -----------------

    def group_marks(self, group: GroupName, package: String) -> GroupMarks:
        """The marks of `package` in `group`: the default ones for a pair that has none."""
        var packages = self.host_groups.groups.get(group.as_str())
        if packages:
            var found = packages.value().get(package)
            if found:
                return found.take()
        return GroupMarks()

    def drop_group_packages(mut self, group: GroupName, kept: List[String]):
        """Takes the marks of every package of `group` that `kept` does not list out of the state, but each one's minimum
        version, which only `Services.SetMinVersion` changes."""
        var packages = self.host_groups.groups.get(group.as_str())
        if not packages:
            return
        var table = packages.take()
        for i in range(len(table)):
            var package = table.key_at(i)
            var listed = False
            for j in range(len(kept)):
                if kept[j] == package:
                    listed = True
                    break
            if not listed:
                var marks = GroupMarks()
                marks.min_version = table.value_at(i).min_version.copy()
                _ = table.insert(package, marks^)
        _ = self.host_groups.groups.insert(group.as_str(), table^)
        self.host_groups = self.host_groups.without_defaults()

    def drop_group(mut self, group: GroupName):
        """Takes every mark of `group` out of the state."""
        _ = self.host_groups.groups.remove(group.as_str())

    def marks_in(self, group: Optional[GroupName], service: String) -> ServiceOps:
        """The marks of `service` as a decision in `group` reads them: with no group, the service's own; with one, the group's
        halt, last good version and force beside the package's versions marked bad and failure acknowledgements, which are the
        package's in every group."""
        var own = ServiceOps()
        var found = self.services.get(service)
        if found:
            own = found.take()
        if not group:
            return own^
        var marks = self.group_marks(group.value(), service)
        own.halt = marks.halt.copy()
        own.halt_acked = marks.halt_acked.copy()
        own.halt_seen = marks.halt_seen.copy()
        own.halt_generation = marks.halt_generation
        own.last_good = marks.last_good.copy()
        own.force = marks.force.copy()
        own.force_generation = marks.force_generation
        return own^

    def _group_package(self, group: Optional[GroupName], service: String) -> Optional[GroupMarks]:
        var packages = self.host_groups.groups.get(group.value().as_str())
        if not packages:
            return Optional[GroupMarks]()
        return packages.value().get(service)

    def halt_in(self, group: Optional[GroupName], service: String) -> Optional[Halt]:
        """The standing halt of `service` as a decision in `group` reads it."""
        if not group:
            var own = self.services.get(service)
            if not own:
                return Optional[Halt]()
            return own.value().halt.copy()
        var marks = self._group_package(group, service)
        if not marks:
            return Optional[Halt]()
        return marks.value().halt.copy()

    def halt_acked_in(self, group: Optional[GroupName], service: String) -> List[HaltAck]:
        """The halt reports an operator acknowledged for `service`, as a decision in `group` reads them."""
        if not group:
            var own = self.services.get(service)
            if not own:
                return List[HaltAck]()
            return own.value().halt_acked.copy()
        var marks = self._group_package(group, service)
        if not marks:
            return List[HaltAck]()
        return marks.value().halt_acked.copy()

    def halt_seen_in(self, group: Optional[GroupName], service: String) -> List[HaltAck]:
        """The halt reports kept while the halt of `service` stood, as a decision in `group` reads them."""
        if not group:
            var own = self.services.get(service)
            if not own:
                return List[HaltAck]()
            return own.value().halt_seen.copy()
        var marks = self._group_package(group, service)
        if not marks:
            return List[HaltAck]()
        return marks.value().halt_seen.copy()

    def halt_generation_in(self, group: Optional[GroupName], service: String) -> UInt64:
        """How many halts of `service` an operator has cleared, as a decision in `group` reads it."""
        if not group:
            var own = self.services.get(service)
            if not own:
                return 0
            return own.value().halt_generation
        var marks = self._group_package(group, service)
        if not marks:
            return 0
        return marks.value().halt_generation

    def put_marks_in(mut self, group: Optional[GroupName], service: String, var marks: ServiceOps):
        """Keeps `marks` as the marks of `service` as a decision in `group` reads them: with no group, the service's own; with
        one, the group's own to the group's marks (its minimum version and plan position stay) and the package's to the
        package's."""
        if not group:
            _ = self.services.insert(service, marks^)
            return
        var name = group.value().as_str()
        var packages = self.host_groups.groups.get(name)
        var table = OrderedMap[GroupMarks]()
        if packages:
            table = packages.take()
        var kept = GroupMarks()
        var existing = table.get(service)
        if existing:
            kept = existing.take()
        kept.halt = marks.halt.copy()
        kept.halt_acked = marks.halt_acked.copy()
        kept.halt_seen = marks.halt_seen.copy()
        kept.halt_generation = marks.halt_generation
        kept.last_good = marks.last_good.copy()
        kept.force = marks.force.copy()
        kept.force_generation = marks.force_generation
        _ = table.insert(service, kept^)
        _ = self.host_groups.groups.insert(name, table^)
        var own = ServiceOps()
        var found = self.services.get(service)
        if found:
            own = found.take()
        own.bad = marks.bad.copy()
        own.failure_acked = marks.failure_acked.copy()
        own.bad_by_force = marks.bad_by_force.copy()
        _ = self.services.insert(service, own^)

    def edit_marks_in[E: MarksEdit](mut self, group: Optional[GroupName], service: String, mut edit: E):
        """Edits the marks `marks_in` reads, and writes them back to where each belongs (`put_marks_in`)."""
        var marks = self.marks_in(group, service)
        edit.edit(marks)
        self.put_marks_in(group, service, marks^)

    def rollout_in(self, group: Optional[GroupName], service: String) -> Optional[Rollout]:
        """Where the update plan of `service` stands in `group`; with no group, as the plans of the services alone are
        kept."""
        if not group:
            return self.rollouts.get(service)
        var rollout = self.group_marks(group.value(), service).rollout.copy()
        if rollout.is_empty():
            return Optional[Rollout]()
        return Optional[Rollout](rollout^)

    def set_rollout_in(mut self, group: Optional[GroupName], service: String, var rollout: Rollout):
        """Keeps `rollout` as where the update plan of `service` stands in `group`."""
        if not group:
            _ = self.rollouts.insert(service, rollout^)
            return
        var name = group.value().as_str()
        var packages = self.host_groups.groups.get(name)
        var table = OrderedMap[GroupMarks]()
        if packages:
            table = packages.take()
        var kept = GroupMarks()
        var existing = table.get(service)
        if existing:
            kept = existing.take()
        kept.rollout = rollout^
        _ = table.insert(service, kept^)
        _ = self.host_groups.groups.insert(name, table^)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.schema == other.schema
            and self.hosts == other.hosts
            and self.excluded == other.excluded
            and self.services == other.services
            and self.audit == other.audit
            and self.holds == other.holds
            and self.assignments == other.assignments
            and self.inventory == other.inventory
            and self.rollouts == other.rollouts
            and self.host_groups == other.host_groups
            and self.maintenance_runs == other.maintenance_runs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "OpsState { schema: ", self.schema, ", hosts: ", len(self.hosts), ", excluded: ", len(self.excluded),
            ", services: ", len(self.services), ", audit: ", len(self.audit), " }",
        )
