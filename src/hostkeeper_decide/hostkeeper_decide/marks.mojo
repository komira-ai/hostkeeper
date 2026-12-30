# =============================================================================
# marks.mojo -- the operator's marks the fleet decides by: holds, halts, forces, exclusions, labels,
# versions marked bad, acknowledged failures and where each plan stands.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/holds.rs (`HoldScope`, `HoldMark`,
# `holding`), halt.rs (`HaltScope`, built from the reports of a halt) and fleet_groups.rs
# (`Marks` and `Marks.in_mode_of`). `Marks` is a plain snapshot of the ops state: the loader that
# builds it from the ops store (`marks_of`) is not here, a test builds the fields it needs.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_decide.assignment import Entry, ServiceAssignments
from hostkeeper_decide.ordered import SMap, SSet, pair_key
from hostkeeper_decide.rollouts import Rollout


struct HoldScope(Copyable, Equatable, Movable):
    """Where a hold applies: one host (`HOST`, by node id), every host of a role (`ROLE`, by the role at the time of
    each decision) or every host (`FLEET`)."""

    comptime HOST: Int = 0
    """One host, by node id."""
    comptime ROLE: Int = 1
    """Every host whose role is this one when the coordinator decides."""
    comptime FLEET: Int = 2
    """Every host."""

    var kind: Int
    """`HOST`, `ROLE` or `FLEET`."""
    var name: String
    """The node id of a `HOST`, the role of a `ROLE`; empty for `FLEET`."""

    def __init__(out self, kind: Int, name: String):
        self.kind = kind
        self.name = name.copy()

    @staticmethod
    def host(node_id: String) -> Self:
        """The scope of one host."""
        return Self(Self.HOST, node_id)

    @staticmethod
    def role(role: String) -> Self:
        """The scope of one role."""
        return Self(Self.ROLE, role)

    @staticmethod
    def fleet() -> Self:
        """The scope of every host."""
        return Self(Self.FLEET, String())

    def covers(self, node_id: String, role: String) -> Bool:
        """Whether the scope covers the host `node_id`, whose role is `role` now."""
        if self.kind == Self.HOST:
            return self.name == node_id
        if self.kind == Self.ROLE:
            return self.name == role
        return True

    def describe(self) -> String:
        """The scope as the audit says it: `host d1`, `role storage` or `fleet`."""
        if self.kind == Self.HOST:
            return String("host ", self.name)
        if self.kind == Self.ROLE:
            return String("role ", self.name)
        return String("fleet")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HoldMark(Copyable, Movable):
    """An operator's hold of a service in a scope."""

    var service: String
    """The service held."""
    var scope: HoldScope
    """Where."""
    var reason: String
    """Why, in the operator's words."""
    var by: String
    """The name of the operator's token that set it."""
    var at_unix: UInt64
    """When it was set, in seconds since the epoch; no decision reads it."""

    def __init__(out self, service: String, var scope: HoldScope):
        """A hold of `service` in `scope` with an empty reason and operator."""
        self.service = service.copy()
        self.scope = scope^
        self.reason = String()
        self.by = String()
        self.at_unix = 0


def holding(holds: List[HoldMark], service: String, node_id: String, role: String) -> List[HoldMark]:
    """The holds of `holds` that hold `service` on the host `node_id`, whose role is `role` now."""
    var out = List[HoldMark]()
    for i in range(len(holds)):
        if holds[i].service == service and holds[i].scope.covers(node_id, role):
            out.append(holds[i].copy())
    return out^


@fieldwise_init
struct HaltReport(Copyable, Movable):
    """A report a halt was raised for or kept while it stood: the host that reported it and the version of its update
    (halt.rs: the halt's own `node_id` and `target`, and each `HaltAck` of `halt_seen`)."""

    var node_id: String
    """The reporting host's node id; empty for none."""
    var target: Version
    """The version the report was for."""


struct HaltScope(Copyable, Movable):
    """Whom a standing halt holds. A halt is raised for a host's state, at the version its update was for: while that
    version, or the version of a report kept while it stood, is the one desired, every host of the service is held;
    once another version is desired the halt holds the hosts that reported it alone. An operator's halt holds every
    host whatever is desired."""

    var every: Bool
    """An operator's halt: it holds every host, whatever version is desired."""
    var targets: List[Version]
    """The versions the halt and the reports kept while it stood were for, each once, in the order of the reports."""
    var hosts: SSet
    """The hosts that reported them, by node id."""

    def __init__(out self, every: Bool):
        """A scope that holds no report yet."""
        self.every = every
        self.targets = List[Version]()
        self.hosts = SSet()

    @staticmethod
    def of(operator: Bool, reports: List[HaltReport]) -> Self:
        """The scope of a standing halt: `operator` for a halt an operator set, with its reports in order, the halt's
        own first (`HaltScope::of`)."""
        var scope = Self(operator)
        for i in range(len(reports)):
            var known = False
            for j in range(len(scope.targets)):
                if scope.targets[j] == reports[i].target:
                    known = True
            if not known:
                scope.targets.append(reports[i].target.copy())
            if reports[i].node_id.byte_length() > 0:
                _ = scope.hosts.add(reports[i].node_id)
        return scope^

    def holds_every_host(self, desired: Optional[Version]) -> Bool:
        """Whether the halt holds every host while `desired` is the desired version (none: none is): an operator's
        halt, no desired version, or one a report of the halt was for."""
        if self.every:
            return True
        if not desired:
            return True
        for i in range(len(self.targets)):
            if self.targets[i] == desired.value():
                return True
        return False

    def holds(self, desired: Optional[Version], node: String) -> Bool:
        """Whether the halt holds the host `node` while `desired` is the desired version: every host, or a host that
        reported it."""
        return self.holds_every_host(desired) or self.hosts.contains(node)


struct Marks(Copyable, Movable):
    """What the fleet keeps of the operator's marks for its decisions. The plan positions, halts and forces of a
    package in a host group are kept apart, by group and then package."""

    var holds: List[HoldMark]
    """The holds that stand."""
    var forced: SMap[SSet]
    """Per service, the hosts (node ids) its standing force orders."""
    var assignments: SMap[ServiceAssignments]
    """Per service, the operator's assignments."""
    var labels: SMap[SMap[String]]
    """Per node id, the labels an operator gave the host."""
    var excluded: SSet
    """The (service, node id) pairs an operator excluded, each as `pair_key(service, node id)`."""
    var rollouts: SMap[Rollout]
    """Per service, where its update plan stands."""
    var halted: SSet
    """The services that are halted (whom each halt holds: `halt_scopes`)."""
    var bad: SMap[List[Version]]
    """Per service, the versions marked bad."""
    var acked: SMap[SSet]
    """Per service, the failures an operator acknowledged, each as `pair_key(node id, version text)`."""
    var group_rollouts: SMap[SMap[Rollout]]
    """Per host group and package, where its update plan stands."""
    var group_halted: SMap[SSet]
    """Per host group, the packages that are halted in it."""
    var group_forced: SMap[SMap[SSet]]
    """Per host group and package, the hosts (node ids) its standing force orders."""
    var group_mode: Bool
    """Whether the coordinator holds a host group: the roles and hosts of an operator's assignments, and the minimum
    versions of a role, then place and bound nothing."""
    var in_maintenance: SSet
    """The hosts (node ids) in their turn of a maintenance run, the cordoned ones included."""
    var cordoned_for_repair: SSet
    """The hosts (node ids) a repair run cordons."""
    var halt_scopes: SMap[HaltScope]
    """Whom the standing halt of each halted service holds, by `halt_key(group, service)`. A service `halted` or
    `group_halted` names with no scope here holds every host."""

    def __init__(out self):
        """No mark."""
        self.holds = List[HoldMark]()
        self.forced = SMap[SSet]()
        self.assignments = SMap[ServiceAssignments]()
        self.labels = SMap[SMap[String]]()
        self.excluded = SSet()
        self.rollouts = SMap[Rollout]()
        self.halted = SSet()
        self.bad = SMap[List[Version]]()
        self.acked = SMap[SSet]()
        self.group_rollouts = SMap[SMap[Rollout]]()
        self.group_halted = SMap[SSet]()
        self.group_forced = SMap[SMap[SSet]]()
        self.group_mode = False
        self.in_maintenance = SSet()
        self.cordoned_for_repair = SSet()
        self.halt_scopes = SMap[HaltScope]()

    def halt_holds(
        self, group: Optional[String], service: String, desired: Optional[Version], id: Optional[String]
    ) -> Bool:
        """Whether the halt of `service` in `group` (none: the service's own) holds every host while `desired` is its
        desired version, or, given the node id `id`, holds that host. A halted service whose marks name no scope holds
        every host."""
        var halted = False
        if not group:
            halted = self.halted.contains(service)
        else:
            var set = self.group_halted.get(group.value())
            halted = Bool(set) and set.value().contains(service)
        if not halted:
            return False
        var scope = self.halt_scopes.get(halt_key(group, service))
        if not scope:
            return True
        if not id:
            return scope.value().holds_every_host(desired)
        return scope.value().holds(desired, id.value())

    def is_bad(self, service: String, version: Version) -> Bool:
        """Whether `version` of `service` is marked bad (in every group alike)."""
        var bad = self.bad.get(service)
        if not bad:
            return False
        var list = bad.value().copy()
        for i in range(len(list)):
            if list[i] == version:
                return True
        return False

    def in_mode_of(self, previous: Self) -> Self:
        """These marks in the mode `previous` was in: in group mode, without the assignments of a role or a host and
        the minimum versions of a role, which place nothing and bound nothing there. What stays of a service's
        assignments is the uninstall intents and the minimum versions of a host."""
        var out = self.copy()
        out.group_mode = previous.group_mode
        if out.group_mode:
            for i in range(len(out.assignments)):
                var entries = out.assignments.value_at(i)
                entries.roles = SMap[Entry]()
                entries.hosts = SMap[Entry]()
                entries.role_min_versions = SMap[Version]()
                out.assignments.set_at(i, entries^)
        return out^


def halt_key(group: Optional[String], service: String) -> String:
    """The key of `Marks.halt_scopes` for the halt of `service` in `group` (none: the service's own): the group, empty
    for none (a group has a name), and the service, as `pair_key`."""
    if group:
        return pair_key(group.value(), service)
    return pair_key(String(), service)
