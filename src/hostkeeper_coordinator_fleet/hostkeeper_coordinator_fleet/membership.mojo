# =============================================================================
# membership.mojo -- which hosts a service counts (docs/design/host-updates.md, section 5.1).
# =============================================================================
#
# The port of the functions of crates/hostkeeper-coordinator/src/membership.rs: `Membership`, `membership`, `Standing`,
# `standing`, `Member`, `members`, `in_repair_unheard`, `HostCounts::of`, `deferred_count` and `account`. `Selector` and
# `SelectorError` are hostkeeper_decide's (selector.mojo); `HEARTBEAT_V2` is its consts'.
#
# Without a selector a host belongs to a service if the service is assigned to it (by its role in the rollout file, or by
# an operator's entry) and its own heartbeat names it, or its agent announced both `heartbeat-v2` and `install-v1`. A
# service with a selector says instead which hosts should run it, by certificate role and by the labels an operator gave the
# host, with the operator's entries on top. `membership` places one node, checking in this order: excluded, not selected,
# down (silent for `DOWN_AFTER`), absent (the node reports the service so), unmanaged (a selector and an agent that cannot
# list services), then present if it announced the service and missing if not. A node whose agent is the service runs it
# whether or not its heartbeat lists it.
#
# Only `Present` and `Absent` hosts are in a service's hosts (`standing`); the others are counted in `HostCounts`, which
# the convergence shows and which keeps it from reading converged while a host is missing or absent.
#
# Differences from the Rust: times are whole seconds; the operator's exclusions, assignments and labels are read from the
# `OpsState` of the store as the Rust reads its own; `HostCounts.of` is `host_counts_of`; the hosts of a group (`hosts_in`)
# are read from the pure fleet's `hosts_of`.
# =============================================================================

from hostkeeper_wire import Health, HostId, Version

from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.assignment import Placement, ServiceAssignments, assigned
from hostkeeper_decide.consts import HEARTBEAT_V2, INSTALL_FEATURE
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node, runs_itself
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks import picked
from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.bridge import assignments_of
from hostkeeper_coordinator_fleet.converge_types import Convergence, HostCounts, State


struct Membership(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a node stands for one service, written as the answer writes it."""

    var _index: Int

    comptime EXCLUDED = Membership(0)
    """An operator took it out of the service."""
    comptime NOT_SELECTED = Membership(1)
    """The service is not meant for it."""
    comptime DOWN = Membership(2)
    """Selected, and silent for `DOWN_AFTER` or more."""
    comptime ABSENT = Membership(3)
    """Declared on the host and never registered."""
    comptime PRESENT = Membership(4)
    """Selected and announced."""
    comptime MISSING = Membership(5)
    """Selected, live, with an agent that lists services, and did not announce it."""
    comptime UNMANAGED = Membership(6)
    """Selected, with an agent that cannot list services."""

    def __init__(out self, index: Int):
        self._index = index

    def as_str(self) -> String:
        """The membership as the answer writes it (`snake_case`)."""
        if self._index == 0:
            return "excluded"
        if self._index == 1:
            return "not_selected"
        if self._index == 2:
            return "down"
        if self._index == 3:
            return "absent"
        if self._index == 4:
            return "present"
        if self._index == 5:
            return "missing"
        return "unmanaged"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


def _excluded(ops: OpsState, service: String, key: String) -> Bool:
    for i in range(len(ops.excluded)):
        if ops.excluded[i].service == service and ops.excluded[i].node_id == key:
            return True
    return False


def _labels_of(ops: OpsState, key: String) -> Optional[SMap[String]]:
    """The labels an operator gave the host `key`, if it has an entry."""
    var host = ops.hosts.get(key)
    if not host:
        return Optional[SMap[String]]()
    var held = host.value().labels.copy()
    var out = SMap[String]()
    for i in range(len(held)):
        out.put(held.key_at(i), held.value_at(i))
    return Optional[SMap[String]](out^)


def membership(def_: ServiceDef, id: HostId, node: Node, ops: OpsState, now: Int) -> Membership:
    """Where the node `id` stands for `def_` at `now`."""
    var key = id.as_str()
    if _excluded(ops, def_.name, key):
        return Membership.EXCLUDED
    # A node whose agent is the service runs it, whether or not its heartbeat lists it.
    var announced = node.announced.get(def_.name)
    if not announced and runs_itself(node, def_.name):
        announced = Optional[Health](Health.HEALTHY)
    var held = ops.assignments.get(def_.name)
    var entries = Optional[ServiceAssignments]()
    if held:
        entries = Optional[ServiceAssignments](assignments_of(held.value()))
    var host = Placement(key, node.role, _labels_of(ops, key))
    var v2 = node.has_feature(String(HEARTBEAT_V2))
    # Without a selector, a host is the service's once it announces it, or once its agent lists every service it runs and
    # takes installs: the order path tells such a host to install a service assigned to it, so it is missing until it does.
    var selected = assigned(def_, entries, host) and (
        Bool(def_.selector) or Bool(announced) or (v2 and node.has_feature(String(INSTALL_FEATURE)))
    )
    if not selected:
        return Membership.NOT_SELECTED
    if not node.is_live(now):
        return Membership.DOWN
    if announced and announced.value() == Health.ABSENT:
        return Membership.ABSENT
    if def_.selector and not v2:
        return Membership.UNMANAGED
    if announced:
        return Membership.PRESENT
    return Membership.MISSING


struct Standing(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a heartbeat does to a node's place among a service's hosts."""

    var _index: Int

    comptime COUNTED = Standing(0)
    """Its word about the service is recorded."""
    comptime DROPPED = Standing(1)
    """Its word about the service is not recorded, and what it said before is forgotten."""
    comptime IGNORED = Standing(2)
    """Not recorded, and what it said before stands: a service without a selector keeps the hosts it heard, and a down host
    stays counted as down."""

    def __init__(out self, index: Int):
        self._index = index

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self._index == 0:
            writer.write("counted")
        elif self._index == 1:
            writer.write("dropped")
        else:
            writer.write("ignored")


def standing(def_: ServiceDef, id: HostId, node: Node, ops: OpsState, now: Int) -> Standing:
    """The standing of the node `id` among the hosts of `def_`."""
    var placed = membership(def_, id, node, ops, now)
    if placed == Membership.PRESENT or placed == Membership.ABSENT:
        return Standing.COUNTED
    if placed == Membership.EXCLUDED:
        return Standing.DROPPED
    if (
        placed == Membership.NOT_SELECTED or placed == Membership.UNMANAGED or placed == Membership.MISSING
    ) and def_.selector:
        return Standing.DROPPED
    return Standing.IGNORED


struct Member(Copyable, Equatable, Movable, Writable):
    """A node the convergence does not count, and why."""

    var node_id: String
    """The node id."""
    var role: String
    """Its role."""
    var membership: Membership
    """Why it is not counted."""
    var reason: Optional[String]
    """The operator's reason, for an excluded host."""

    def __init__(out self, var node_id: String, var role: String, membership: Membership, var reason: Optional[String]):
        self.node_id = node_id^
        self.role = role^
        self.membership = membership
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.node_id == other.node_id
            and self.role == other.role
            and self.membership == other.membership
            and self.reason == other.reason
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.node_id, " ", self.role, " ", self.membership)


def _waits_on_repair(placed: Membership) -> Bool:
    """Whether a host of `placed` keeps a service from converging until it is ordered the service, which a repair cordon
    holds back: missing or absent."""
    return placed == Membership.MISSING or placed == Membership.ABSENT


def _shown(def_: ServiceDef, fleet: Fleet, id: HostId, placed: Membership, desired: Optional[Desired]) -> Bool:
    """Whether `members` shows the node `id` of `placed` among the hosts `def_` does not count, its repair cordon aside."""
    # A host a selector selects is missing whether or not it could be ordered now.
    var installable = Bool(def_.selector)
    if not installable and not fleet.is_held(def_.name, id) and desired:
        installable = picked(fleet, def_.name, desired.value().version, id)
    if placed == Membership.EXCLUDED or placed == Membership.ABSENT or placed == Membership.UNMANAGED:
        return True
    if placed == Membership.MISSING:
        return installable
    return False


def members(def_: ServiceDef, fleet: Fleet, ops: OpsState, desired: Optional[Desired], now: Int) -> List[Member]:
    """The nodes `def_` does not count because they are excluded, absent, missing or unmanaged. Without a selector, a host
    is missing only while the order path would tell it to install the service: it is left out while an operator holds the
    pair, and while there is no `desired` state or the desired version picks the host no entry, as the convergence leaves
    such a host out of every count. A host cordoned for repair is not missing or absent: it is ordered nothing until an
    operator puts it back, so it is left out here too, and `in_repair_unheard` names it."""
    var out = List[Member]()
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        var id = nodes[i].id.copy()
        var placed = membership(def_, id, nodes[i].node, ops, now)
        var shown = _shown(def_, fleet, id, placed, desired) and not (
            _waits_on_repair(placed) and fleet.cordoned_for_repair(id)
        )
        if not shown:
            continue
        var key = id.as_str()
        var reason = Optional[String]()
        for j in range(len(ops.excluded)):
            if ops.excluded[j].service == def_.name and ops.excluded[j].node_id == key:
                reason = Optional[String](ops.excluded[j].reason.copy())
                break
        out.append(Member(key, nodes[i].node.role.copy(), placed, reason^))
    return out^


def in_repair_unheard(
    def_: ServiceDef, fleet: Fleet, ops: OpsState, desired: Optional[Desired], now: Int
) -> List[String]:
    """The node ids, in order, of the nodes cordoned for repair that `members` would show missing or absent but for their
    cordon: the hosts of `def_` in repair that have not reported the service, which `converge_service` cannot name, since
    it reads only those that have."""
    var out = List[String]()
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        var id = nodes[i].id.copy()
        if not fleet.cordoned_for_repair(id):
            continue
        var placed = membership(def_, id, nodes[i].node, ops, now)
        if _waits_on_repair(placed) and _shown(def_, fleet, id, placed, desired):
            out.append(id.as_str())
    return out^


def host_counts_of(members: List[Member]) -> HostCounts:
    """The counts of `members` (`HostCounts::of`): `deferred` is left at none."""
    var counts = HostCounts.none()
    for i in range(len(members)):
        var placed = members[i].membership
        if placed == Membership.MISSING:
            counts.missing += 1
        elif placed == Membership.ABSENT:
            counts.absent += 1
        elif placed == Membership.EXCLUDED:
            counts.excluded += 1
        elif placed == Membership.UNMANAGED:
            counts.unmanaged += 1
    return counts^


def deferred_count(def_: ServiceDef, fleet: Fleet, version: Optional[Version], now: Int) -> Int:
    """How many hosts of `def_` (those of its group, for a service made for one) are within the wait that follows a
    deferral of `version` at `now`, but a host cordoned for repair, which is counted nowhere."""
    if not version:
        return 0
    var count = 0
    var hosts = fleet.hosts_of(def_.name)
    for i in range(len(hosts)):
        if def_.scope and hosts[i].host.role_name() != def_.scope.value().group.as_str():
            continue
        if not hosts[i].host.is_live(now) or fleet.cordoned_for_repair(hosts[i].id):
            continue
        var until = fleet.deferred_until(def_.name, hosts[i].id, version.value(), def_.defer_backoff)
        if until and now < until.value():
            count += 1
    return count


def account(var convergence: Convergence, def_: ServiceDef, members: List[Member], deferred: Int) -> Convergence:
    """`convergence` with the hosts `def_` does not count, and the `deferred` hosts it does: they are shown when `def_` has
    a selector or there is any, and a farm with a missing or an absent host is not converged."""
    var counts = host_counts_of(members)
    counts.deferred = deferred
    if counts.missing + counts.absent > 0 and convergence.state == State.CONVERGED:
        convergence.state = State.IN_PROGRESS
    if def_.selector or counts != HostCounts.none():
        convergence.hosts = Optional[HostCounts](counts^)
    else:
        convergence.hosts = Optional[HostCounts]()
    return convergence^
