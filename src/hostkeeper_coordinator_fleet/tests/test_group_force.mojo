# =============================================================================
# test_group_force.mojo -- `Releases.Force` once the coordinator holds a host group.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/group_force_tests.rs asserts of group_force.rs and of the group
# half of force_targets_tests.rs. The Rust test of the file, a_failed_write_of_a_force_is_a_conflict_or_a_store_failure, is
# test_force_targets.mojo's (it asserts `refusal_of_write`, which `force_in_groups` and `force` share).
#
# The other tests of those files run a coordinator whose host groups are held in its store and whose heartbeats are read through
# the groups package (`reach`, `group_services`), which the groups package's test_group_force_world.mojo and
# test_group_force_marks.mojo run. Here the call runs on a fleet state, the two stores
# over a fake backend and a `GroupReach` that answers for the groups `barn` and `farm` (testing_groups.mojo), and what it writes
# is read from the stores, under descriptive names: the split of the targets over the groups, the force of every group as one
# change, the refusal of one group that changes nothing for any, and the group a call names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ForceRequest
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.force import ForceTargets
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import ops_on_fake
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.group_force import Reached, Split, force_in_groups, split
from hostkeeper_coordinator_fleet.testing_forces import (
    NOW,
    fleet_request,
    hosts_request,
    operator,
    role_request,
    set_with_release,
    withdraw,
)
from hostkeeper_coordinator_fleet.testing_groups import (
    PACKAGE,
    both_groups,
    group_state,
    group_stores,
    reached_of,
)


def _hosts() -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    out.append(("b1", "barn"))
    out.append(("f1", "farm"))
    out.append(("f2", "farm"))
    return out^


def _both() raises -> List[Reached]:
    var out = List[Reached]()
    out.append(reached_of("barn"))
    out.append(reached_of("farm"))
    return out^


def _names(first: String, second: String, third: String = String()) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    if len(third.as_bytes()) > 0:
        out.append(third)
    return out^


def _shape(splits: List[Split], reached: List[Reached]) -> String:
    """Each group the force reaches with its targets: `barn:fleet;farm:hosts f1,f2`."""
    var out = List[String]()
    for i in range(len(splits)):
        out.append(String(reached[splits[i].at].name.as_str(), ":", splits[i].targets.describe()))
    return String(";").join(out)


def _refusal(request: ForceRequest, min: Optional[Version] = Optional[Version]()) raises -> String:
    var fake = Fake()
    var stores = group_stores(fake)
    var state = group_state(_hosts(), "2.5.0")
    try:
        _ = force_in_groups(operator("alice"), stores.ops, stores.desired, both_groups(min.copy()), state, request, NOW)
    except why:
        return String(why)
    return String()


# Proves: a fleet target reaches every group the call reaches, a role target the group of that name alone (`unknown_target` for
# a role that is no group reached), and a hosts target each group of its hosts, once, in the order of the groups, with the hosts
# of the group; a host the fleet has not heard from, and one in a group the call does not reach, is `unknown_target`.
# Catches: a fleet force that leaves a group out, a host sent to another group's force, or a host nobody heard from taken for a
# host of a group.
def test_the_targets_of_a_force_are_split_over_the_groups_it_reaches() raises:
    """The targets of a force are split over the groups it reaches."""
    var reached = _both()
    var state = group_state(_hosts(), "2.5.0")
    var every = split(reached, state.fleet, ForceTargets.fleet())
    assert_equal(_shape(every, reached), "barn:" + ForceTargets.fleet().describe() + ";farm:" + ForceTargets.fleet().describe())
    var one = split(reached, state.fleet, ForceTargets.of_role("farm"))
    assert_equal(_shape(one, reached), "farm:" + ForceTargets.of_role("farm").describe())
    var by_host = split(reached, state.fleet, ForceTargets.of_hosts(_names("b1", "f1", "f2")))
    var barn_only = List[String]()
    barn_only.append("b1")
    var expected = "barn:" + ForceTargets.of_hosts(barn_only^).describe()
    assert_equal(_shape(by_host, reached), expected + ";farm:" + ForceTargets.of_hosts(_names("f1", "f2")).describe())
    var refused_role = False
    try:
        _ = split(reached, state.fleet, ForceTargets.of_role("elsewhere"))
    except why:
        refused_role = String(why) == "unknown_target"
    assert_true(refused_role)
    var refused_host = False
    try:
        _ = split(reached, state.fleet, ForceTargets.of_hosts(_names("f1", "nobody")))
    except why:
        refused_host = String(why) == "unknown_target"
    assert_true(refused_host)
    var only_farm = List[Reached]()
    only_farm.append(reached_of("farm"))
    var outside = False
    try:
        _ = split(only_farm, state.fleet, ForceTargets.of_hosts(_names("b1", "f1")))
    except why:
        outside = String(why) == "unknown_target"
    assert_true(outside)


# Proves: a fleet force in groups is one change: each group's desired version of the package is set to the version forced,
# its generation raised and the version it replaces kept, one `force` entry for each group names it, the force stands in each
# group's marks (and the rollout file's marks of the package are left), the hosts of each group are ordered by it, and the
# answer counts the hosts ordered in all of them.
# Catches: a group left at its old version, an entry that does not name its group, or a group's force that stands in another's
# marks.
def test_a_force_in_groups_sets_every_group_and_orders_its_hosts() raises:
    """A force in groups sets every group and orders its hosts."""
    var fake = Fake()
    var stores = group_stores(fake)
    var state = group_state(_hosts(), "2.5.0")
    var made = force_in_groups(
        operator("alice"), stores.ops, stores.desired, both_groups(), state, fleet_request(PACKAGE, "2.5.0", PACKAGE), NOW
    )
    assert_equal(made.targeted, UInt32(3))
    assert_equal(len(made.entries), 2)
    assert_equal(made.entries[0].action, "force")
    assert_equal(made.entries[0].host_group.value(), "barn")
    assert_equal(made.entries[1].host_group.value(), "farm")
    var held = stores.desired.held_copy()
    var names = _names("barn", "farm")
    for i in range(len(names)):
        var one = held.host_groups.groups.get(names[i]).value().copy().desired.get(PACKAGE).value().copy()
        assert_equal(one.version, version("2.5.0"))
        assert_equal(one.generation, UInt64(3))
        assert_equal(one.replaced_version.value(), version("2.4.0"))
        var marks = stores.ops.state().marks_in(Optional[GroupName](GroupName(_checked=names[i])), PACKAGE)
        assert_equal(marks.force.value().version, version("2.5.0"))
        assert_equal(marks.force.value().digest.as_str(), digest(5))
    var farm = stores.ops.state().marks_in(Optional[GroupName](GroupName(_checked="farm")), PACKAGE)
    assert_equal(String(",").join(farm.force.value().hosts), "f1,f2")
    var barn = stores.ops.state().marks_in(Optional[GroupName](GroupName(_checked="barn")), PACKAGE)
    assert_equal(String(",").join(barn.force.value().hosts), "b1")
    assert_false(Bool(stores.ops.state().marks_in(Optional[GroupName](), PACKAGE).force))
    assert_equal(len(stores.ops.audit_log()), 2)
    assert_true(Bool(state.fleet.marks().group_forced.get("farm")))


# Proves: a call that names a group forces that group alone: the other group keeps its desired version, generation and marks,
# and the answer counts the hosts of the one.
# Catches: a group's force that reaches the groups it did not name.
def test_a_force_that_names_a_group_leaves_the_others_as_they_were() raises:
    """A force that names a group leaves the others as they were."""
    var fake = Fake()
    var stores = group_stores(fake)
    var state = group_state(_hosts(), "2.5.0")
    var request = fleet_request(PACKAGE, "2.5.0", PACKAGE)
    request.host_group = "farm"
    var made = force_in_groups(operator("alice"), stores.ops, stores.desired, both_groups(), state, request, NOW)
    assert_equal(made.targeted, UInt32(2))
    assert_equal(len(made.entries), 1)
    var held = stores.desired.held_copy()
    assert_equal(held.host_groups.groups.get("farm").value().copy().desired.get(PACKAGE).value().version, version("2.5.0"))
    var barn = held.host_groups.groups.get("barn").value().copy().desired.get(PACKAGE).value().copy()
    assert_equal(barn.version, version("2.4.0"))
    assert_equal(barn.generation, UInt64(2))
    assert_false(Bool(stores.ops.state().marks_in(Optional[GroupName](GroupName(_checked="barn")), PACKAGE).force))


# Proves: a refusal for any group changes nothing for any: a force that names a host no group has heard from, a group that lists
# no such package, a package no one defines, a version CI registered nothing for, a role that is no group and a confirmation
# that does not match, a version that is none or below the package's least, and a reason that is none, are each refused with their
# name, and the stores, the audit log and the fleet's marks are as they were.
# Catches: a force that sets the first group before it finds the second one's host is unknown, or one refused with another's name.
def test_a_force_in_groups_refused_for_one_group_changes_nothing_for_any() raises:
    """A force in groups refused for one group changes nothing for any."""
    assert_equal(_refusal(hosts_request(PACKAGE, "2.5.0", _names("b1", "nobody"))), "unknown_target")
    assert_equal(_refusal(role_request(PACKAGE, "2.5.0", "elsewhere")), "unknown_target")
    assert_equal(_refusal(fleet_request(PACKAGE, "2.5.0", "web")), "confirm_mismatch")
    assert_equal(_refusal(fleet_request(PACKAGE, "9.0", PACKAGE)), "no_digest")
    assert_equal(_refusal(fleet_request("nope", "2.5.0", "nope")), "unknown_service")
    assert_equal(_refusal(fleet_request("hostkeeper", "2.5.0", "hostkeeper")), "self_service")
    assert_equal(_refusal(fleet_request(PACKAGE, "", PACKAGE)), "invalid_request")
    assert_equal(_refusal(fleet_request(PACKAGE, "1..2", PACKAGE)), "invalid_request")
    var no_reason = fleet_request(PACKAGE, "2.5.0", PACKAGE)
    no_reason.reason = ""
    assert_equal(_refusal(no_reason), "invalid_request")
    assert_equal(_refusal(fleet_request(PACKAGE, "2.5.0", PACKAGE), Optional[Version](Version.parse("3.0"))), "below_min_version")
    var unlisted = fleet_request(PACKAGE, "2.5.0", PACKAGE)
    unlisted.host_group = "elsewhere"
    assert_equal(_refusal(unlisted), "not_in_host_group")
    var fake = Fake()
    var stores = group_stores(fake)
    var state = group_state(_hosts(), "2.5.0")
    var commits = fake.commits()
    try:
        _ = force_in_groups(
            operator("alice"), stores.ops, stores.desired, both_groups(), state, hosts_request(PACKAGE, "2.5.0", _names("b1", "nobody")), NOW
        )
    except _:
        pass
    assert_equal(fake.commits(), commits)
    assert_equal(len(stores.ops.audit_log()), 0)
    assert_equal(
        stores.desired.held_copy().host_groups.groups.get("barn").value().copy().desired.get(PACKAGE).value().version,
        version("2.4.0"),
    )


# Proves: a store that refuses the commit makes the force `store_failed` and changes nothing: no group's version, force or entry
# is kept, and the force is made once the store takes writes again.
# Catches: a force of several groups half made after a failed write.
def test_a_force_in_groups_the_store_refuses_changes_nothing() raises:
    """A force in groups the store refuses changes nothing."""
    var fake = Fake()
    var stores = group_stores(fake)
    var state = group_state(_hosts(), "2.5.0")
    var commits = fake.commits()
    fake.fail()
    var told = String()
    try:
        _ = force_in_groups(
            operator("alice"), stores.ops, stores.desired, both_groups(), state, fleet_request(PACKAGE, "2.5.0", PACKAGE), NOW
        )
    except why:
        told = String(why)
    assert_equal(told, "store_failed")
    assert_equal(fake.commits(), commits)
    assert_false(Bool(stores.ops.state().marks_in(Optional[GroupName](GroupName(_checked="farm")), PACKAGE).force))
    assert_equal(
        stores.desired.held_copy().host_groups.groups.get("farm").value().copy().desired.get(PACKAGE).value().version,
        version("2.4.0"),
    )
    fake.heal()
    var made = force_in_groups(
        operator("alice"), stores.ops, stores.desired, both_groups(), state, fleet_request(PACKAGE, "2.5.0", PACKAGE), NOW
    )
    assert_equal(made.targeted, UInt32(3))


# Proves: a version set with targets is forced in the groups as its release: the digest of the stored release is recorded in each
# group's marks, every group is set to the version and its hosts are ordered.
# Catches: a group force of a version CI set with targets that is refused `no_digest`, or one whose hosts are ordered nothing.
def test_a_version_set_with_targets_is_forced_in_the_groups_as_its_release() raises:
    """A version set with targets is forced in the groups as its release."""
    var fake = Fake()
    var stores = group_stores(fake)
    set_with_release(stores.desired, PACKAGE, "2.6.0", 6)
    var state = group_state(_hosts(), "2.5.0")
    var made = force_in_groups(
        operator("alice"), stores.ops, stores.desired, both_groups(), state, fleet_request(PACKAGE, "2.6.0", PACKAGE), NOW
    )
    assert_equal(made.targeted, UInt32(3))
    var farm = stores.ops.state().marks_in(Optional[GroupName](GroupName(_checked="farm")), PACKAGE)
    assert_equal(len(farm.force.value().digest.as_str().as_bytes()), 64)
    assert_equal(
        stores.desired.held_copy().host_groups.groups.get("barn").value().copy().desired.get(PACKAGE).value().version,
        version("2.6.0"),
    )


# Proves: a host whose daemon did not announce `forced-v1` is answered skipped with its reason, the others of its group are
# ordered, and the versions a group recorded as good or marked bad are kept by the registry.
# Catches: a group force that drops the skipped hosts from its answer, or one that fails for a group with marks of its own.
def test_a_force_in_groups_answers_the_hosts_it_skipped_and_keeps_the_marked_versions() raises:
    """A force in groups answers the hosts it skipped and keeps the marked versions."""
    var fake = Fake()
    var stores = group_stores(fake)
    var marked = OpsState()
    var marks = GroupMarks()
    marks.last_good = Optional[Version](version("2.4.0"))
    var table = OrderedMap[GroupMarks]()
    _ = table.insert(PACKAGE, marks^)
    _ = marked.host_groups.groups.insert("farm", table^)
    var ops = ops_on_fake(fake, marked^)
    var state = group_state(_hosts(), "2.5.0")
    withdraw(state, "f2", "forced-v1")
    var made = force_in_groups(
        operator("alice"), ops, stores.desired, both_groups(), state, fleet_request(PACKAGE, "2.5.0", PACKAGE), NOW
    )
    assert_equal(made.targeted, UInt32(2))
    assert_equal(len(made.skipped), 1)
    assert_equal(made.skipped[0].node_id, "f2")
    assert_equal(made.skipped[0].reason, "daemon_too_old")
    assert_equal(stores.desired.digests(PACKAGE).get(version("2.4.0")).value().digest.as_str(), digest(4))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
