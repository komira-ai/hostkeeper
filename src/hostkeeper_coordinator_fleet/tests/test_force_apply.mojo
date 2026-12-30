# =============================================================================
# test_force_apply.mojo -- what a force writes to the marks, and the end of a force.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/force_tests.rs and force_end tests assert of `Forcing::apply`
# (force.rs) and of `end`, `end_by_setter` and `end_by_ci` (force_end.rs; the Rust tests of the end are in force_tests.rs and
# desired_tests.rs). Ported as `test_<rust_name>`: end_by_ci_ends_a_force_only_for_another_version (at the level of the store,
# over a fake backend).
#
# The other tests of those files run a coordinator: a force, the heartbeat that follows it and the order read off the reply. The
# marks the force makes are asserted here on `Forcing.apply` over an ops state, under descriptive names; the Rust names are those
# of the rig tests deferred to the Core unit: a_force_marks_the_versions_it_leaves_bad_and_lifts_the_one_it_forces,
# a_force_clears_a_standing_halt_and_remembers_who_reported_it, a_set_desired_of_another_version_ends_the_force_and_audits_it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import UpdateResult, Version

from hostkeeper_coordinator_store.audit import AuditEntry, Named
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.force import ForceTargets
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import ops_on_fake
from hostkeeper_coordinator_store.registry import Digest, IndexRecord, Release

from hostkeeper_decide.testing import digest, id, version

from hostkeeper_coordinator_fleet.caller import Operator, TokenName
from hostkeeper_coordinator_fleet.force_apply import Forcing
from hostkeeper_coordinator_fleet.force_end import end, end_by_ci, end_by_setter
from hostkeeper_coordinator_fleet.force_plan import ForcePlan


def _operator() raises -> Operator:
    return Operator.named(TokenName.parse("alice"))


def _forcing_as(
    group: Optional[GroupName], left: List[Version], include_held: Bool, var release: Release
) raises -> Forcing:
    """A force of `web` to 2.0 by `alice` that orders `d1` and `d2` and leaves the versions `left`, as the release `release`."""
    var planned = ForcePlan()
    planned.ordered.append(id("d1"))
    planned.ordered.append(id("d2"))
    planned.left = left.copy()
    planned.passed.append("d9:db")
    return Forcing(
        group.copy(),
        String("web"),
        version("2.0"),
        release^,
        _operator(),
        String("fix the farm"),
        ForceTargets.fleet(),
        include_held,
        planned^,
    )


def _forcing(group: Optional[GroupName], left: List[Version], include_held: Bool = False) raises -> Forcing:
    """A force of `web` to 2.0 by `alice` as the package of `digest(2)`."""
    return _forcing_as(group, left, include_held, Release.package(Digest.parse(digest(2))))


def _actions(entries: List[AuditEntry]) -> String:
    var out = List[String]()
    for i in range(len(entries)):
        out.append(entries[i].action)
    return String(",").join(out)


def _halted() raises -> Halt:
    return Halt(String("d3"), String("disk"), version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK)


# Proves: a force stands in the marks as a record of the version, the operator, the reason, the targets, whether it included the
# held pairs and the hosts it ordered; raises the force generation and the halt generation by one; and answers one `force` entry
# by the operator for the service whose reason says the version, the targets and the slot holders it passed.
# Catches: a force that stands under another generation than its marks', one audited without its targets, or one that names the
# hosts it did not order.
def test_a_force_stands_in_the_marks_as_a_record_and_raises_both_generations() raises:
    """A force stands in the marks as a record and raises both generations."""
    var state = OpsState()
    var entries = _forcing(Optional[GroupName](), List[Version](), True).apply(state)
    assert_equal(_actions(entries), "force")
    assert_equal(entries[0].by, "alice")
    assert_equal(entries[0].service.value(), "web")
    assert_false(Bool(entries[0].host_group))
    assert_equal(
        entries[0].reason.value(), "fix the farm; version 2.0; targets " + ForceTargets.fleet().describe() + "; include_held; passed d9:db"
    )
    var marks = state.marks_in(Optional[GroupName](), "web")
    assert_equal(marks.force_generation, UInt64(1))
    assert_equal(marks.halt_generation, UInt64(1))
    var record = marks.force.value().copy()
    assert_equal(record.version, version("2.0"))
    assert_equal(record.generation, UInt64(1))
    assert_equal(record.by, "alice")
    assert_equal(record.reason, "fix the farm")
    assert_true(record.include_held)
    assert_equal(String(",").join(record.hosts), "d1,d2")
    assert_equal(record.halt_generation, UInt64(1))
    assert_equal(record.digest.as_str(), digest(2))
    _ = _forcing(Optional[GroupName](), List[Version]()).apply(state)
    assert_equal(state.marks_in(Optional[GroupName](), "web").force_generation, UInt64(2))
    assert_equal(state.marks_in(Optional[GroupName](), "web").halt_generation, UInt64(2))


# Proves: a force of a version marked bad lifts the mark first (`unmark_bad`, and it is no longer a version a force left), each
# version the force leaves is marked bad once, by force, with an entry for each, and a version already bad is not marked or
# audited again.
# Catches: a force that orders a version the coordinator never orders again, or marks a left version twice.
def test_a_force_lifts_the_mark_of_its_version_and_marks_the_versions_it_leaves() raises:
    """A force lifts the mark of its version and marks the versions it leaves."""
    var state = OpsState()
    var before = ServiceOps()
    before.bad.append(version("2.0"))
    before.bad_by_force.append(version("2.0"))
    before.bad.append(version("3.0"))
    _ = state.services.insert("web", before^)
    var left = List[Version]()
    left.append(version("3.0"))
    left.append(version("4.0"))
    var entries = _forcing(Optional[GroupName](), left).apply(state)
    assert_equal(_actions(entries), "force,unmark_bad,mark_bad")
    assert_equal(entries[1].reason.value(), "2.0 is forced")
    assert_equal(entries[2].reason.value(), "4.0 is left by the force to 2.0")
    var marks = state.marks_in(Optional[GroupName](), "web")
    assert_equal(len(marks.bad), 2)
    assert_equal(marks.bad[0], version("3.0"))
    assert_equal(marks.bad[1], version("4.0"))
    assert_equal(len(marks.bad_by_force), 1)
    assert_equal(marks.bad_by_force[0], version("4.0"))


# Proves: a force clears the standing halt: it answers a `clear_halt` entry, takes the halt out, remembers the report of the
# host that raised it and those it saw as acknowledged (one for each host, the latest, so the report a host made before is
# replaced), so the host is not halted again by the
# report it already made.
# Catches: a force that leaves the halt standing, or clears it without remembering whose report it was, so the same report halts
# the service again.
def test_a_force_clears_the_halt_and_remembers_who_reported_it() raises:
    """A force clears the halt and remembers who reported it."""
    var state = OpsState()
    var before = ServiceOps()
    before.halt = Optional[Halt](_halted())
    before.halt_seen.append(HaltAck(String("d4"), version("2.0"), Optional[UpdateResult]()))
    before.halt_acked.append(HaltAck(String("d4"), version("1.0"), Optional[UpdateResult]()))
    before.halt_acked.append(HaltAck(String("d5"), version("1.0"), Optional[UpdateResult]()))
    _ = state.services.insert("web", before^)
    var entries = _forcing(Optional[GroupName](), List[Version]()).apply(state)
    assert_equal(_actions(entries), "force,clear_halt")
    assert_equal(entries[1].reason.value(), "cleared by the force to 2.0")
    var marks = state.marks_in(Optional[GroupName](), "web")
    assert_false(Bool(marks.halt))
    assert_equal(len(marks.halt_acked), 3)
    assert_equal(marks.halt_acked[0].node_id, "d5")
    assert_equal(marks.halt_acked[1].node_id, "d3")
    assert_equal(marks.halt_acked[2].node_id, "d4")
    assert_equal(marks.halt_acked[2].target, version("2.0"))
    assert_equal(len(marks.halt_seen), 0)


# Proves: a force of a package of a host group is made in the group's marks, not the service's own, and its entries name the
# group.
# Catches: a group's force that stands in the marks of a service of the rollout file of the same name.
def test_a_force_of_a_groups_package_stands_in_the_group() raises:
    """A force of a group's package stands in the group."""
    var state = OpsState()
    var farm = GroupName(_checked="farm")
    var entries = _forcing(Optional[GroupName](farm.copy()), List[Version]()).apply(state)
    assert_equal(entries[0].host_group.value(), "farm")
    assert_false(Bool(state.marks_in(Optional[GroupName](), "web").force))
    assert_true(Bool(state.marks_in(Optional[GroupName](farm.copy()), "web").force))


# Proves: a force of another version ends when a version is set: it is taken out of the marks and audited `force_ended` by the
# setter, with the version set, who set it and the force that ended; the force of the version set stands, and a service with no
# force ends none.
# Catches: a force that outlives the set of another version, which would hold the pairs out of the update plan, or one that ends
# when its own version is set.
def test_end_ends_a_force_only_for_another_version() raises:
    """End ends a force only for another version."""
    var state = OpsState()
    assert_false(Bool(end(state, Optional[GroupName](), "web", version("3.0"), Named("ci"), "run 1")))
    _ = _forcing(Optional[GroupName](), List[Version]()).apply(state)
    assert_false(Bool(end(state, Optional[GroupName](), "web", version("2.0"), Named("ci"), "run 1")))
    assert_true(Bool(state.marks_in(Optional[GroupName](), "web").force))
    var ended = end(state, Optional[GroupName](), "web", version("3.0"), Named("ci"), "run 1")
    assert_equal(ended.value().action, "force_ended")
    assert_equal(ended.value().by, "ci")
    assert_equal(ended.value().service.value(), "web")
    assert_equal(ended.value().reason.value(), "3.0 set by run 1; the force to 2.0 ends")
    assert_false(Bool(state.marks_in(Optional[GroupName](), "web").force))


# Proves: the end of a group's force names the group and takes the force out of the group's marks alone.
# Catches: an end of the rollout file's force by a group's rollback.
def test_the_end_of_a_groups_force_names_the_group() raises:
    """The end of a group's force names the group."""
    var state = OpsState()
    var farm = GroupName(_checked="farm")
    _ = _forcing(Optional[GroupName](farm.copy()), List[Version]()).apply(state)
    _ = _forcing(Optional[GroupName](), List[Version]()).apply(state)
    var ended = end(state, Optional[GroupName](farm.copy()), "web", version("3.0"), Named("coordinator"), "a rollback")
    assert_equal(ended.value().host_group.value(), "farm")
    assert_false(Bool(state.marks_in(Optional[GroupName](farm.copy()), "web").force))
    assert_true(Bool(state.marks_in(Optional[GroupName](), "web").force))


# Proves: over a store, a CI set of another version ends the standing force, written first and audited as CI's, and answers true;
# a set of the version forced, or of a service with no force, answers false and writes nothing; and a store that refuses the
# write raises and leaves the force standing.
# Catches: an end that is made in memory only, one audited as nobody's, or one that is dropped when the audit write fails.
def test_end_by_ci_ends_a_force_only_for_another_version() raises:
    """End by CI ends a force only for another version."""
    var fake = Fake()
    var state = OpsState()
    _ = _forcing(Optional[GroupName](), List[Version]()).apply(state)
    var ops = ops_on_fake(fake, state^)
    assert_false(end_by_ci(ops, "web", version("2.0"), "run 9"))
    assert_false(end_by_ci(ops, "db", version("3.0"), "run 9"))
    assert_equal(fake.commits(), UInt64(0))
    fake.fail()
    var failed = False
    try:
        _ = end_by_ci(ops, "web", version("3.0"), "run 9")
    except _:
        failed = True
    assert_true(failed)
    assert_true(Bool(ops.marks("web").force))
    fake.heal()
    assert_true(end_by_ci(ops, "web", version("3.0"), "run 9"))
    assert_false(Bool(ops.marks("web").force))
    var log = ops.audit_log()
    assert_equal(log[len(log) - 1].action, "force_ended")
    assert_equal(log[len(log) - 1].by, "ci")
    assert_false(end_by_setter(ops, "web", version("3.0"), Named("alice"), "alice"))


# Proves: a force of a release index records the index's digest and the index's record with the force, and orders the hosts as
# any force does.
# Catches: a force of a version set over an index that records no digest, which a restart of the coordinator could not read back.
def test_a_force_of_a_release_index_records_its_digest_and_record() raises:
    """A force of a release index records its digest and record."""
    var state = OpsState()
    var record = IndexRecord(Digest.parse(digest(6)))
    var entries = _forcing_as(Optional[GroupName](), List[Version](), False, Release.of_index(record^)).apply(state)
    assert_equal(_actions(entries), "force")
    var stored = state.marks_in(Optional[GroupName](), "web").force.value().copy()
    assert_equal(stored.digest.as_str(), digest(6))
    assert_equal(stored.release_index.value().digest.as_str(), digest(6))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
