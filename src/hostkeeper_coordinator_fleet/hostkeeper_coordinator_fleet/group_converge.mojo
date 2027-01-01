# =============================================================================
# group_converge.mojo -- the convergence by host group (docs/design/hostgroups.md section 2.1), for a coordinator that holds
# a host group.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_converge.rs: `Scope`, `Unreached`, `Reading`, `aggregate`, `scope_of`,
# `pair_convergence` and the group's host check (`group_has_hosts`). `Releases.Converge`, `WaitConverged` and `GetRelease`
# name a group or none. A named group must list the package (`not_in_host_group`, which an unknown group is too). With none,
# the answer is for every group that lists the package and has a desired version of it: converged when all are, a pair with no
# desired version left out, a group with no hosts converged. The convergence of a pair is the convergence of a coordinator
# without groups (convergence_of.mojo) over the group's view of the package (hostkeeper_decide.group_scope); the answer for
# several is one `Convergence`: the worst state of them (halted, then blocked, then in progress), the roles of all of them
# one after the other, the sums of the hosts they do not count, and the hosts cordoned for repair of each, in group order.
#
# A group has no hosts when the enrollment store holds none in it, the fleet has heard of none and its convergence names none
# in repair; a package of such a group with a desired version is converged, whatever the quiet start says. A group whose
# every host is cordoned for repair has hosts, none counted: its package is never converged.
#
# Not here, the methods of the coordinator that read the stores under its locks and make the answers of the calls
# (`release_verified_in`, `convergence_in`, `write_record_in`, `read_groups`, `group_statuses`), and the conversions of
# `Unreached` to the errors of those calls: the first three are the groups package's group_converge.mojo, `read_groups` is
# core_read.mojo's, and `group_statuses` feeds the status (H11).
#
# Differences from the Rust: `scope_of` takes what the coordinator reads (whether it holds host groups, the groups, whether
# the rollout file defines the package) as arguments and raises `Unreached`; `pair_convergence` and `group_has_hosts` take
# the answer of the enrollment store (`enrolled_empty`: whether the store holds no host in the group, none when it cannot be
# read) where the Rust asks its own; `aggregate` takes the build's commit.
# =============================================================================

from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.settings import GroupName

from hostkeeper_coordinator_fleet.convergence_of import convergence_of
from hostkeeper_coordinator_fleet.converge_types import Convergence, HaltNote, HostCounts, PickCounts, State


struct Scope(Copyable, Equatable, Movable, Writable):
    """Which pairs of a package a call reads."""

    comptime SERVICE = 0
    """The package as the rollout file defines it: the coordinator holds no host group."""
    comptime ALL = 1
    """The package in every group that lists it and has a desired version of it."""
    comptime ONE = 2
    """The package in one group, which lists it."""

    var kind: Int
    """`SERVICE`, `ALL` or `ONE`."""
    var group: String
    """The group of a `ONE`; empty for the others."""

    def __init__(out self, kind: Int, group: String):
        self.kind = kind
        self.group = group.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.group == other.group

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.SERVICE:
            writer.write("service")
        elif self.kind == Self.ALL:
            writer.write("all")
        else:
            writer.write("one(", self.group, ")")


struct Unreached(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a call reaches no pair."""

    var _index: Int

    comptime NOT_IN_HOST_GROUP = Unreached(0)
    """The named group is not held or does not list the package."""
    comptime UNKNOWN_SERVICE = Unreached(1)
    """The package is in neither the rollout file nor any group's list."""

    def __init__(out self, index: Int):
        self._index = index

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self._index == 0:
            writer.write("not_in_host_group")
        else:
            writer.write("unknown_service")


struct Reading(Copyable, Movable):
    """What one read of a package's convergence over some groups found."""

    var convergence: Convergence
    """The convergence of all the pairs read (`aggregate`)."""
    var pairs: Int
    """How many pairs have a desired version."""

    def __init__(out self, var convergence: Convergence, pairs: Int):
        self.convergence = convergence^
        self.pairs = pairs


def aggregate(parts: List[Convergence], quiet: Bool, against: Optional[String], commit: String) -> Convergence:
    """The convergence of several pairs as one: `parts` in the order of their groups, read at a time the coordinator was
    `quiet` or not. The desired version it names is the first pair's, or, for a call that waits on `against`, the first
    pair's that is not `against`. None of them: no desired version, in progress."""
    var halted = False
    var blocked = False
    var in_progress = False
    for i in range(len(parts)):
        if parts[i].state == State.HALTED:
            halted = True
        elif parts[i].state == State.BLOCKED:
            blocked = True
        elif parts[i].state == State.IN_PROGRESS:
            in_progress = True
    var state = State.CONVERGED
    if halted:
        state = State.HALTED
    elif blocked:
        state = State.BLOCKED
    elif len(parts) == 0 or in_progress:
        state = State.IN_PROGRESS
    var out = Convergence(quiet, state, commit.copy())
    if len(parts) > 0:
        out.desired = parts[0].desired.copy()
    if against:
        for i in range(len(parts)):
            if not parts[i].desired or parts[i].desired.value().as_str() != against.value():
                out.desired = parts[i].desired.copy()
                break
    var hosts = Optional[HostCounts]()
    var picks = Optional[PickCounts]()
    for i in range(len(parts)):
        if not out.halt and parts[i].halt:
            out.halt = parts[i].halt.copy()
        for j in range(len(parts[i].roles)):
            out.roles.append(parts[i].roles[j].copy())
        for j in range(len(parts[i].in_repair)):
            out.in_repair.append(parts[i].in_repair[j].copy())
        if parts[i].hosts:
            var more = parts[i].hosts.value().copy()
            if hosts:
                var sum = hosts.take()
                sum.missing += more.missing
                sum.absent += more.absent
                sum.excluded += more.excluded
                sum.unmanaged += more.unmanaged
                sum.deferred += more.deferred
                hosts = Optional[HostCounts](sum^)
            else:
                hosts = Optional[HostCounts](more^)
        if parts[i].picks:
            var more = parts[i].picks.value().copy()
            if picks:
                var sum = picks.take()
                sum.picked += more.picked
                sum.no_target += more.no_target
                sum.no_build_for_host += more.no_build_for_host
                sum.installer_dropped += more.installer_dropped
                for j in range(len(more.dropped)):
                    sum.dropped.append(more.dropped[j].copy())
                picks = Optional[PickCounts](sum^)
            else:
                picks = Optional[PickCounts](more^)
    out.hosts = hosts^
    out.picks = picks^
    return out^


def _lists(group_packages: List[String], package: String) -> Bool:
    for i in range(len(group_packages)):
        if group_packages[i] == package:
            return True
    return False


def scope_of(
    in_group_mode: Bool, groups: HostGroups, defined: Bool, host_group: String, package: String
) raises Unreached -> Scope:
    """Which pairs of `package` a call that names the host group `host_group` (empty: none) reads. A coordinator without
    host groups (`in_group_mode` false) reads the rollout file's definition, whatever the request names: a request that
    names a group was refused before, while none is held. `defined` is whether the rollout file defines the package.
    Raises `Unreached.NOT_IN_HOST_GROUP` when the named group is unknown or does not list the package, and
    `Unreached.UNKNOWN_SERVICE` when no group lists the package and the rollout file does not define it."""
    if not in_group_mode:
        return Scope(Scope.SERVICE, String())
    if host_group.byte_length() == 0:
        var known = defined
        for i in range(len(groups.groups)):
            if _lists(groups.groups.value_at(i).packages, package):
                known = True
        if not known:
            raise Unreached(1)
        return Scope(Scope.ALL, String())
    if not _is_group_name(host_group):
        raise Unreached(0)
    var held = groups.groups.get(host_group)
    if not held or not _lists(held.value().packages, package):
        raise Unreached(0)
    return Scope(Scope.ONE, host_group)


def _is_group_name(text: String) -> Bool:
    try:
        _ = GroupName.parse(text)
        return True
    except:
        return False


def group_has_hosts(fleet: Fleet, group: GroupName, enrolled_empty: Optional[Bool]) -> Bool:
    """Whether the group `group` has a host: the fleet has heard of one in it, or the enrollment store holds one. A store
    that cannot be read (`enrolled_empty` none) says it has."""
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        if nodes[i].node.role == group.as_str():
            return True
    if not enrolled_empty:
        return True
    return not enrolled_empty.value()


def pair_convergence(
    def_: ServiceDef,
    desired: Optional[Desired],
    fleet: Fleet,
    ops: OpsState,
    now: Int,
    commit: String,
    enrolled_empty: Optional[Bool],
) -> Convergence:
    """Where the hosts of `def_` stand against `desired`: the convergence of the rollout file's service, or, for a service
    made for a host group, the same over the group's hosts, with a group that has no hosts converged."""
    var convergence = convergence_of(def_, desired, fleet, ops, now, commit)
    if not def_.scope:
        return convergence^
    var counted = (
        convergence.state == State.IN_PROGRESS
        and Bool(desired)
        and len(convergence.roles) == 0
        and not convergence.hosts
        and len(convergence.in_repair) == 0
    )
    if counted and not group_has_hosts(fleet, def_.scope.value().group, enrolled_empty):
        convergence.state = State.CONVERGED
    return convergence^
