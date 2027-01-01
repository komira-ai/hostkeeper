# =============================================================================
# test_bridge.mojo -- the records of the store as the fleet's decision reads them.
# =============================================================================
#
# A table test of `marks_of` (crates/hostkeeper-coordinator/src/holds.rs) over the rich operations state of the store's
# conformance data: each row names a field of the fleet's `Marks` and what it must hold for that state, the way the Rust
# `marks_of` reads the state. With it the cases of `halt.rs` `HaltScope::of`, of `maintenance_runs.rs` `Step::in_turn` and
# `Run::cordons_for_repair`, of `bad_version` and of the conversion of a desired state, which the Rust crate tests through
# its rig (marks_tests.rs, state_safety_halt_tests.rs, maintenance_runs_tests.rs, holds_tests.rs).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import HostId, UpdateResult, Version

from hostkeeper_coordinator_store.conformance_data import rich_ops
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.force import ForceRecord, ForceTargets
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark
from hostkeeper_coordinator_store.holds import HoldMark as StoreHoldMark
from hostkeeper_coordinator_store.holds import HoldScope as StoreHoldScope
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step, sample_runs
from hostkeeper_coordinator_store.assignment import ServiceAssignments as StoreAssignments
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.role_limits import RoleLimits as StoreLimits
from hostkeeper_coordinator_store.rollouts import Pause as StorePause
from hostkeeper_coordinator_store.rollouts import Rollout as StoreRollout

from hostkeeper_decide.assignment import Entry
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.marks import HoldScope, halt_key
from hostkeeper_decide.ordered import pair_key
from hostkeeper_decide.testing import beat, id, role, version

from hostkeeper_coordinator_fleet.bridge import (
    bad_version,
    desired_of,
    halt_scope_of,
    marks_of,
    on_bad_version,
    run_cordons_for_repair,
    run_is_repair,
    step_in_turn,
)
from hostkeeper_coordinator_fleet.fleet_state import FleetState


# Proves: the marks the fleet keeps of the rich operations state are what the Rust `marks_of` reads: the holds, the assignments of every service named (an empty one too), the labels of every host, the exclusions as
# (service, host) pairs, the plan positions, the halted services and the scope of each halt, the versions marked bad, the
# failures and halts acknowledged as (host, version) pairs, and the hosts in their turn of a maintenance run and those a
# repair run cordons. A service with a force that stands is forced for the hosts that are host ids.
# Catches: a mark read from the wrong field of the state, one that is dropped or kept when the state has it at its default, and
# a hold dropped or read under another scope.
def test_the_marks_of_the_rich_state_are_what_the_rust_reads() raises:
    """The marks of the rich state are what the Rust reads."""
    var marks = marks_of(rich_ops())
    assert_equal(len(marks.holds), 2)
    var at_host = 0 if marks.holds[0].scope == HoldScope.host("s3") else 1
    assert_equal(marks.holds[at_host].service, "kbf")
    assert_true(marks.holds[at_host].scope == HoldScope.host("s3"))
    assert_equal(marks.holds[at_host].reason, "b")
    assert_equal(marks.holds[at_host].by, "op")
    assert_equal(marks.holds[at_host].at_unix, 5)
    assert_true(marks.holds[1 - at_host].scope == HoldScope.fleet())
    assert_equal(len(marks.forced), 0)
    assert_equal(len(marks.assignments), 2)
    var kbf = marks.assignments.get("kbf").value().copy()
    assert_true(kbf.roles.get("storage").value() == Entry.INCLUDE)
    assert_true(kbf.hosts.get("s4").value() == Entry.EXCLUDE)
    assert_true(kbf.role_min_versions.get("storage").value() == version("1.0"))
    assert_equal(kbf.uninstall.get("s5").value(), 2)
    assert_equal(kbf.uninstall_generation, 2)
    assert_true(marks.assignments.get("idle").value().is_empty())
    assert_equal(len(marks.labels), 2)
    assert_equal(marks.labels.get("s1").value().get("rack").value(), "r1")
    assert_equal(marks.labels.get("s1").value().get("zone").value(), "a")
    assert_equal(len(marks.labels.get("s8").value()), 0)
    assert_equal(len(marks.excluded), 2)
    assert_true(marks.excluded.contains(pair_key("kbf", "s2")))
    assert_true(marks.excluded.contains(pair_key("kbf", "s9")))
    assert_equal(len(marks.rollouts), 2)
    var plan = marks.rollouts.get("kbf").value().copy()
    assert_true(plan.version.value() == version("2.0"))
    assert_equal(plan.entered, 1)
    assert_true(plan.done.contains("s1"))
    assert_equal(plan.paused.value().by, "op")
    assert_equal(plan.paused.value().reason, "look first")
    assert_true(marks.rollouts.get("idle").value().is_empty())
    assert_equal(len(marks.halted), 1)
    assert_true(marks.halted.contains("kbf"))
    var scope = marks.halt_scopes.get(halt_key(Optional[String](), "kbf")).value().copy()
    assert_false(scope.every)
    assert_equal(len(scope.targets), 1)
    assert_true(scope.targets[0] == version("2.0"))
    assert_true(scope.hosts.contains("s1") and scope.hosts.contains("s4") and scope.hosts.contains("s6"))
    assert_equal(len(scope.hosts), 3)
    var bad = marks.bad.get("kbf").value().copy()
    assert_equal(len(bad), 2)
    assert_true(bad[0] == version("3.0") and bad[1] == version("2.5"))
    assert_equal(len(marks.bad), 1)
    var acked = marks.acked.get("kbf").value().copy()
    assert_equal(len(acked), 2)
    assert_true(acked.contains(pair_key("s3", "1.9")))
    assert_true(acked.contains(pair_key("s5", "2.5")))
    assert_equal(len(marks.in_maintenance), 3)
    assert_true(marks.in_maintenance.contains("host-g"))
    assert_true(marks.in_maintenance.contains("host-i"))
    assert_true(marks.in_maintenance.contains("host-j"))
    assert_equal(len(marks.cordoned_for_repair), 1)
    assert_true(marks.cordoned_for_repair.contains("host-j"))
    assert_false(marks.group_mode)
    assert_equal(len(marks.group_rollouts) + len(marks.group_halted) + len(marks.group_forced), 0)


def _done() -> OrderedSet:
    var done = OrderedSet()
    _ = done.insert(String("d1"))
    return done^


def _force(hosts: List[String]) raises -> ForceRecord:
    return ForceRecord(
        version("2.0"),
        1,
        String("because"),
        String("ana"),
        Digest.parse(String("a") * 64),
        Optional[IndexRecord](),
        0,
        ForceTargets.fleet(),
        False,
        hosts.copy(),
    )


# Proves: the marks of a package in a host group are kept apart, by group and package: where its plan stands (an empty one
# is left out), the package halted in the group with the scope of its halt (an operator's halt holds every host), and the
# hosts its force orders (those that are host ids alone); and a service's own force and halt are the service's.
# Catches: a group's halt read as the service's (every host of the package held), and a force that orders a host id the
# decision could not read.
def test_the_marks_of_a_package_in_a_group_are_kept_apart() raises:
    """The marks of a package in a group are kept apart."""
    var state = OpsState()
    var packages = OrderedMap[GroupMarks]()
    var held = GroupMarks()
    held.rollout = StoreRollout(Optional[Version](version("2.0")), 1, _done(), Optional[StorePause]())
    held.halt = Optional[Halt](Halt(String("d1"), String("disk"), version("2.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR))
    var hosts = List[String]()
    hosts.append("d1")
    hosts.append("not a host!")
    held.force = Optional[ForceRecord](_force(hosts))
    _ = packages.insert(String("web"), held.copy())
    _ = packages.insert(String("web2"), held^)
    _ = packages.insert(String("db"), GroupMarks())
    _ = state.host_groups.groups.insert(String("farm"), packages^)
    var marks = marks_of(state)
    assert_equal(len(marks.group_rollouts), 1)
    assert_equal(len(marks.group_rollouts.get("farm").value()), 2)
    assert_true(marks.group_halted.get("farm").value().contains("web2"))
    assert_true(marks.group_forced.get("farm").value().get("web2").value().contains("d1"))
    assert_true(marks.group_rollouts.get("farm").value().get("web").value().version.value() == version("2.0"))
    assert_false(Bool(marks.group_rollouts.get("farm").value().get("db")))
    assert_true(marks.group_halted.get("farm").value().contains("web"))
    assert_false(marks.group_halted.get("farm").value().contains("db"))
    var scope = marks.halt_scopes.get(halt_key(Optional[String](String("farm")), "web")).value().copy()
    assert_true(scope.every)
    assert_true(scope.holds_every_host(Optional[Version](version("9.0"))))
    var forced = marks.group_forced.get("farm").value().get("web").value().copy()
    assert_equal(len(forced), 1)
    assert_true(forced.contains("d1"))
    assert_equal(len(marks.halted), 0)
    assert_equal(len(marks.forced), 0)
    assert_equal(len(marks.halt_scopes), 2)


# Proves: a halt raised by a hook holds the hosts that reported it, alone, once another version than its reports' is
# desired; an operator's halt holds every host; and no halt is no scope.
# Catches: a halt scope that lists a report's version twice or a host with no name.
def test_the_scope_of_a_halt_lists_each_version_once_and_the_hosts_that_reported() raises:
    """The scope of a halt lists each version once and the hosts that reported."""
    assert_false(Bool(halt_scope_of(Optional[Halt](), List[HaltAck]())))
    var halt = Halt(String(""), String("operator"), version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK)
    var seen = List[HaltAck]()
    seen.append(HaltAck(String("d2"), version("3.0"), Optional[UpdateResult]()))
    seen.append(HaltAck(String("d3"), version("3.0"), Optional[UpdateResult]()))
    var scope = halt_scope_of(Optional[Halt](halt^), seen).value().copy()
    assert_false(scope.every)
    assert_equal(len(scope.targets), 2)
    assert_equal(len(scope.hosts), 2)
    assert_true(scope.holds(Optional[Version](version("3.0")), "d9"))
    assert_false(scope.holds(Optional[Version](version("4.0")), "d9"))
    assert_true(scope.holds(Optional[Version](version("4.0")), "d2"))


# Proves: a host is in its turn at the steps from staging to not back (but not waiting, done, deferred, not reached or
# skipped), and a repair run cordons a host from the order of its turn on, until the run is cancelled.
# Catches: a host cordoned while its turn still waits (it may need an update first), and a cancelled run that still cordons.
def test_a_repair_run_cordons_a_host_from_its_turn_on() raises:
    """A repair run cordons a host from its turn on."""
    var steps = Step.all()
    var in_turn = 0
    for i in range(len(steps)):
        if step_in_turn(steps[i]):
            in_turn += 1
    assert_equal(in_turn, 8)
    assert_false(step_in_turn(Step.WAITING))
    assert_false(step_in_turn(Step.DONE))
    assert_true(step_in_turn(Step.NOT_BACK))
    var runs = sample_runs()
    assert_false(run_is_repair(runs[0]))
    assert_true(run_is_repair(runs[3]))
    assert_true(run_cordons_for_repair(runs[3], "host-j"))
    assert_false(run_cordons_for_repair(runs[3], "host-a"))
    assert_false(run_cordons_for_repair(runs[2], "host-i"), "a run that is not a repair cordons nothing")
    var waiting = runs[3].copy()
    waiting.hosts[0].step = Step.WAITING
    assert_false(run_cordons_for_repair(waiting, "host-j"))
    var cancelled = runs[3].copy()
    cancelled.cancelled_unix = Optional[UInt64](1_900_000_500)
    assert_false(run_cordons_for_repair(cancelled, "host-j"))


# Proves: a held host that runs a version marked bad is on a bad version and the version is named; a host not held, one that
# runs another version, and a host the service has no word of are not.
# Catches: an alert for a host nothing holds, and one raised for a version that is not marked bad.
def test_a_held_host_on_a_bad_version_is_named() raises:
    """A held host on a bad version is named."""
    var state = FleetState(0, QUIET_START)
    state.record_in("kbf", id("s3"), role("daemon"), beat("3.0"), 1)
    state.record_in("kbf", id("s4"), role("daemon"), beat("3.0"), 1)
    state.record_in("kbf", id("s5"), role("daemon"), beat("1.0"), 1)
    var ops = rich_ops()
    state.fleet.set_marks(marks_of(ops))
    var named = bad_version(state.fleet, ops, "kbf", id("s3"))
    assert_true(named.value() == version("3.0"))
    assert_true(on_bad_version(state.fleet, ops, "kbf", id("s3")))
    assert_true(on_bad_version(state.fleet, ops, "kbf", id("s4")), "the fleet hold covers every host: s4 is held too")
    assert_false(on_bad_version(state.fleet, ops, "kbf", id("s5")))
    assert_false(on_bad_version(state.fleet, ops, "kbf", id("s9")))
    assert_false(on_bad_version(state.fleet, ops, "other", id("s3")))
    ops.holds = List[HoldMark]()
    state.fleet.set_marks(marks_of(ops))
    assert_false(on_bad_version(state.fleet, ops, "kbf", id("s3")), "no hold: nothing is held on a bad version")


# Proves: the desired state of a service as the decision reads it keeps the version, both limits (a role at a time) and the
# package digest of the store's, and the digest of the release index when the store has one instead.
# Catches: a limit lost on the way (the update plan would take every host at once), and a digest of the wrong field.
def test_the_desired_state_keeps_its_version_limits_and_digest() raises:
    """The desired state keeps its version, limits and digest."""
    var up = StoreLimits()
    up.set("daemon", 1)
    up.set("storage", 2)
    var most = StoreLimits.max_updating_default()
    var held = StoreDesired(version("2.0"), most^, up^, Optional[Digest](Digest.parse(String("b") * 64)), Optional[IndexRecord]())
    var desired = desired_of(held)
    assert_true(desired.version == version("2.0"))
    assert_equal(desired.min_up.min_up_of("daemon"), 1)
    assert_equal(desired.min_up.min_up_of("storage"), 2)
    assert_equal(desired.max_updating.max_updating_of("storage"), Int(StoreLimits.max_updating_default().max_updating_of("storage")))
    assert_equal(String(desired.release_digest.value().as_str()), String("b") * 64)
    assert_false(Bool(desired.release_index))


# Proves: a service's own force orders the hosts that are host ids alone, a minimum version of a host and a hold of a role
# reach the fleet's marks, and a host of a run that is no host id is no host in maintenance.
# Catches: a force that orders an id the decision cannot read, a minimum version of a host that is lost on the way, a role
# hold read as a hold of a host, and a run that makes a host out of text.
def test_a_force_a_host_minimum_and_a_role_hold_reach_the_marks() raises:
    """A force, a host minimum and a role hold reach the marks."""
    var state = OpsState()
    var served = ServiceOps()
    var hosts = List[String]()
    hosts.append("d1")
    hosts.append("not a host!")
    served.force = Optional[ForceRecord](_force(hosts))
    _ = state.services.insert(String("web"), served^)
    var wanted = StoreAssignments()
    _ = wanted.host_min_versions.insert(String("d1"), version("2.0"))
    _ = state.assignments.insert(String("web"), wanted^)
    state.holds.append(StoreHoldMark(String("web"), StoreHoldScope.role("daemon"), String("why"), String("ana"), 3))
    var runs = sample_runs()
    var repair = runs[3].copy()
    repair.hosts.append(RunHost(String("not a host!"), Step.HALTED, 5))
    state.maintenance_runs.append(repair^)
    var marks = marks_of(state)
    assert_equal(len(marks.forced.get("web").value()), 1)
    assert_true(marks.forced.get("web").value().contains("d1"))
    assert_true(marks.assignments.get("web").value().host_min_versions.get("d1").value() == version("2.0"))
    assert_true(marks.holds[0].scope == HoldScope.role("daemon"))
    assert_true(marks.in_maintenance.contains("host-j"))
    assert_false(marks.in_maintenance.contains("not a host!"))
    assert_equal(len(marks.in_maintenance), 1)


# Proves: the desired state keeps the digest of the release index when the store has an index record and no package digest.
# Catches: an index digest lost on the way.
def test_the_desired_state_keeps_the_digest_of_the_release_index() raises:
    """The desired state keeps the digest of the release index."""
    var held = StoreDesired(
        version("2.0"),
        StoreLimits.max_updating_default(),
        StoreLimits(),
        Optional[Digest](),
        Optional[IndexRecord](IndexRecord(Digest.parse(String("c") * 64))),
    )
    var desired = desired_of(held)
    assert_false(Bool(desired.release_digest))
    assert_equal(desired.release_index.value(), String("c") * 64)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
