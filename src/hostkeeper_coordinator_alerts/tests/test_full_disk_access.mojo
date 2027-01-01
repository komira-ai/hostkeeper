# =============================================================================
# test_full_disk_access.mojo -- what the coordinator keeps, shows and forgets of a host's Full Disk Access state
# (full_disk_access.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/full_disk_access_tests.rs: `show_fills_in_the_state_of_the_host_and_of_no_other`,
# `forget_drops_the_state_of_that_host_alone` and `a_released_host_has_its_state_forgotten` (through `forget_host`, which a retirement
# and the release of a host call: the fleet of the decision holds no such state).
#
# Not ported: grpc/tests/full_disk_access.rs (`hosts_answer_the_state_the_last_grpc_heartbeat_carried`,
# `an_unknown_state_number_is_shown_as_unspecified`): they drive the transport (step H11's); the unknown number is
# `an_unknown_state_number_is_heard_as_unspecified` here.
#
# New: `a_heartbeat_replaces_the_state_and_unspecified_forgets_it`, `an_unknown_state_number_is_heard_as_unspecified`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent import FullDiskAccess, HeartbeatRequest

from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.testing_inventory import blank_host

from hostkeeper_coordinator_alerts.full_disk_access import Reported, hear_full_disk_access, known_state, show_full_disk_access
from hostkeeper_coordinator_alerts.host_show import empty_heartbeat
from hostkeeper_coordinator_alerts.testing_hardware import host

comptime _UNSPECIFIED = FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED
comptime _GRANTED = FullDiskAccess.FULL_DISK_ACCESS_GRANTED
comptime _NOT_GRANTED = FullDiskAccess.FULL_DISK_ACCESS_NOT_GRANTED
comptime _UNDETERMINED = FullDiskAccess.FULL_DISK_ACCESS_UNDETERMINED


def _shown(reported: Reported, name: String) raises -> Int:
    var shown = blank_host(name)
    show_full_disk_access(reported, host(name), shown)
    return Int(shown.full_disk_access.value)


# Proves: `show` fills in the state of the host and of no other: a host that reported `NOT_GRANTED` is shown so, one that reported
# nothing is shown `UNSPECIFIED`.
# Catches: a state shown for another host, and a host with none shown as granted.
def test_show_fills_in_the_state_of_the_host_and_of_no_other() raises:
    var reported = Reported()
    reported.note(host("m1"), FullDiskAccess(_NOT_GRANTED))
    assert_equal(_shown(reported, "m1"), _NOT_GRANTED)
    assert_equal(_shown(reported, "m2"), _UNSPECIFIED)


# Proves: forgetting a host drops the state of that host alone, and forgetting a host that holds none is nothing.
# Catches: a forget that empties the map.
def test_forget_drops_the_state_of_that_host_alone() raises:
    var reported = Reported()
    reported.note(host("m1"), FullDiskAccess(_GRANTED))
    reported.note(host("m2"), FullDiskAccess(_GRANTED))
    reported.forget(host("m1"))
    reported.forget(host("m3"))
    assert_equal(len(reported.states), 1)
    assert_equal(reported.states.hosts(), ["m2"])


# Proves: a host whose state is forgotten (as a release of it does, `forget_host`) is shown `UNSPECIFIED` and another host keeps its
# state.
# Catches: a state left for a host that was released, which a host that takes its id would be shown.
def test_a_released_host_has_its_state_forgotten() raises:
    var reported = Reported()
    reported.note(host("m1"), FullDiskAccess(_GRANTED))
    reported.note(host("m2"), FullDiskAccess(_GRANTED))
    reported.forget(host("m1"))
    assert_equal(_shown(reported, "m1"), _UNSPECIFIED)
    assert_equal(_shown(reported, "m2"), _GRANTED)


def _beat_of(state: Int) raises -> HeartbeatRequest:
    var out = empty_heartbeat()
    out.full_disk_access = FullDiskAccess(state)
    return out^


# Proves: each gRPC heartbeat replaces what the one before said: a state is kept, a later state replaces it, and `UNSPECIFIED` (a daemon
# that predates the field) forgets the host; `NOT_GRANTED`, `UNDETERMINED` and `NOT_APPLICABLE` are kept as they are.
# Catches: a state that sticks after the daemon stops reporting one, and a state hidden or turned into a grant.
def test_a_heartbeat_replaces_the_state_and_unspecified_forgets_it() raises:
    var reported = Reported()
    var node = who("m1", "daemon")
    hear_full_disk_access(reported, node, _beat_of(_NOT_GRANTED))
    assert_equal(Int(reported.of(host("m1")).value), _NOT_GRANTED)
    hear_full_disk_access(reported, node, _beat_of(_UNDETERMINED))
    assert_equal(Int(reported.of(host("m1")).value), _UNDETERMINED)
    hear_full_disk_access(reported, node, _beat_of(FullDiskAccess.FULL_DISK_ACCESS_NOT_APPLICABLE))
    assert_equal(Int(reported.of(host("m1")).value), FullDiskAccess.FULL_DISK_ACCESS_NOT_APPLICABLE)
    hear_full_disk_access(reported, node, _beat_of(_GRANTED))
    assert_equal(Int(reported.of(host("m1")).value), _GRANTED)
    hear_full_disk_access(reported, node, _beat_of(_UNSPECIFIED))
    assert_equal(len(reported.states), 0)
    assert_equal(Int(reported.of(host("m1")).value), _UNSPECIFIED)


# Proves: a state number this release does not know (a later daemon's) is heard as `UNSPECIFIED`: it forgets the host and is shown
# unknown, never as granted; the numbers it knows are as they are.
# Catches: an unknown number kept and shown as a state, or one that is read as a grant.
def test_an_unknown_state_number_is_heard_as_unspecified() raises:
    assert_equal(Int(known_state(FullDiskAccess(99)).value), _UNSPECIFIED)
    assert_equal(Int(known_state(FullDiskAccess(-1)).value), _UNSPECIFIED)
    assert_equal(Int(known_state(FullDiskAccess(5)).value), _UNSPECIFIED)
    assert_equal(Int(known_state(FullDiskAccess(1)).value), 1)
    assert_equal(Int(known_state(FullDiskAccess(4)).value), 4)
    var reported = Reported()
    var node = who("m1", "daemon")
    hear_full_disk_access(reported, node, _beat_of(_GRANTED))
    hear_full_disk_access(reported, node, _beat_of(99))
    assert_equal(_shown(reported, "m1"), _UNSPECIFIED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
