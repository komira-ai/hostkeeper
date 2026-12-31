# =============================================================================
# test_halt_race_rig.mojo -- a halt, a halt report and the answer's generations, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/halt_race_tests.rs that runs on a rig: a_report_that_finds_another_hosts_halt_raised_under_it_is_kept_for_the_clear,
# only_the_defined_services_generations_are_told_and_the_answer_reads and an_acknowledgement_another_writer_ended_first_is_not_ended_again.
# Each race is made to happen with `interleave` of the ops store, which puts another writer's state in at the start of the next
# change.
#
# Not ported:
#   - a_halt_is_raised_only_under_the_lock_every_order_is_decided_under: it reads whether the fleet's lock is held from inside the
#     store's writer, a probe the fake backend has no seat for; the halt is raised with the state taken out of its cell and the
#     lock held (heartbeat.mojo `reply_to`), which test_heartbeat.mojo's tests of the decision exercise.
#   - a_clear_clears_the_halt_standing_when_it_is_written_not_one_read_before and
#     a_clear_that_finds_the_halt_cleared_under_it_is_refused_and_counts_nothing: the race is inside the operator's `clear_halt` call
#     (operate.rs), which is the groups package's operate.mojo; its test_halt_race_clears.mojo ports both. `clear_halt_as_operator`
#     of testing_calls makes the change the call does, for the tests here that need a clear to have happened.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Answer, Heartbeat, ORDER_FEATURE, Outcome, Phase, Token, UpdateResult
from hostkeeper_wire.answer import HaltGenerations
from hostkeeper_wire.wire_report import MAX_SERVICES

from hostkeeper_coordinator_store._json import parse_document, write_text

from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps

from hostkeeper_decide.testing import LEGACY, beat, version, with_kbf

from hostkeeper_coordinator_fleet.features import FEATURES
from hostkeeper_coordinator_fleet.testing import Rig, heartbeat_native_typed, kbf_rig, who
from hostkeeper_coordinator_fleet.testing_calls import clear_halt_as_operator, entries, seed_marks


def _halted_update(check: String) raises -> UpdateResult:
    """The update to 2.0 that a node's hook halted, for the reason `check`."""
    var out = UpdateResult(version("2.0"), Outcome.FAILED)
    out.phase = Optional[Phase](Phase.HALT)
    out.reason = Token.parse(check)
    return out^


def _halting() raises -> Heartbeat:
    """The heartbeat of a storage host at 1.0 whose update to 2.0 halted."""
    var out = beat("1.0")
    out.last_update = Optional[UpdateResult](_halted_update(String("disk_tainted")))
    return out^


def _halt_of(node: String) raises -> Halt:
    """The halt `node` raised with `_halting`."""
    return Halt(
        node.copy(),
        String("disk_tainted"),
        version("2.0"),
        Optional[UpdateResult](_halted_update(String("disk_tainted"))),
        HaltOrigin.HOOK,
    )


def _marks_of_kbf(rig: Rig) -> ServiceOps:
    return rig.core.ops.marks(String(LEGACY))


def _interleave_halt_of(rig: Rig, node: String) raises:
    """Another writer raises the halt of `node` of kbf under the next change."""
    var rival = rig.core.ops.state()
    var marks = rival.marks_in(Optional[GroupName](), String(LEGACY))
    marks.halt = Optional[Halt](_halt_of(node))
    rival.put_marks_in(Optional[GroupName](), String(LEGACY), marks^)
    rig.core.ops.interleave(rival^)


# Proves: a halt report decided on a state another host's halt was raised under is kept for the clear. Two hosts report their
# first halt at once; both read no halt standing, the first raises its own, and the second, still taking itself for the first,
# is not dropped but kept beside the halt. The clear then acknowledges both hosts, and neither host's next report halts the
# service again though the operator cleared it.
# Catches: a halt report decided on a state read before another host's halt was raised: the second host's report dropped instead
# of kept for the clear, so that its next report halts the service again.
def test_a_report_that_finds_another_hosts_halt_raised_under_it_is_kept_for_the_clear() raises:
    """A report that finds another host's halt raised under it is kept for the clear."""
    var rig = kbf_rig()
    _interleave_halt_of(rig, String("s1"))
    _ = heartbeat_native_typed(rig, who(String("s2"), String("storage")), _halting())
    var marks = _marks_of_kbf(rig)
    assert_equal(marks.halt.value().node_id, "s1")
    assert_equal(len(marks.halt_seen), 1)
    assert_true(marks.halt_seen[0] == HaltAck.of_halt(_halt_of(String("s2"))))
    _ = clear_halt_as_operator(rig, String(LEGACY), String("disk replaced"))
    _ = heartbeat_native_typed(rig, who(String("s1"), String("storage")), _halting())
    _ = heartbeat_native_typed(rig, who(String("s2"), String("storage")), _halting())
    assert_false(Bool(_marks_of_kbf(rig).halt))  # a cleared report halted again


# Proves: the generations of the defined services alone are told, and the answer reads: a service that is no longer defined keeps
# its generation in the store, and an agent refuses an answer with more generations than a rollout file holds (the whole
# answer, its order with it), so a farm whose services came and went would stop every agent that announced `halt-v1`.
# Catches: the generations of every service the ops state ever counted being told.
def test_only_the_defined_services_generations_are_told_and_the_answer_reads() raises:
    """Only the defined services' generations are told and the answer reads."""
    var rig = kbf_rig()
    var gone = ServiceOps()
    gone.halt_generation = 5
    for n in range(MAX_SERVICES + 2):
        seed_marks(rig, String("gone-", n), gone.copy())
    var kbf = ServiceOps()
    kbf.halt_generation = 1
    seed_marks(rig, String(LEGACY), kbf^)
    var other = ServiceOps()
    other.halt_generation = 3
    seed_marks(rig, String("other"), other^)
    rig.services = with_kbf(String('[[service]]\nname = "other"\nroles = ["daemon"]\n'))
    rig.restart()
    var announce = beat("1.0")
    var all = FEATURES()
    for i in range(len(all)):
        if all[i] != String(ORDER_FEATURE):
            announce.agent_features.append(all[i].copy())
    var answer = heartbeat_native_typed(rig, who(String("s1"), String("storage")), announce^).answer.copy()
    var told = HaltGenerations()
    told.insert(String(LEGACY), 1)
    told.insert(String("other"), 3)
    assert_true(answer.halts == told)
    var read = Answer.from_json(parse_document(write_text(answer.to_json())))
    assert_true(read.halts == told)  # an agent reads the answer
    assert_equal(rig.core.ops.state().halt_generation_in(Optional[GroupName](), String("gone-0")), 5)


# Proves: the end of an acknowledgement is decided on the state it changes: the host reports something else, and while its change
# waits the acknowledgement is gone already; nothing is ended twice: no `halt_ack_ended` is audited for it.
# Catches: the end of an acknowledgement decided on a read made before another writer ended it.
def test_an_acknowledgement_another_writer_ended_first_is_not_ended_again() raises:
    """An acknowledgement another writer ended first is not ended again."""
    var rig = kbf_rig()
    _ = heartbeat_native_typed(rig, who(String("s1"), String("storage")), _halting())
    _ = clear_halt_as_operator(rig, String(LEGACY), String("disk replaced"))
    var acked = _marks_of_kbf(rig).halt_acked.copy()
    assert_equal(len(acked), 1)
    assert_true(acked[0] == HaltAck.of_halt(_halt_of(String("s1"))))
    var rival = rig.core.ops.state()
    var marks = rival.marks_in(Optional[GroupName](), String(LEGACY))
    marks.halt_acked = List[HaltAck]()
    rival.put_marks_in(Optional[GroupName](), String(LEGACY), marks^)
    rig.core.ops.interleave(rival^)
    _ = heartbeat_native_typed(rig, who(String("s1"), String("storage")), beat("1.0"))
    assert_equal(len(_marks_of_kbf(rig).halt_acked), 0)
    assert_equal(len(entries(rig, String("halt_ack_ended"))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
