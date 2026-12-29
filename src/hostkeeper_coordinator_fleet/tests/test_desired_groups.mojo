# =============================================================================
# test_desired_groups.mojo -- the desired state of a package in a host group, and a rollback's write of it.
# =============================================================================
#
# New behaviour tests of `projected`, `group_desired`, `of_def` and `set_group_version` of
# crates/hostkeeper-coordinator/src/desired_groups.rs (`group_desired` and `of_def` are desired_groups.mojo's, the store's
# `set_group_version` is desired_store.mojo's): the Rust crate tests them through the host-group calls (host_groups_tests.rs,
# group_decision_tests.rs), which are the groups package's, and through the rollback of a group's package.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailedHosts, GroupName as DecideGroup, GroupScope
from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.desired_groups import group_desired, of_def
from hostkeeper_coordinator_fleet.testing_halts import web_services


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i])
    return out^


def _store(fake: Fake) raises -> DesiredStore[Fake]:
    """A store holding the group `farm`: `tierstore` desired at 2.4.0 (generation 2), `hostkeeper` with none."""
    var store = DesiredStore[Fake].open(fake.copy())
    var wanted = OrderedMap[GroupDesired]()
    _ = wanted.insert("tierstore", GroupDesired(version("2.4.0"), 2, Optional[String]("run-7"), Optional[Version](version("2.3.0"))))
    var groups = OrderedMap[HostGroup]()
    _ = groups.insert("farm", HostGroup(_strings("tierstore", "hostkeeper"), Policy(), 3, "alice", 1800000000, wanted^))
    var staged = store.stage_open()
    staged.after.host_groups.groups = groups^
    _ = store.commit_staged(staged^)
    return store^


# Proves: the desired state of a package in a group is the group's version, the group's `max_updating` and `min_up` as the
# limits of the group's name, and none for a package the group has no desired version for or a group that is not held.
# Catches: a group's package desired at the version of another, or limits left to the roles of a farm that has no roles.
def test_the_desired_state_of_a_package_in_a_group_is_its_version_and_the_groups_limits() raises:
    """The desired state of a package in a group is its version and the group's limits."""
    var store = _store(Fake())
    var farm = GroupName(_checked="farm")
    var wanted = group_desired(store, farm, "tierstore").value().copy()
    assert_equal(wanted.version, version("2.4.0"))
    assert_true(Bool(wanted.max_updating.get("farm")))
    assert_true(Bool(wanted.min_up.get("farm")))
    assert_equal(wanted.min_up.get("farm").value(), UInt32(0))
    assert_false(Bool(group_desired(store, farm, "hostkeeper")))
    assert_false(Bool(group_desired(store, GroupName(_checked="elsewhere"), "tierstore")))


# Proves: the desired state of the service a definition stands for is its group's for a definition made for one, and the
# service's own for one made for none.
# Catches: a service made for a group read from the rollout file's desired state.
def test_the_desired_state_of_a_definition_is_its_groups_or_its_own() raises:
    """The desired state of a definition is its group's or its own."""
    var store = _store(Fake())
    var def_ = web_services().get(String("web")).value().copy()
    assert_false(Bool(of_def(store, def_)))
    var made = def_.copy()
    made.name = "tierstore"
    made.scope = Optional[GroupScope](GroupScope(DecideGroup(_checked="farm"), Optional[Int](), 1, FailedHosts.STOP, False))
    assert_equal(of_def(store, made).value().version, version("2.4.0"))
    var own = def_.copy()
    own.name = "tierstore"
    assert_false(Bool(of_def(store, own)))


# Proves: a rollback of a group's package sets its version, remembers the version it replaces, raises the generation by one
# and names no writer, in the backend too; a package the group has no desired version for, and a group not held, change
# nothing.
# Catches: a rollback that loses the version it replaces (the next write could not name it), or that does not raise the
# generation (a write that names the old one would still land).
def test_a_rollback_of_a_groups_package_replaces_its_version_and_counts_the_generation() raises:
    """A rollback of a group's package replaces its version and counts the generation."""
    var fake = Fake()
    var store = _store(fake)
    var farm = GroupName(_checked="farm")
    _ = store.set_group_version(farm, "tierstore", version("2.3.0"))
    var held = store.held_copy().host_groups.groups.get("farm").value().copy().desired.get("tierstore").value().copy()
    assert_equal(held.version, version("2.3.0"))
    assert_equal(held.replaced_version.value(), version("2.4.0"))
    assert_equal(held.generation, UInt64(3))
    assert_false(Bool(held.write_id))
    var commits = fake.commits()
    _ = store.set_group_version(farm, "hostkeeper", version("1.0"))
    _ = store.set_group_version(GroupName(_checked="elsewhere"), "tierstore", version("1.0"))
    assert_equal(fake.commits(), commits)
    assert_equal(group_desired(store, farm, "tierstore").value().version, version("2.3.0"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
