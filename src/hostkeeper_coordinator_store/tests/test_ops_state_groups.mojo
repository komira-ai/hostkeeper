# =============================================================================
# test_ops_state_groups.mojo -- the marks of a package in a group, as a decision in the group reads them.
# =============================================================================
#
# Ports `the_marks_of_a_group_are_read_dropped_by_package_and_dropped_whole` of crates/hostkeeper-coordinator/src/
# host_groups_access_tests.rs (`group_marks`, `drop_group_packages`, `drop_group`). The other accessors of host_groups.rs
# (`marks_in`, `put_marks_in`, `edit_marks_in`, `halt_in`, `halt_acked_in`, `halt_seen_in`, `halt_generation_in`, `rollout_in`,
# `set_rollout_in`) have no test of their own in the Rust crate (the fleet's calls reach them); the tests here are written for
# the port, and prove what the Rust code's doc comments say.
# Not ported: the tests of the store's group calls (`the_store_answers_the_groups_one_group_and_the_mode`, the fleet's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import MarksEdit, OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.rollouts import Pause, Rollout


def _v(text: String) raises -> Version:
    return Version.parse(text)


def _name(text: String) raises -> GroupName:
    return GroupName.parse(text)


def _halt(node: String) raises -> Halt:
    return Halt(node, String("tainted"), _v("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK)


def _ack(node: String) raises -> HaltAck:
    return HaltAck(node, _v("1.5"), Optional[UpdateResult]())


def _rollout() raises -> Rollout:
    var done = OrderedSet()
    _ = done.insert(String("n1"))
    return Rollout(Optional[Version](_v("2.0")), 3, done^, Optional[Pause]())


def _put(mut state: OpsState, group: String, package: String, var marks: GroupMarks) raises:
    var packages = state.host_groups.groups.get(group)
    var table = OrderedMap[GroupMarks]()
    if packages:
        table = packages.take()
    _ = table.insert(package, marks^)
    _ = state.host_groups.groups.insert(group, table^)


struct _SetHaltGeneration(MarksEdit):
    var to: UInt64
    var bad: Version

    def __init__(out self, to: UInt64) raises:
        self.to = to
        self.bad = Version.parse("9.9")

    def edit(mut self, mut marks: ServiceOps):
        marks.halt_generation = self.to
        marks.bad.append(self.bad.copy())


# Proves: the marks of a package in a group read as the default for a pair with none; dropping the packages a group no longer
# lists takes their marks but their minimum versions and leaves the marks of the packages kept; dropping the marks of a group
# not held changes nothing; dropping a group takes all its marks.
# Catches: a `Put` that forgets the minimum version `SetMinVersion` set, or one that drops the halt of a package it still lists.
def test_the_marks_of_a_group_are_read_dropped_by_package_and_dropped_whole() raises:
    var web = _name("web")
    var state = OpsState()
    assert_true(state.group_marks(web, "svc") == GroupMarks())
    var svc = GroupMarks()
    svc.min_version = Optional[Version](_v("1.0"))
    svc.last_good = Optional[Version](_v("1.5"))
    svc.force_generation = 2
    _put(state, "web", "svc", svc^)
    var cfg = GroupMarks()
    cfg.last_good = Optional[Version](_v("2.0"))
    _put(state, "web", "cfg", cfg^)
    var kept = GroupMarks()
    kept.last_good = Optional[Version](_v("3.0"))
    _put(state, "web", "kept", kept^)
    state.drop_group_packages(_name("db"), List[String]())
    assert_equal(len(state.host_groups.groups.get("web").value()), 3)

    var listed: List[String] = ["kept"]
    state.drop_group_packages(web, listed)
    var only_min = GroupMarks()
    only_min.min_version = Optional[Version](_v("1.0"))
    assert_true(state.group_marks(web, "svc") == only_min)
    assert_true(state.group_marks(web, "cfg") == GroupMarks())
    assert_equal(state.group_marks(web, "kept").last_good.value().as_str(), "3.0")
    assert_false(state.host_groups.groups.get("web").value().contains("cfg"))

    state.drop_group(web)
    assert_true(state.host_groups.is_empty())
    assert_equal(len(state.host_groups.groups), 0)


# Proves: with no group the marks are the service's own; with a group the halt, last good version and force are the group's and
# the versions marked bad and the failure acknowledgements are the service's, whichever the group.
# Catches: a group that reads another group's halt, and a bad version that is forgotten in the group that did not mark it.
def test_the_marks_in_a_group_are_the_groups_beside_the_packages_own() raises:
    var state = OpsState()
    var own = ServiceOps()
    own.halt = Optional[Halt](_halt("own"))
    own.bad.append(_v("1.9"))
    own.last_good = Optional[Version](_v("1.0"))
    _ = state.services.insert(String("svc"), own^)
    var in_web = GroupMarks()
    in_web.halt = Optional[Halt](_halt("web-host"))
    in_web.halt_acked.append(_ack("a"))
    in_web.halt_seen.append(_ack("b"))
    in_web.halt_generation = 4
    in_web.last_good = Optional[Version](_v("1.7"))
    in_web.force_generation = 5
    _put(state, "web", "svc", in_web^)

    var plain = state.marks_in(Optional[GroupName](), "svc")
    assert_equal(plain.halt.value().node_id, "own")
    assert_equal(plain.last_good.value().as_str(), "1.0")
    var grouped = state.marks_in(Optional[GroupName](_name("web")), "svc")
    assert_equal(grouped.halt.value().node_id, "web-host")
    assert_equal(len(grouped.halt_acked), 1)
    assert_equal(len(grouped.halt_seen), 1)
    assert_equal(grouped.halt_generation, 4)
    assert_equal(grouped.last_good.value().as_str(), "1.7")
    assert_equal(grouped.force_generation, 5)
    assert_equal(len(grouped.bad), 1)
    var elsewhere = state.marks_in(Optional[GroupName](_name("db")), "svc")
    assert_false(Bool(elsewhere.halt))
    assert_equal(len(elsewhere.bad), 1)
    assert_equal(len(state.marks_in(Optional[GroupName](), "absent").bad), 0)


# Proves: the halt, its reports and its generation are read where the group keeps them, or the service's own with no group, and
# are none, empty and 0 for a pair that has none.
# Catches: an accessor that answers the service's halt for a group's decision.
def test_the_halt_accessors_read_the_group_or_the_service() raises:
    var state = OpsState()
    var own = ServiceOps()
    own.halt = Optional[Halt](_halt("own"))
    own.halt_acked.append(_ack("own-a"))
    own.halt_seen.append(_ack("own-s"))
    own.halt_generation = 2
    _ = state.services.insert(String("svc"), own^)
    var in_web = GroupMarks()
    in_web.halt = Optional[Halt](_halt("web-host"))
    in_web.halt_acked.append(_ack("web-a"))
    in_web.halt_seen.append(_ack("web-s"))
    in_web.halt_generation = 7
    _put(state, "web", "svc", in_web^)
    var none = Optional[GroupName]()
    var web = Optional[GroupName](_name("web"))
    var db = Optional[GroupName](_name("db"))

    assert_equal(state.halt_in(none, "svc").value().node_id, "own")
    assert_equal(state.halt_in(web, "svc").value().node_id, "web-host")
    assert_equal(state.halt_acked_in(none, "svc")[0].node_id, "own-a")
    assert_equal(state.halt_acked_in(web, "svc")[0].node_id, "web-a")
    assert_equal(state.halt_seen_in(none, "svc")[0].node_id, "own-s")
    assert_equal(state.halt_seen_in(web, "svc")[0].node_id, "web-s")
    assert_equal(state.halt_generation_in(none, "svc"), 2)
    assert_equal(state.halt_generation_in(web, "svc"), 7)

    assert_false(Bool(state.halt_in(none, "absent")))
    assert_false(Bool(state.halt_in(db, "svc")))
    assert_false(Bool(state.halt_in(web, "absent")))
    assert_equal(len(state.halt_acked_in(none, "absent")), 0)
    assert_equal(len(state.halt_acked_in(db, "svc")), 0)
    assert_equal(len(state.halt_seen_in(none, "absent")), 0)
    assert_equal(len(state.halt_seen_in(db, "svc")), 0)
    assert_equal(state.halt_generation_in(none, "absent"), 0)
    assert_equal(state.halt_generation_in(db, "svc"), 0)


# Proves: marks put back with no group are the service's own; with a group the group's own go to the group's marks (its minimum
# version stays) and the package's to the service's, and an edit is read, made and put back the same way.
# Catches: a group's halt written to the service's marks, where every other group would then read it.
def test_marks_are_put_back_to_where_each_belongs() raises:
    var state = OpsState()
    var web = Optional[GroupName](_name("web"))
    var in_web = GroupMarks()
    in_web.min_version = Optional[Version](_v("1.0"))
    _put(state, "web", "svc", in_web^)

    var edit = _SetHaltGeneration(6)
    state.edit_marks_in(web, "svc", edit)
    var group = state.group_marks(_name("web"), "svc")
    assert_equal(group.halt_generation, 6)
    assert_equal(group.min_version.value().as_str(), "1.0")
    var own = state.services.get("svc").value().copy()
    assert_equal(own.halt_generation, 0)
    assert_equal(len(own.bad), 1)

    var plain = ServiceOps()
    plain.halt_generation = 3
    state.put_marks_in(Optional[GroupName](), "svc", plain^)
    assert_equal(state.services.get("svc").value().halt_generation, 3)
    var alone = _SetHaltGeneration(8)
    state.edit_marks_in(Optional[GroupName](), "other", alone)
    assert_equal(state.services.get("other").value().halt_generation, 8)


# Proves: the plan position of a service is the service's own with no group; in a group it is the group's, none while it holds
# nothing; setting it with no group keeps it with the services and in a group with the group's marks.
# Catches: a group's plan position stored in the services' table, where the plans of the services alone are read.
def test_the_plan_position_is_read_and_set_where_it_belongs() raises:
    var state = OpsState()
    var none = Optional[GroupName]()
    var web = Optional[GroupName](_name("web"))
    assert_false(Bool(state.rollout_in(none, "svc")))
    assert_false(Bool(state.rollout_in(web, "svc")))
    state.set_rollout_in(none, "svc", _rollout())
    assert_equal(state.rollout_in(none, "svc").value().entered, 3)
    assert_false(Bool(state.rollout_in(web, "svc")))
    state.set_rollout_in(web, "svc", _rollout())
    assert_equal(state.rollout_in(web, "svc").value().entered, 3)
    assert_equal(state.group_marks(_name("web"), "svc").rollout.entered, 3)
    state.set_rollout_in(web, "svc", Rollout())
    assert_false(Bool(state.rollout_in(web, "svc")))
    assert_true(Bool(state.rollout_in(none, "svc")))
    state.set_rollout_in(web, "other", _rollout())
    assert_equal(state.rollout_in(web, "other").value().entered, 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
