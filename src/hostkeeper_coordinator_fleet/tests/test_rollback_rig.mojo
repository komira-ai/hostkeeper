# =============================================================================
# test_rollback_rig.mojo -- the last good version, the bad ones and the automatic rollback, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of the effects tests of crates/hostkeeper-coordinator/src/rollback_tests.rs, the twelve tests over a coordinator
# (the pure rules of `plan` are test_rollback.mojo's): release_failures_past_the_threshold_roll_desired_back_and_mark_the_version_bad,
# a_crash_between_the_two_writes_is_completed_by_the_next_beat, a_restart_after_the_mark_and_before_the_desired_write_finishes_the_rollback,
# a_marked_version_is_held_in_the_status_and_ordered_to_nobody, a_manual_service_stays_blocked_on_the_failed_version,
# an_automatic_service_with_no_last_good_stays_blocked, a_standing_halt_stops_the_rollback, last_good_and_bad_survive_a_restart,
# min_version_clears_last_good_on_the_coordinator, a_last_good_that_cannot_be_written_is_not_recorded,
# a_mark_that_cannot_be_written_stays_raised_and_the_rollback_waits and a_manual_service_records_nothing_and_creates_no_ops_file.
#
# Differences from the Rust: the files of the Rust rig are the fake backend's committed state (`persisted`, `persisted_wanted`);
# the desired write that fails in a_crash_between_the_two_writes_is the fake refusing the commits that carry a desired state
# (`refuse_desired`), and the ops store that cannot be written the fake refusing those that carry an ops state (`refuse_ops`);
# the status the Rust reads is the convergence of the service (`convergence_of_def`) and the gate's reason (`why_of`); a manual
# service that has nothing recorded is a service with no marks in the ops state and no ops commit but the audit line of the set.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import ServiceReply, Version

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.halts import Halt

from hostkeeper_decide.decide_types import Gate, Why
from hostkeeper_decide.testing import LEGACY, beat, version

from hostkeeper_coordinator_fleet.converge_types import State
from hostkeeper_coordinator_fleet.core_read import convergence_of_def
from hostkeeper_coordinator_fleet.testing import Rig, heartbeat_native_typed, who
from hostkeeper_coordinator_fleet.testing_calls import (
    Say,
    definition_rig,
    entries,
    hosts,
    marks_of,
    persisted,
    persisted_wanted,
    restart_with,
    round,
    seed_marks,
    set_plain,
    tainted_halt,
    two_failed,
    wanted,
    why_of,
)
from hostkeeper_coordinator_fleet.testing_rollback import AUTO, failure, good, release

comptime ONE: StaticString = '{"version":"1.0","min_up":{"storage":0,"frontend":0}}'
comptime TWO: StaticString = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'


def _all_nothing(replies: List[ServiceReply]) -> Bool:
    for i in range(len(replies)):
        if replies[i] != ServiceReply.nothing():
            return False
    return True


def _is_bad(rig: Rig, text: String) -> Bool:
    var bad = marks_of(rig).bad.copy()
    return len(bad) == 1 and bad[0].as_str() == text


def _state_of(mut rig: Rig) raises -> State:
    var def_ = rig.core.services.get(String(LEGACY)).value().copy()
    return convergence_of_def(rig.core, rig.seams, def_).state


def _failed_hosts(count: Int) raises -> List[Say]:
    var out = List[Say]()
    var kinds = release()
    for i in range(count):
        out.append(Say(hosts()[i], failure(kinds[0], kinds[1], "2.0")))
    return out^


# Proves: two hosts of six that fail a release after the commit roll the desired state back to the last good version, mark the
# failed version bad, both are committed, and the audit says who did it; one failed host alone does nothing.
# Catches: a rollback that is not written, one made on a single failure, one that marks twice, or one the audit does not name
# the coordinator for.
def test_release_failures_past_the_threshold_roll_desired_back_and_mark_the_version_bad() raises:
    """Release failures past the threshold roll desired back and mark the version bad."""
    var rig = definition_rig(String(AUTO), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    assert_equal(marks_of(rig).last_good.value().as_str(), "1.0")

    set_plain(rig, String(LEGACY), String("2.0"))
    _ = round(rig, 2_015, _failed_hosts(1))
    assert_equal(wanted(rig).as_str(), "2.0")  # one failed host
    assert_equal(len(marks_of(rig).bad), 0)

    _ = round(rig, 2_030, two_failed())
    assert_equal(wanted(rig).as_str(), "1.0")
    assert_true(_is_bad(rig, String("2.0")))
    assert_equal(len(persisted(rig).bad), 1)
    assert_equal(persisted(rig).bad[0].as_str(), "2.0")
    assert_equal(persisted(rig).last_good.value().as_str(), "1.0")
    assert_equal(persisted_wanted(rig).as_str(), "1.0")

    var marked = entries(rig, String("mark_bad"))
    assert_equal(len(marked), 1)
    assert_equal(marked[0].by, "coordinator")
    assert_equal(marked[0].service.value(), String(LEGACY))

    # The failures stay in the hosts' last updates; they are for a version no longer wanted.
    _ = round(rig, 2_045, two_failed())
    assert_equal(wanted(rig).as_str(), "1.0")
    assert_true(_is_bad(rig, String("2.0")))  # marked once


# Proves: the mark is written first and a failed desired write leaves the version marked and wanted: nobody is ordered it, and
# the next heartbeat, once the write works, finishes the rollback.
# Catches: a rollback that is lost when its second write fails, or a version ordered between the two writes.
def test_a_crash_between_the_two_writes_is_completed_by_the_next_beat() raises:
    """A crash between the two writes is completed by the next beat."""
    var rig = definition_rig(String(AUTO), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    set_plain(rig, String(LEGACY), String("2.0"))
    rig.fake.refuse_desired(store_failure())

    var replies = round(rig, 2_030, two_failed())
    assert_true(_is_bad(rig, String("2.0")))
    assert_equal(persisted(rig).bad[0].as_str(), "2.0")
    assert_equal(wanted(rig).as_str(), "2.0")  # the desired write failed
    assert_true(_all_nothing(replies))  # a bad version is ordered to nobody

    rig.fake.heal()
    _ = round(rig, 2_045, two_failed())
    assert_equal(wanted(rig).as_str(), "1.0")
    assert_true(_is_bad(rig, String("2.0")))


# Proves: the same crash, as a restart finds it: the store says 2.0 is bad and the desired state still wants it, so the first
# beat past the quiet start finishes the rollback.
# Catches: a mark found at start that is never acted on.
def test_a_restart_after_the_mark_and_before_the_desired_write_finishes_the_rollback() raises:
    """A restart after the mark and before the desired write finishes the rollback."""
    var rig = definition_rig(String(AUTO), String(TWO))
    var marks = marks_of(rig)
    marks.last_good = Optional[Version](version("1.0"))
    marks.bad.append(version("2.0"))
    seed_marks(rig, String(LEGACY), marks^)
    restart_with(rig, String(AUTO))
    _ = round(rig, 2_100, List[Say]())
    assert_equal(wanted(rig).as_str(), "1.0")


# Proves: a version marked bad, with desired naming it, is ordered to nobody and held at `bad`; the same hosts without the mark
# are told to update; a manual service keeps the version wanted.
# Catches: a bad version ordered because the desired state names it.
def test_a_marked_version_is_held_in_the_status_and_ordered_to_nobody() raises:
    """A marked version is held in the status and ordered to nobody."""
    var rig = definition_rig(String(""), String(TWO))
    var before = round(rig, 2_000, List[Say]())
    assert_true(before[0] == ServiceReply.update(Optional[String](), version("2.0")))

    var marks = marks_of(rig)
    marks.bad.append(version("2.0"))
    seed_marks(rig, String(LEGACY), marks^)
    restart_with(rig, String(""))
    var after = round(rig, 2_100, List[Say]())
    assert_true(_all_nothing(after))
    var why = why_of(rig, String(LEGACY), String("d1"))
    assert_true(Bool(why))
    assert_true(why.value() == Why.gate(Gate.BAD))
    assert_equal(wanted(rig).as_str(), "2.0")  # a manual service keeps it


# Proves: a manual service whose hosts fail stays on the failed version, blocked, and nothing is marked.
# Catches: a manual service rolled back by the coordinator.
def test_a_manual_service_stays_blocked_on_the_failed_version() raises:
    """A manual service stays blocked on the failed version."""
    var rig = definition_rig(String(""), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    set_plain(rig, String(LEGACY), String("2.0"))
    _ = round(rig, 2_030, _failed_hosts(6))
    assert_equal(wanted(rig).as_str(), "2.0")
    assert_true(_state_of(rig) == State.BLOCKED)
    assert_equal(len(marks_of(rig).bad), 0)


# Proves: an automatic service that has never converged has no last good version: it is blocked, not rolled back.
# Catches: a rollback to a version nothing ever recorded as good.
def test_an_automatic_service_with_no_last_good_stays_blocked() raises:
    """An automatic service with no last good stays blocked."""
    var rig = definition_rig(String(AUTO), String(TWO))
    _ = round(rig, 2_000, List[Say]())
    _ = round(rig, 2_015, two_failed())
    assert_equal(wanted(rig).as_str(), "2.0")
    assert_true(_state_of(rig) == State.BLOCKED)
    assert_equal(len(marks_of(rig).bad), 0)
    assert_false(Bool(marks_of(rig).last_good))


# Proves: a standing halt stops the rollback: the failures do not move the desired state.
# Catches: a rollback made under a halt.
def test_a_standing_halt_stops_the_rollback() raises:
    """A standing halt stops the rollback."""
    var rig = definition_rig(String(AUTO), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    set_plain(rig, String(LEGACY), String("2.0"))
    var marks = marks_of(rig)
    marks.halt = Optional[Halt](tainted_halt(String("d1"), String("2.0")))
    seed_marks(rig, String(LEGACY), marks^)
    restart_with(rig, String(AUTO))
    _ = round(rig, 2_100, List[Say]())
    _ = round(rig, 2_115, two_failed())
    assert_equal(wanted(rig).as_str(), "2.0")
    assert_equal(len(marks_of(rig).bad), 0)


# Proves: the last good version is recorded on the heartbeats that find the farm converged and baked, and both marks of a
# rollback, with the desired state, are what a restart finds.
# Catches: marks kept in memory only, so that a restart forgets the last good version or the bad one.
def test_last_good_and_bad_survive_a_restart() raises:
    """The last good and the bad version survive a restart."""
    var rig = definition_rig(String(AUTO), String(ONE))
    assert_false(Bool(marks_of(rig).last_good))  # nothing has beaten yet
    _ = round(rig, 2_000, List[Say]())
    assert_equal(persisted(rig).last_good.value().as_str(), "1.0")
    set_plain(rig, String(LEGACY), String("2.0"))
    _ = round(rig, 2_030, two_failed())
    assert_equal(wanted(rig).as_str(), "1.0")

    restart_with(rig, String(AUTO))
    _ = round(rig, 2_100, List[Say]())
    var after = marks_of(rig)
    assert_equal(after.last_good.value().as_str(), "1.0")
    assert_true(_is_bad(rig, String("2.0")))
    assert_equal(wanted(rig).as_str(), "1.0")


# Proves: a desired state set to `min_version` forgets the last good version, in the store too, and a failure at it is not
# rolled back. The last good version is recorded before the floor is defined: CI cannot set a version below it.
# Catches: a rollback to a version below the floor, or a last good version the floor left standing.
def test_min_version_clears_last_good_on_the_coordinator() raises:
    """A `min_version` clears the last good version on the coordinator."""
    var extra = String(AUTO, '\nmin_version = "2.0"')
    var rig = definition_rig(String(AUTO), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    assert_equal(marks_of(rig).last_good.value().as_str(), "1.0")
    restart_with(rig, extra)
    set_plain(rig, String(LEGACY), String("2.0"))
    _ = round(rig, 2_045, List[Say]())
    assert_false(Bool(marks_of(rig).last_good))
    assert_false(Bool(persisted(rig).last_good))
    _ = round(rig, 2_060, two_failed())
    assert_equal(wanted(rig).as_str(), "2.0")
    assert_equal(len(marks_of(rig).bad), 0)


# Proves: a last good version that cannot be written is not recorded, and the heartbeats are answered all the same.
# Catches: a last good version recorded in memory that the store never held, or a heartbeat refused for a failed write.
def test_a_last_good_that_cannot_be_written_is_not_recorded() raises:
    """A last good that cannot be written is not recorded."""
    var rig = definition_rig(String(AUTO), String(ONE))
    rig.fake.refuse_ops(store_failure())
    var replies = round(rig, 2_000, List[Say]())
    assert_true(_all_nothing(replies))
    assert_false(Bool(marks_of(rig).last_good))


# Proves: a mark that cannot be written stays raised in memory, so the version is not ordered, and the desired state is left for
# the next beat: the rollback is not made on the beat whose write failed.
# Catches: a bad version that is forgotten because its write failed, or a rollback made on the same beat.
def test_a_mark_that_cannot_be_written_stays_raised_and_the_rollback_waits() raises:
    """A mark that cannot be written stays raised and the rollback waits."""
    var rig = definition_rig(String(AUTO), String(ONE), 1_000)
    set_plain(rig, String(LEGACY), String("2.0"))
    seed_marks(rig, String(LEGACY), good())
    rig.restart()
    rig.fake.refuse_ops(store_failure())
    _ = round(rig, 2_000, List[Say]())
    var kinds = release()
    rig.at(2_015)
    _ = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), failure(kinds[0], kinds[1], "2.0"))
    _ = heartbeat_native_typed(rig, who(String("d2"), String("daemon")), failure(kinds[0], kinds[1], "2.0"))
    assert_true(_is_bad(rig, String("2.0")))  # raised in memory
    assert_equal(wanted(rig).as_str(), "2.0")  # not rolled back on that beat
    var third = heartbeat_native_typed(rig, who(String("d3"), String("daemon")), beat("1.0")).answer.reply.copy()
    assert_true(third == ServiceReply.nothing())
    assert_equal(wanted(rig).as_str(), "1.0")  # the next beat finishes it


# Proves: a manual service uses none of the rollback: nothing is recorded for it, so a farm that never asks for a rollback keeps
# its state as it was (no marks of the service). Its plan, whose hosts all run the desired version, has no host left to order.
# Catches: marks written for a service that never rolls back.
def test_a_manual_service_records_nothing_and_creates_no_ops_file() raises:
    """A manual service records nothing and creates no marks."""
    var rig = definition_rig(String(""), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    assert_equal(len(rig.core.ops.state().services), 0)
    assert_equal(len(rig.fake.ops().services), 0)
    assert_equal(len(entries(rig, String("mark_bad"))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
