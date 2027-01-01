# =============================================================================
# group_reach.mojo -- which host groups an operator's call about one package reaches.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_reach.rs (docs/design/hostgroups.md sections 2.1, 4 and 7.2), once the
# coordinator holds a group. A call that names a group reaches that group, which must list the package; a call that names none
# reaches each group that lists it, in name order. A call that needs exactly one group (`reach_one`) refuses a package more
# than one group lists when it names none (`ambiguous_host_group`, `Unique`). A package no group lists, or a group that does
# not exist or does not list it, is `not_in_host_group`; a name that is no group name is an invalid request. Each refusal is a
# value of the refusal enum of the call that made it: `releases_refusal` and `rollouts_refusal` give its number.
#
# A package is known to the coordinator when the rollout file defines it or any group lists it (`package_def`): a group's
# package need not be in the file, whose definition gives a package only what it has alone (its version scheme, its repository,
# the floor of its minimum version).
#
# Differences from the Rust:
# - `Coordinator::reach` takes the groups and the state as parameters; here `GroupsReach` holds a copy of both and of the rollout
#   file, made by `reach_of`, and implements the fleet's `GroupReach` seam (`package_def` and `reach` as `Releases.Force` reads
#   them), so that a call's reads are one snapshot;
# - the proto enums are numbers: `releases_refusal` and `rollouts_refusal` answer the number of the `From<Missed>` impls.
# =============================================================================

from hostkeeper_proto.operator import ReleasesRefusal
from hostkeeper_proto.rollouts import RolloutsRefusal

from hostkeeper_decide.group_scope import Leaving, package_def as scoped_def
from hostkeeper_decide.services import ServiceDef, Services

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.holds import HoldScope
from hostkeeper_coordinator_store.host_groups import BadGroupName, GroupName, HostGroup
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_fleet.force_targets import ForceRefused, refused
from hostkeeper_coordinator_fleet.group_force import GroupReach, Reached as ForceReached

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import decide_group, decide_name, services_of, state_of


struct Missed(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a call reaches no group."""

    var kind: Int

    comptime BAD_NAME = Missed(0)
    """The name given is no group name."""
    comptime NOT_LISTED = Missed(1)
    """No group has the name, or the group does not list the package, or no group lists it."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write("bad_name" if self.kind == 0 else "not_listed")


struct Unique(Copyable, Equatable, Movable, Writable):
    """Why a call that needs exactly one group reaches none."""

    var ambiguous: Bool
    """It named none, for a package more than one group lists."""
    var missed: Missed
    """Otherwise, why the call reaches no group."""

    def __init__(out self, ambiguous: Bool, missed: Missed):
        self.ambiguous = ambiguous
        self.missed = missed

    @staticmethod
    def of_missed(missed: Missed) -> Self:
        return Self(False, missed)

    @staticmethod
    def of_ambiguous() -> Self:
        return Self(True, Missed.NOT_LISTED)

    def __eq__(self, other: Self) -> Bool:
        return self.ambiguous == other.ambiguous and self.missed == other.missed

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.ambiguous:
            writer.write("ambiguous")
        else:
            writer.write(self.missed)


def releases_refusal(missed: Missed) -> Int:
    """The number of the `ReleasesRefusal` a call that reaches no group is refused with."""
    if missed == Missed.BAD_NAME:
        return ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST
    return ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP


def rollouts_refusal(unique: Unique) -> Int:
    """The number of the `RolloutsRefusal` a call that reaches no one group is refused with."""
    if unique.ambiguous:
        return RolloutsRefusal.ROLLOUTS_REFUSAL_AMBIGUOUS_HOST_GROUP
    if unique.missed == Missed.BAD_NAME:
        return RolloutsRefusal.ROLLOUTS_REFUSAL_INVALID_REQUEST
    return RolloutsRefusal.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP


struct Reached(Copyable, Movable):
    """A group a call reaches: its name, what it holds, and the definition of the package in it."""

    var name: GroupName
    """The group's name."""
    var listed: HostGroup
    """The group."""
    var def_: ServiceDef
    """The package as the group runs it."""

    def __init__(out self, var name: GroupName, var listed: HostGroup, var def_: ServiceDef):
        self.name = name^
        self.listed = listed^
        self.def_ = def_^


def lists(group: HostGroup, package: String) -> Bool:
    """Whether `group` lists `package`."""
    for i in range(len(group.packages)):
        if group.packages[i] == package:
            return True
    return False


def listing(groups: OrderedMap[HostGroup], package: String) -> List[GroupName]:
    """The names of the groups of `groups` that list `package`, in name order."""
    var out = List[GroupName]()
    for i in range(len(groups)):
        if lists(groups.value_at(i), package):
            out.append(GroupName(_checked=groups.key_at(i)))
    return out^


def package_def_of(groups: OrderedMap[HostGroup], file: Services, package: String) -> Optional[ServiceDef]:
    """The definition of `package` as the operator's calls read it: the rollout file's, or, for a package a host group lists
    that the file does not define, one with every setting at its default. None for a package neither names."""
    var found = file.get(package)
    if found:
        return found.copy()
    for i in range(len(groups)):
        if lists(groups.value_at(i), package):
            return Optional[ServiceDef](ServiceDef(package, List[String]()))
    return Optional[ServiceDef]()


def package_def[B: Backend](c: Coordinator[B], package: String) -> Optional[ServiceDef]:
    """`package_def_of` over the groups the coordinator holds and its rollout file."""
    return package_def_of(c.core.desired.held_copy().host_groups.groups, c.core.services, package)


def names_no_group[B: Backend](c: Coordinator[B], scope: HoldScope) -> Bool:
    """Whether `scope` is a role scope that names no host group, in a coordinator that holds one: a role scope there names a
    group."""
    if scope.kind != HoldScope.ROLE:
        return False
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    if len(groups) == 0:
        return False
    try:
        var name = GroupName.parse(scope.target)
        return not groups.contains(name.as_str())
    except _:
        return True


def reach(
    groups: OrderedMap[HostGroup], state: OpsState, file: Services, package: String, named: String
) raises Missed -> List[Reached]:
    """The groups the call about `package` that names `named` (empty: none) reaches, in name order, each with the package's
    definition in it, over the groups `groups` and the operations state `state`. Raises `Missed.BAD_NAME` for a name that is no
    group name and `Missed.NOT_LISTED` when no group is reached."""
    var only = Optional[GroupName]()
    if len(named.as_bytes()) > 0:
        try:
            only = Optional[GroupName](GroupName.parse(named))
        except _:
            raise Missed(0)
    var reached = List[Reached]()
    for i in range(len(groups)):
        var name = GroupName(_checked=groups.key_at(i))
        if only and only.value() != name:
            continue
        var listed = groups.value_at(i)
        var def_ = scoped_def(decide_name(name), decide_group(listed), file, state_of(state, name, listed), package)
        if def_:
            reached.append(Reached(name^, listed^, def_.take()))
    if len(reached) == 0:
        raise Missed(1)
    return reached^


def reach_one(
    groups: OrderedMap[HostGroup], state: OpsState, file: Services, package: String, named: String
) raises Unique -> Reached:
    """`reach` for a call that acts on one group: the one named, or, when none is, the only group that lists the package.
    Raises `Unique` for a call that reaches none, and for more than one group."""
    var reached: List[Reached]
    try:
        reached = reach(groups, state, file, package, named)
    except missed:
        raise Unique.of_missed(missed)
    if len(reached) != 1:
        raise Unique.of_ambiguous()
    return reached.pop(0)


struct GroupsReach(GroupReach, Copyable, Movable):
    """The groups a force reaches, over the groups, the operations state and the rollout file as they stood when it was made."""

    var groups: OrderedMap[HostGroup]
    var state: OpsState
    var file: Services

    def __init__(out self, var groups: OrderedMap[HostGroup], var state: OpsState, var file: Services):
        self.groups = groups^
        self.state = state^
        self.file = file^

    def package_def(self, package: String) -> Optional[ServiceDef]:
        return package_def_of(self.groups, self.file, package)

    def reach(self, package: String, host_group: String) raises ForceRefused -> List[ForceReached]:
        var reached: List[Reached]
        try:
            reached = reach(self.groups, self.state, self.file, package, host_group)
        except missed:
            raise refused(releases_refusal(missed))
        var out = List[ForceReached]()
        for i in range(len(reached)):
            var services = services_of(reached[i].name, reached[i].listed, self.file, self.state, List[Leaving]())
            out.append(ForceReached(reached[i].name.copy(), reached[i].def_.copy(), services^))
        return out^


def reach_of[B: Backend](c: Coordinator[B]) -> GroupsReach:
    """The groups a call reads, as the coordinator holds them now."""
    return GroupsReach(c.core.desired.held_copy().host_groups.groups.copy(), c.core.ops.state(), c.core.services.copy())
