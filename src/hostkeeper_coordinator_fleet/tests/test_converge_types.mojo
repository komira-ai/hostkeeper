# =============================================================================
# test_converge_types.mojo -- what a convergence answer holds.
# =============================================================================
#
# New behaviour tests of the types of crates/hostkeeper-coordinator/src/converge.rs (`State`, `RoleCounts`, `HaltNote`,
# `PickCounts`, `Convergence::halted`) and of `HostCounts` of membership.rs, which the Rust crate tests through the
# convergence's answer (converge_tests.rs), which the groups package's convergence_proto.mojo carries to the status (H11).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import UpdateResult

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.converge_types import (
    Convergence,
    HaltNote,
    HostCounts,
    PickCounts,
    RoleCounts,
    State,
)


# Proves: each state is written as the answer writes it, and no two are equal.
# Catches: a state written with another's word, which CI waits on.
def test_a_state_is_written_as_the_answer_writes_it() raises:
    """A state is written as the answer writes it."""
    assert_equal(String(State.CONVERGED), "converged")
    assert_equal(String(State.BLOCKED), "blocked")
    assert_equal(String(State.HALTED), "halted")
    assert_equal(String(State.IN_PROGRESS), "in_progress")
    assert_true(State.CONVERGED != State.BLOCKED)
    assert_true(State.HALTED == State.HALTED)


def _halt() raises -> Halt:
    return Halt(String("d1"), String("disk"), version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK)


# Proves: a halt is noted with its host, its check and its version, and a convergence a halt stops is `halted` and names it,
# whatever it said before; the counts and the commit it held stay.
# Catches: a halted answer that loses its role counts, or one that names no halt.
def test_a_convergence_a_halt_stops_is_halted_and_names_the_halt() raises:
    """A convergence a halt stops is halted and names the halt."""
    var note = HaltNote.of(_halt())
    assert_equal(note.node_id, "d1")
    assert_equal(note.check, "disk")
    assert_true(note.target == version("2.0"))
    var answer = Convergence(False, State.IN_PROGRESS, String("0123456789ab"))
    answer.roles.append(RoleCounts(String("daemon"), 3, 1, 0, 0))
    var halted = answer^.halted(_halt())
    assert_true(halted.state == State.HALTED)
    assert_true(Bool(halted.halt))
    assert_true(halted.halt.value() == note)
    assert_equal(len(halted.roles), 1)
    assert_equal(halted.commit, "0123456789ab")
    assert_false(halted.quiet)
    assert_false(Bool(halted.desired))


# Proves: counts compare by every field, and the empty counts of hosts and of picks are all zero.
# Catches: a count left out of the comparison, so that an answer that differs compares equal.
def test_counts_compare_by_every_field() raises:
    """Counts compare by every field."""
    assert_true(RoleCounts(String("daemon"), 1, 2, 3, 4) == RoleCounts(String("daemon"), 1, 2, 3, 4))
    assert_true(RoleCounts(String("daemon"), 1, 2, 3, 4) != RoleCounts(String("daemon"), 1, 2, 3, 5))
    assert_true(RoleCounts(String("daemon"), 1, 2, 3, 4) != RoleCounts(String("mac"), 1, 2, 3, 4))
    assert_true(HostCounts.none() == HostCounts(0, 0, 0, 0, 0))
    assert_true(HostCounts.none() != HostCounts(0, 0, 0, 0, 1))
    var picks = PickCounts()
    assert_equal(picks.picked + picks.no_target + picks.no_build_for_host + picks.installer_dropped, 0)
    var other = PickCounts()
    other.dropped.append("d1")
    assert_true(picks != other)
    assert_equal(String(HostCounts(1, 2, 3, 4, 5)), "1 missing, 2 absent, 3 excluded, 4 unmanaged, 5 deferred")


# Proves: a role's counts are written as the answer writes them: the role, then the hosts at the desired version, updating, failed and
# down.
# Catches: a count written under another's name.
def test_a_role_count_is_written_as_the_answer_writes_it() raises:
    """A role count is written as the answer writes it."""
    assert_equal(
        String(RoleCounts(String("daemon"), 1, 2, 3, 4)), "daemon: 1 at desired, 2 updating, 3 failed, 4 down"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
