# =============================================================================
# test_group_halt.mojo -- `Releases.Halt` once the coordinator holds a host group.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/group_halt_scope_tests.rs asserts of group_halt.rs and of
# the halt's scope, as state-level tests; the rig tests of that file are the groups package's test_group_halt_scope.mojo:
#
#   - ported as `test_<rust_name>`, none: `a_scope_holds_every_host_at_a_halted_version_and_its_hosts_after` is
#     hostkeeper_decide's (test_fleet_marks.mojo); the tests here are the group halt's own.
#   - not ported, the operator calls and the farm of host groups (the groups package's): the `Releases.Halt` request and its
#     refusals `unknown_service`, `invalid_request` for a reason, `not_in_host_group` (`reach`), which the caller of
#     `halt_in_groups` makes before it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup
from hostkeeper_coordinator_store.ops_store import ops_on_fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.group_halt import GroupHaltRefused, halt_in_groups, halt_targets
from hostkeeper_coordinator_fleet.halt import HaltRefused


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _store(fake: Fake) raises -> DesiredStore[Fake]:
    """A store holding the groups `alpha` (`tierstore` at 2.0) and `beta` (`tierstore` at 3.0) and `gamma` (no desired
    version)."""
    var store = DesiredStore[Fake].open(fake.copy())
    var groups = OrderedMap[HostGroup]()
    var names = _strings("alpha", "beta", "gamma")
    var versions = _strings("2.0", "3.0", "")
    for i in range(3):
        var wanted = OrderedMap[GroupDesired]()
        if versions[i].byte_length() > 0:
            _ = wanted.insert("tierstore", GroupDesired(version(versions[i]), 1, Optional[String](), Optional[Version]()))
        _ = groups.insert(names[i], HostGroup(_strings("tierstore", "hostkeeper"), Policy(), 1, "alice", 1800000000, wanted^))
    var staged = store.stage_open()
    staged.after.host_groups.groups = groups^
    _ = store.commit_staged(staged^)
    return store^


def _groups(*names: String) -> List[GroupName]:
    var out = List[GroupName]()
    for i in range(len(names)):
        out.append(GroupName(_checked=names[i]))
    return out^


# Proves: the targets of a halt are the groups reached that have a desired version of the package, each with its own version,
# in the order reached.
# Catches: a halt that holds a group at another group's version, or in a group with nothing desired.
def test_the_targets_of_a_halt_are_the_groups_with_a_desired_version() raises:
    """The targets of a halt are the groups with a desired version."""
    var store = _store(Fake())
    var targets = halt_targets(store, _groups("alpha", "gamma", "beta"), "tierstore")
    assert_equal(len(targets), 2)
    assert_equal(targets[0].group.as_str(), "alpha")
    assert_equal(targets[0].version, version("2.0"))
    assert_equal(targets[1].group.as_str(), "beta")
    assert_equal(targets[1].version, version("3.0"))


# Proves: a halt of a package in groups halts each group that has a desired version, at its own, with one entry for each
# naming it, and answers the first; a second halt of the same groups is refused as already standing; reached groups that
# have no desired version make the call `invalid_request` and write nothing.
# Catches: one halt for all the groups, an entry that names no group, or a halt of a package nothing is desired of.
def test_a_halt_in_groups_halts_each_group_at_its_own_version() raises:
    """A halt in groups halts each group at its own version."""
    var fake = Fake()
    var store = _store(fake)
    var ops = ops_on_fake(fake, OpsState())
    var first = halt_in_groups(ops, store, _groups("alpha", "beta"), "tierstore", Named("alice"), "hold")
    assert_equal(first.host_group.value(), "alpha")
    assert_equal(first.by, "alice")
    assert_equal(len(fake.audit()), 2)
    assert_equal(fake.audit()[1].detail.host_group.value(), "beta")
    assert_equal(ops.state().halt_in(Optional[GroupName](GroupName(_checked="beta")), "tierstore").value().target, version("3.0"))
    var already = False
    try:
        _ = halt_in_groups(ops, store, _groups("alpha", "beta"), "tierstore", Named("alice"), "hold")
    except why:
        already = Bool(why.halt) and why.halt.value().already
    assert_true(already)
    var nothing = False
    var commits = fake.commits()
    try:
        _ = halt_in_groups(ops, store, _groups("gamma"), "tierstore", Named("alice"), "hold")
    except why:
        nothing = why.no_target
    assert_true(nothing)
    assert_equal(fake.commits(), commits)


# Proves: the refusal of a halt in groups reads as its cause: no group with a desired version of the package, or the halt's own
# refusal.
# Catches: a refusal that answers no text to the caller who reads it.
def test_the_refusal_of_a_halt_in_groups_reads_as_its_cause() raises:
    """The refusal of a halt in groups reads as its cause."""
    assert_equal(String(GroupHaltRefused(True, Optional[HaltRefused]())), "no group has a desired version of the package")
    assert_equal(
        String(GroupHaltRefused(False, Optional[HaltRefused](HaltRefused(True, Optional[OpsError]())))),
        "a halt stands already",
    )
    assert_equal(String(GroupHaltRefused(False, Optional[HaltRefused]())), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
