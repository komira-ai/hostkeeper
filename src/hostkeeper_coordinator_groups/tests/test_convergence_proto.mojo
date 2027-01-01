# =============================================================================
# test_convergence_proto.mojo -- a convergence as `hostkeeper.operator.v1` says it.
# =============================================================================
#
# Ports no Rust test by name: the mapping of `convergence` of crates/hostkeeper-coordinator/src/grpc/report.rs is covered there
# through the gRPC adapter (H11); these tests state the mapping field by field for the function this package carries.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import ConvergenceState
from hostkeeper_wire import Version

from hostkeeper_coordinator_fleet.converge_types import Convergence, HaltNote, HostCounts, PickCounts, RoleCounts, State

from hostkeeper_coordinator_groups.convergence_proto import (
    convergence_proto,
    convergence_state,
    count,
    halt_note,
    host_counts,
    role_counts,
)


# Proves: a count is the number itself, zero for a negative one and the largest `uint32` for one past it.
# Catches: a count that wraps around, which a fleet of 2^32 hosts would show as a few.
def test_a_count_is_clamped_to_the_range_of_a_uint32() raises:
    assert_equal(count(7), 7)
    assert_equal(count(-3), 0)
    assert_equal(count(4294967295), 4294967295)
    assert_equal(count(4294967296), 4294967295)


# Proves: each state is named as the proto names it, and any other is in progress.
# Catches: two states answered as one.
def test_each_state_is_named_as_the_proto_names_it() raises:
    assert_equal(convergence_state(State.CONVERGED).value, ConvergenceState.CONVERGENCE_STATE_CONVERGED)
    assert_equal(convergence_state(State.BLOCKED).value, ConvergenceState.CONVERGENCE_STATE_BLOCKED)
    assert_equal(convergence_state(State.HALTED).value, ConvergenceState.CONVERGENCE_STATE_HALTED)
    assert_equal(convergence_state(State.IN_PROGRESS).value, ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS)


# Proves: the counts of a role are copied field by field, and `pinned`, which has no source, is zero.
# Catches: two counts swapped, or a pinned count made up.
def test_the_counts_of_a_role_are_copied_and_pinned_is_zero() raises:
    var counted = role_counts(RoleCounts(String("daemon"), 5, 4, 3, 2))
    assert_equal(counted.role, "daemon")
    assert_equal(counted.at_desired, 5)
    assert_equal(counted.updating, 4)
    assert_equal(counted.failed, 3)
    assert_equal(counted.down, 2)
    assert_equal(counted.pinned, 0)


# Proves: no host counts and no picks answer none; either one alone answers the counts of both, the missing one as zeros.
# Catches: a convergence that shows zeros as if counted, or drops the counts when only the picks are held.
def test_host_counts_are_none_without_either_source_and_zero_for_the_missing_one() raises:
    assert_false(Bool(host_counts(Optional[HostCounts](), Optional[PickCounts]())))
    var counted = Optional[HostCounts](HostCounts(1, 2, 3, 4, 5))
    var only_hosts = host_counts(counted, Optional[PickCounts]()).value().copy()
    assert_equal(only_hosts.missing, 1)
    assert_equal(only_hosts.absent, 2)
    assert_equal(only_hosts.excluded, 3)
    assert_equal(only_hosts.unmanaged, 4)
    assert_equal(only_hosts.deferred, 5)
    assert_equal(only_hosts.picked, 0)
    var picks = PickCounts()
    picks.picked = 6
    picks.no_target = 7
    picks.no_build_for_host = 8
    picks.installer_dropped = 9
    var only_picks = host_counts(Optional[HostCounts](), Optional[PickCounts](picks^)).value().copy()
    assert_equal(only_picks.missing, 0)
    assert_equal(only_picks.deferred, 0)
    assert_equal(only_picks.picked, 6)
    assert_equal(only_picks.no_target, 7)
    assert_equal(only_picks.no_build_for_host, 8)
    assert_equal(only_picks.installer_dropped, 9)


# Proves: a halt is named by its host, check and version, with no report and no force command.
# Catches: a halt that carries a report the convergence does not keep.
def test_a_halt_names_the_host_the_check_and_the_version_only() raises:
    var noted = halt_note(HaltNote(String("d1"), String("health"), Version.parse("2.0")))
    assert_equal(noted.node_id, "d1")
    assert_equal(noted.check, "health")
    assert_equal(noted.target, "2.0")
    assert_false(Bool(noted.report))
    assert_equal(noted.force_command, "")


# Proves: a convergence is mapped whole: the desired version, quiet, state, roles in order, the halt, the counts, the commit, the
# dropped installers and the hosts in repair; it names no write record and no force.
# Catches: a field dropped or taken from another, or a record made up.
def test_a_convergence_is_mapped_field_by_field() raises:
    var found = Convergence(True, State.HALTED, String("abc123"))
    found.desired = Optional[Version](Version.parse("2.0"))
    found.roles.append(RoleCounts(String("daemon"), 1, 2, 3, 4))
    found.roles.append(RoleCounts(String("storage"), 5, 6, 7, 8))
    found.halt = Optional[HaltNote](HaltNote(String("d1"), String("health"), Version.parse("2.0")))
    found.hosts = Optional[HostCounts](HostCounts(1, 0, 0, 0, 0))
    var picks = PickCounts()
    picks.picked = 2
    picks.dropped.append(String("flatpak"))
    found.picks = Optional[PickCounts](picks^)
    found.in_repair.append(String("d3"))
    var proto = convergence_proto(found)
    assert_equal(proto.desired.value(), "2.0")
    assert_true(proto.quiet)
    assert_equal(proto.state.value, ConvergenceState.CONVERGENCE_STATE_HALTED)
    assert_equal(len(proto.roles), 2)
    assert_equal(proto.roles[0].role, "daemon")
    assert_equal(proto.roles[1].down, 8)
    assert_equal(proto.halt.value().node_id, "d1")
    assert_equal(proto.hosts.value().missing, 1)
    assert_equal(proto.hosts.value().picked, 2)
    assert_equal(proto.coordinator_commit, "abc123")
    assert_false(Bool(proto.record))
    assert_false(Bool(proto.force))
    assert_equal(len(proto.installer_dropped), 1)
    assert_equal(proto.installer_dropped[0], "flatpak")
    assert_equal(len(proto.in_repair), 1)
    assert_equal(proto.in_repair[0], "d3")


# Proves: a convergence with no desired version, no halt, no counts and no picks maps to none of them.
# Catches: an absent field answered as an empty one.
def test_a_convergence_with_nothing_held_maps_to_nothing() raises:
    var proto = convergence_proto(Convergence(False, State.CONVERGED, String("c")))
    assert_false(Bool(proto.desired))
    assert_false(proto.quiet)
    assert_equal(proto.state.value, ConvergenceState.CONVERGENCE_STATE_CONVERGED)
    assert_equal(len(proto.roles), 0)
    assert_false(Bool(proto.halt))
    assert_false(Bool(proto.hosts))
    assert_equal(len(proto.installer_dropped), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
