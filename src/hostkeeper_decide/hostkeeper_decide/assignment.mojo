# =============================================================================
# assignment.mojo -- who an operator assigned a service to, and the minimum versions they set.
# =============================================================================
#
# The port of the data and the reads of crates/hostkeeper-coordinator/src/assignment.rs:
# `Entry`, `ServiceAssignments`, `Placement`, `by_rollout`, `assigned` and `effective_min_version`.
# The changes an operator makes (`apply`, `set_min_version`, `roles_of`) are not here.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef


@fieldwise_init
struct Entry(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """An operator's entry for a host or a role: `INCLUDE` or `EXCLUDE`."""

    var _index: Int

    comptime INCLUDE = Entry(0)
    """Assigned the service whatever the rollout file says."""
    comptime EXCLUDE = Entry(1)
    """Not assigned the service whatever the rollout file says."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index


struct ServiceAssignments(Copyable, Equatable, Movable):
    """What an operator assigned for one service: by role and by host, minimum versions, and uninstall intents."""

    var roles: SMap[Entry]
    """Per role, an entry."""
    var hosts: SMap[Entry]
    """Per node id, an entry; stands before the role's."""
    var role_min_versions: SMap[Version]
    """Per role, the minimum version."""
    var host_min_versions: SMap[Version]
    """Per node id, the minimum version."""
    var uninstall: SMap[UInt64]
    """Per node id, the generation of its uninstall intent (the order id is `uninstall-<generation>`)."""
    var uninstall_generation: UInt64
    """The last generation given."""

    def __init__(out self):
        """No assignment."""
        self.roles = SMap[Entry]()
        self.hosts = SMap[Entry]()
        self.role_min_versions = SMap[Version]()
        self.host_min_versions = SMap[Version]()
        self.uninstall = SMap[UInt64]()
        self.uninstall_generation = 0

    def is_empty(self) -> Bool:
        """Whether it is the default: nothing assigned."""
        return (
            len(self.roles) == 0
            and len(self.hosts) == 0
            and len(self.role_min_versions) == 0
            and len(self.host_min_versions) == 0
            and len(self.uninstall) == 0
            and self.uninstall_generation == 0
        )

    def entry_count(self) -> Int:
        """How many entries it holds, of every kind."""
        return (
            len(self.roles)
            + len(self.hosts)
            + len(self.role_min_versions)
            + len(self.host_min_versions)
            + len(self.uninstall)
        )

    def forget_host(mut self, node_id: String):
        """Forgets what is kept for the host `node_id`: its entry, its minimum version and its uninstall intent."""
        _ = self.hosts.remove(node_id)
        _ = self.host_min_versions.remove(node_id)
        _ = self.uninstall.remove(node_id)

    def uninstall_order(self, node_id: String) -> Optional[String]:
        """The order id of the uninstall intent of the host `node_id`, if it has one."""
        var generation = self.uninstall.get(node_id)
        if not generation:
            return Optional[String]()
        return Optional[String](String("uninstall-", generation.value()))

    def __eq__(self, other: Self) -> Bool:
        if (
            len(self.roles) != len(other.roles)
            or len(self.hosts) != len(other.hosts)
            or len(self.role_min_versions) != len(other.role_min_versions)
            or len(self.host_min_versions) != len(other.host_min_versions)
            or len(self.uninstall) != len(other.uninstall)
            or self.uninstall_generation != other.uninstall_generation
        ):
            return False
        for i in range(len(self.roles)):
            if self.roles.key_at(i) != other.roles.key_at(i) or self.roles.value_at(i) != other.roles.value_at(i):
                return False
        for i in range(len(self.hosts)):
            if self.hosts.key_at(i) != other.hosts.key_at(i) or self.hosts.value_at(i) != other.hosts.value_at(i):
                return False
        for i in range(len(self.role_min_versions)):
            if self.role_min_versions.key_at(i) != other.role_min_versions.key_at(i):
                return False
            if self.role_min_versions.value_at(i) != other.role_min_versions.value_at(i):
                return False
        for i in range(len(self.host_min_versions)):
            if self.host_min_versions.key_at(i) != other.host_min_versions.key_at(i):
                return False
            if self.host_min_versions.value_at(i) != other.host_min_versions.value_at(i):
                return False
        for i in range(len(self.uninstall)):
            if self.uninstall.key_at(i) != other.uninstall.key_at(i):
                return False
            if self.uninstall.value_at(i) != other.uninstall.value_at(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Placement(Copyable, Movable):
    """What the rules see of a host: its node id, its role (empty for an unknown one) and its labels."""

    var node_id: String
    """The node id."""
    var role: String
    """The role; empty when the fleet knows none."""
    var labels: Optional[SMap[String]]
    """The labels an operator gave the host, if it has any."""

    def __init__(out self, node_id: String, role: String, var labels: Optional[SMap[String]]):
        self.node_id = node_id.copy()
        self.role = role.copy()
        self.labels = labels^


def by_rollout(def_: ServiceDef, host: Placement) -> Bool:
    """Whether the rollout file places the service on `host`: its selector selects the host, or, with no selector, the
    host's role is a role of the service."""
    if def_.selector:
        return def_.selector.value().selects(host.role, host.labels.copy())
    return def_.roles.contains(host.role)


def assigned(def_: ServiceDef, entries: Optional[ServiceAssignments], host: Placement) -> Bool:
    """Whether the service is assigned to `host`: for a definition made for a host group, as `by_rollout` says;
    otherwise an operator's entry for the host, else for its role, wins over `by_rollout`."""
    if def_.scope:
        return by_rollout(def_, host)
    if entries:
        var kept = entries.value().copy()
        var entry = kept.hosts.get(host.node_id)
        if not entry:
            entry = kept.roles.get(host.role)
        if entry:
            return entry.value() == Entry.INCLUDE
    return by_rollout(def_, host)


def effective_min_version(
    def_: ServiceDef, entries: Optional[ServiceAssignments], host: Placement
) -> Optional[Version]:
    """The minimum version of the service for `host`: the one set for the host, else for its role, but never below
    the service's own `min_version`."""
    var set = Optional[Version]()
    if entries:
        var kept = entries.value().copy()
        set = kept.host_min_versions.get(host.node_id)
        if not set:
            set = kept.role_min_versions.get(host.role)
    if Bool(set) and Bool(def_.min_version):
        if not set.value().at_least(def_.min_version.value()):
            return def_.min_version.copy()
    if Bool(set):
        return set^
    return def_.min_version.copy()
