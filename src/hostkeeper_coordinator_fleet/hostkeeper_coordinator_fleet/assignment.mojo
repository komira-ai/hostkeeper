# =============================================================================
# assignment.mojo -- the changes an operator makes to the assignment of a service.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/assignment.rs that hostkeeper_decide does not hold: the reads
# (`by_rollout`, `assigned`, `effective_min_version`) are the decision's, over its own `ServiceAssignments`, and the data and
# the serde form (`Entry`, `ServiceAssignments`, its `len`, `forget_host` and `uninstall_order`) are the store's. Here are the
# scope and the change an operator asks for (`Scope`, `Change`), the hosts the coordinator knows (`Known`), `apply` (what each
# change writes, and the hosts that stop being assigned), `set_min_version`, `roles_of`, `none` and `MAX_ENTRIES`.
#
# Differences from the Rust: `apply` changes the store's `ServiceAssignments`, the one the ops state keeps, and reads
# `assigned` through the decision's type with `assignments_of` (hostkeeper_coordinator_fleet.bridge); `NotAssigned` is a
# raised struct where the Rust returns it in a `Result`.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.assignment import Placement, ServiceAssignments as Decided
from hostkeeper_decide.assignment import assigned as decided
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.bridge import assignments_of

comptime MAX_ENTRIES: Int = 4096
"""The most entries (of roles, hosts, minimum versions and uninstall intents) the ops file keeps across every service."""


def none(assignments: OrderedMap[ServiceAssignments]) -> Bool:
    """Whether `assignments` holds nothing, so that the ops file need not name them: the file then keeps the shape the
    release before reads."""
    for i in range(len(assignments)):
        if not assignments.value_at(i).is_empty():
            return False
    return True


def assigned(def_: ServiceDef, entries: Optional[ServiceAssignments], host: Placement) -> Bool:
    """Whether `def_` is assigned to `host`: the host's own entry in `entries`, else its role's, else the rollout file; the
    decision's `assigned`, over the entries as the store keeps them."""
    if entries:
        return decided(def_, Optional[Decided](assignments_of(entries.value())), host)
    return decided(def_, Optional[Decided](), host)


struct Scope(Copyable, Equatable, Movable, Writable):
    """Where an assignment or a minimum version applies: one host, by node id, or every host of a role, those that join it
    later included."""

    comptime HOST: Int = 0
    comptime ROLE: Int = 1

    var kind: Int
    """`HOST` or `ROLE`."""
    var name: String
    """The node id, or the role."""

    def __init__(out self, kind: Int, name: String):
        self.kind = kind
        self.name = name.copy()

    @staticmethod
    def host(node_id: String) -> Self:
        """The host `node_id`."""
        return Self(Self.HOST, node_id)

    @staticmethod
    def role(name: String) -> Self:
        """The role `name`."""
        return Self(Self.ROLE, name)

    def describe(self) -> String:
        """The scope as the audit says it: `host d1` or `role storage`."""
        if self.kind == Self.HOST:
            return String("host ", self.name)
        return String("role ", self.name)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.describe())


struct Known(Copyable, Movable):
    """A host the coordinator knows, as a change of assignment reads it."""

    var node_id: String
    """The node id."""
    var role: String
    """Its role; empty when the coordinator does not know it."""
    var labels: Optional[SMap[String]]
    """The labels an operator gave it."""
    var lists: Bool
    """Whether its last heartbeat listed the service (or the coordinator cannot tell)."""

    def __init__(out self, node_id: String, role: String, var labels: Optional[SMap[String]], lists: Bool):
        self.node_id = node_id.copy()
        self.role = role.copy()
        self.labels = labels^
        self.lists = lists

    def placement(self) -> Placement:
        """The host as `assigned` reads it."""
        return Placement(self.node_id, self.role, self.labels.copy())


struct Change(Copyable, Movable):
    """A change of a service's assignment: assign the service to a scope, or take it off the scope (with `uninstall`, order
    the hosts that stop being assigned and list it to uninstall it)."""

    var unassign: Bool
    """Whether the service is taken off the scope."""
    var scope: Scope
    """Where."""
    var uninstall: Bool
    """For an unassign: whether the hosts that stop being assigned are ordered to uninstall the service."""

    def __init__(out self, unassign: Bool, var scope: Scope, uninstall: Bool):
        self.unassign = unassign
        self.scope = scope^
        self.uninstall = uninstall

    @staticmethod
    def assign(var scope: Scope) -> Self:
        """Assign the service to `scope`."""
        return Self(False, scope^, False)

    @staticmethod
    def take_off(var scope: Scope, uninstall: Bool) -> Self:
        """Take the service off `scope`."""
        return Self(True, scope^, uninstall)


struct NotAssigned(Copyable, Equatable, Movable, Writable):
    """Why a change was refused: `Unassign` of a scope the service is not assigned to."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the service is not assigned there")


def _placement_of(known: List[Known], node_id: String) -> Placement:
    """The host `node_id` among `known`, or one whose role the coordinator does not know."""
    for i in range(len(known)):
        if known[i].node_id == node_id:
            return known[i].placement()
    return Placement(node_id, String(), Optional[SMap[String]]())


def _role_assigned(def_: ServiceDef, entries: ServiceAssignments, role: String) -> Bool:
    """Whether the role entry of `role`, else the rollout file's roles, assign `def_` to the role."""
    var entry = entries.roles.get(role)
    if entry:
        return entry.value() == Entry.INCLUDE
    return def_.roles.contains(role)


def apply(
    def_: ServiceDef, mut entries: ServiceAssignments, change: Change, known: List[Known]
) raises NotAssigned -> List[String]:
    """Makes `change` to the assignments `entries` of `def_`, given the hosts the coordinator knows (`known`, the host of a
    host scope among them), and answers the hosts of `known` that stop being assigned. An `Unassign` with `uninstall`
    records an uninstall intent for each of those that lists the service, under a new generation; any change drops the
    intent of a host it assigns again.

    A host is assigned by its own entry, so that it keeps the service when its role is taken off it; a role entry that the
    rollout file makes needless is not written. Assigning a scope already assigned changes no decision.

    Raises `NotAssigned`: `Unassign` of a host or a role the service is not assigned to; nothing is changed."""
    var before = List[Bool]()
    for i in range(len(known)):
        before.append(assigned(def_, Optional[ServiceAssignments](entries.copy()), known[i].placement()))
    var uninstall = False
    var scope = change.scope.copy()
    if not change.unassign:
        if scope.kind == Scope.HOST:
            _ = entries.hosts.insert(scope.name, Entry.INCLUDE)
        else:
            _ = entries.roles.remove(scope.name)
            if def_.selector or not def_.roles.contains(scope.name):
                _ = entries.roles.insert(scope.name, Entry.INCLUDE)
    elif scope.kind == Scope.HOST:
        var host = _placement_of(known, scope.name)
        if not assigned(def_, Optional[ServiceAssignments](entries.copy()), host):
            raise NotAssigned()
        _ = entries.hosts.remove(scope.name)
        if assigned(def_, Optional[ServiceAssignments](entries.copy()), host):
            _ = entries.hosts.insert(scope.name, Entry.EXCLUDE)
        uninstall = change.uninstall
    else:
        if not _role_assigned(def_, entries, scope.name):
            raise NotAssigned()
        _ = entries.roles.remove(scope.name)
        if def_.roles.contains(scope.name):
            _ = entries.roles.insert(scope.name, Entry.EXCLUDE)
        uninstall = change.uninstall
    var stopped = List[String]()
    var targets = List[String]()
    for i in range(len(known)):
        if assigned(def_, Optional[ServiceAssignments](entries.copy()), known[i].placement()):
            _ = entries.uninstall.remove(known[i].node_id)
        elif before[i]:
            stopped.append(known[i].node_id)
            if known[i].lists:
                targets.append(known[i].node_id)
    if uninstall and len(targets) != 0:
        entries.uninstall_generation += 1
        for i in range(len(targets)):
            _ = entries.uninstall.insert(targets[i], entries.uninstall_generation)
    return stopped^


def set_min_version(mut entries: ServiceAssignments, scope: Scope, version: Optional[Version]):
    """Sets the minimum version of the scope in `entries` to `version`, or removes the one an operator set for it when
    `version` is none."""
    if scope.kind == Scope.HOST:
        if version:
            _ = entries.host_min_versions.insert(scope.name, version.value().copy())
        else:
            _ = entries.host_min_versions.remove(scope.name)
    elif version:
        _ = entries.role_min_versions.insert(scope.name, version.value().copy())
    else:
        _ = entries.role_min_versions.remove(scope.name)


def roles_of(def_: ServiceDef, entries: Optional[ServiceAssignments]) -> List[String]:
    """The roles `def_` is assigned to: the rollout file's, in its order, but those an operator took it off, then those an
    operator assigned it to, by name."""
    var out = List[String]()
    var names = def_.role_names()
    for i in range(len(names)):
        var entry = Optional[Entry]()
        if entries:
            entry = entries.value().roles.get(names[i])
        if not entry or entry.value() != Entry.EXCLUDE:
            out.append(names[i])
    if entries:
        var held = entries.value().copy()
        for i in range(len(held.roles)):
            if held.roles.value_at(i) == Entry.INCLUDE and not def_.roles.contains(held.roles.key_at(i)):
                out.append(held.roles.key_at(i))
    return out^
