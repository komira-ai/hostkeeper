# =============================================================================
# test_maintenance_runs_state.mojo -- where a run stands at a time, its halted groups, its turns and its cancel
# (maintenance_runs.mojo).
# =============================================================================
#
# Ports eleven of the tests of crates/hostkeeper-coordinator/src/maintenance_runs_tests.rs: state_cancelled, state_done,
# state_window_ended, state_window_ended_with_a_host_in_turn, state_halted_and_groups, state_scheduled_and_running,
# holds_turn_cases, cancel_ends_unstarted_hosts, a_run_past_its_window_shows_its_unstarted_hosts_not_reached and
# a_cancelled_run_shows_its_unstarted_hosts_not_reached_since_the_cancel. The others of the file are in
# test_maintenance_runs_names.mojo, test_maintenance_runs_ids.mojo and test_maintenance_runs_repair.mojo, or were ported by step
# H8 (its serde tests). Not ported: none.
# Differences: the Rust `assert_eq!` on a whole `RunHost` is `same_host` (the host's fields one by one).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator_maintenance import MaintenanceState

from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step

from hostkeeper_coordinator_maintenance.maintenance_runs import (
    RunState,
    cancel,
    ended_at,
    halted_groups,
    holds_turn,
    shown,
    state_at,
)
from hostkeeper_coordinator_maintenance.testing import NOW, add, host, run, same_host

comptime _SCHEDULED = MaintenanceState.MAINTENANCE_STATE_SCHEDULED
comptime _RUNNING = MaintenanceState.MAINTENANCE_STATE_RUNNING
comptime _HALTED = MaintenanceState.MAINTENANCE_STATE_HALTED
comptime _DONE = MaintenanceState.MAINTENANCE_STATE_DONE
comptime _CANCELLED = MaintenanceState.MAINTENANCE_STATE_CANCELLED
comptime _WINDOW_ENDED = MaintenanceState.MAINTENANCE_STATE_WINDOW_ENDED


def _is(got: RunState, state: Int, at: UInt64, label: String = "") raises:
    assert_equal(got.state.value, state, label)
    assert_equal(got.at, at, label)


# Proves: an operator's cancel is the state and ends the run at the cancel's time, whatever the hosts' steps and the window.
# Catches: a cancelled run that reads as running while a host is in its turn.
def test_state_cancelled() raises:
    var cancelled = run("run-1-1")
    add(cancelled, "host-a", "web", Step.APPLYING, 5)
    cancelled.cancelled_unix = Optional[UInt64](UInt64(77))
    _is(state_at(cancelled, NOW), _CANCELLED, 77)
    assert_true(ended_at(cancelled, NOW))


# Proves: a run is done when no host can start or is in its turn, at the latest time a host entered its step, and at its
# scheduling time when it has no host. Catches: a done run stamped with the earliest time, or with 0 when it has no host.
def test_state_done() raises:
    var done = run("run-1-1")
    add(done, "host-a", "web", Step.DONE, 10)
    add(done, "host-b", "web", Step.NOT_REACHED, 30)
    add(done, "host-c", "web", Step.SKIPPED, 0)
    _is(state_at(done, NOW), _DONE, 30)
    assert_true(ended_at(done, NOW))

    var empty = run("run-1-2")
    _is(state_at(empty, NOW), _DONE, 500)
    assert_true(ended_at(empty, 0))


# Proves: past its window with no host in its turn a run is window-ended, at the window's end; at the second before it is
# running; with no end to the window it never ends so. Catches: a window that ends one second early or late, or that ends a
# run whose window has no end.
def test_state_window_ended() raises:
    var windowed = run("run-1-1")
    add(windowed, "host-a", "web", Step.WAITING, 0)
    add(windowed, "host-b", "web", Step.DEFERRED, 3)
    windowed.window_end_unix = 100
    _is(state_at(windowed, 100), _WINDOW_ENDED, 100)
    _is(state_at(windowed, NOW), _WINDOW_ENDED, 100)
    assert_true(ended_at(windowed, 100))
    _is(state_at(windowed, 99), _RUNNING, 0)
    assert_false(ended_at(windowed, 99))

    windowed.window_end_unix = 0
    _is(state_at(windowed, NOW), _RUNNING, 0)


# Proves: a window that ended does not end a run while a host is in its turn: it is running, or halted when a host halted.
# Catches: a run ended under a host that is still applying its update.
def test_state_window_ended_with_a_host_in_turn() raises:
    var windowed = run("run-1-1")
    add(windowed, "host-a", "web", Step.WAITING, 0)
    add(windowed, "host-b", "web", Step.APPLYING, 3)
    windowed.window_end_unix = 100
    _is(state_at(windowed, NOW), _RUNNING, 0)
    assert_false(ended_at(windowed, NOW))
    windowed.hosts[1].step = Step.HALTED
    _is(state_at(windowed, NOW), _HALTED, 0)
    assert_false(ended_at(windowed, NOW))


# Proves: a host halted or not back makes the run halted, and `halted_groups` names those groups sorted and each once,
# leaving out a group whose host is merely in its turn. Catches: a group named twice, unsorted, or named for a host that
# applies.
def test_state_halted_and_groups() raises:
    var halted = run("run-1-1")
    add(halted, "host-a", "web", Step.HALTED, 1)
    add(halted, "host-b", "db", Step.NOT_BACK, 2)
    add(halted, "host-c", "web", Step.NOT_BACK, 3)
    add(halted, "host-d", "zzz", Step.APPLYING, 4)
    add(halted, "host-e", "zzz", Step.WAITING, 0)
    var groups = halted_groups(halted)
    assert_equal(len(groups), 2)
    assert_equal(groups[0], "db")
    assert_equal(groups[1], "web")
    _is(state_at(halted, NOW), _HALTED, 0)
    assert_false(ended_at(halted, NOW))

    var running = run("run-1-2")
    add(running, "host-a", "web", Step.APPLYING, 1)
    assert_equal(len(halted_groups(running)), 0)


# Proves: before its window opens a run is scheduled, from the start on it is running, and a halted host outranks the window's
# start. Catches: a run shown scheduled while one of its hosts is halted.
def test_state_scheduled_and_running() raises:
    var waiting = run("run-1-1")
    add(waiting, "host-a", "web", Step.WAITING, 0)
    waiting.window_start_unix = 200
    _is(state_at(waiting, 199), _SCHEDULED, 0)
    assert_false(ended_at(waiting, 199))
    _is(state_at(waiting, 200), _RUNNING, 0)
    add(waiting, "host-b", "web", Step.HALTED, 1)
    _is(state_at(waiting, 199), _HALTED, 0)


# Proves: a host holds a turn while it is in one, even in a run that ended, and while it waits or is deferred in a run that
# goes on; not once the run ended, not for a host that is not in it, and not at a step that ended or left it out.
# Catches: a cancelled run that still holds back a host that never started, or lets go of one that is halted.
def test_holds_turn_cases() raises:
    var mixed = run("run-1-1")
    add(mixed, "host-a", "web", Step.APPLYING, 1)
    add(mixed, "host-b", "web", Step.WAITING, 0)
    add(mixed, "host-c", "web", Step.DEFERRED, 2)
    add(mixed, "host-d", "web", Step.DONE, 3)
    add(mixed, "host-e", "web", Step.SKIPPED, 0)
    add(mixed, "host-f", "web", Step.NOT_REACHED, 4)
    assert_true(holds_turn(mixed, "host-a", NOW))
    assert_true(holds_turn(mixed, "host-b", NOW))
    assert_true(holds_turn(mixed, "host-c", NOW))
    var others: List[String] = ["host-d", "host-e", "host-f", "host-z"]
    for i in range(len(others)):
        assert_false(holds_turn(mixed, others[i], NOW), others[i])
    mixed.cancelled_unix = Optional[UInt64](UInt64(9))
    assert_true(holds_turn(mixed, "host-a", NOW))
    assert_false(holds_turn(mixed, "host-b", NOW))
    assert_false(holds_turn(mixed, "host-c", NOW))

    var windowed = run("run-1-2")
    add(windowed, "host-a", "web", Step.WAITING, 0)
    windowed.window_end_unix = 100
    assert_true(holds_turn(windowed, "host-a", 99))
    assert_false(holds_turn(windowed, "host-a", 100))


# Proves: cancelling stamps the run and ends each host that had not started (waiting or deferred) as not reached since now,
# and leaves every other host exactly as it was. Catches: a started host ended by the cancel, or an unstarted one left waiting.
def test_cancel_ends_unstarted_hosts() raises:
    var cancelled = run("run-1-1")
    add(cancelled, "host-a", "web", Step.WAITING, 0)
    add(cancelled, "host-b", "web", Step.DEFERRED, 3)
    add(cancelled, "host-c", "web", Step.APPLYING, 4)
    add(cancelled, "host-d", "web", Step.DONE, 5)
    add(cancelled, "host-e", "web", Step.SKIPPED, 0)
    var before = cancelled.copy()
    cancel(cancelled, 1234)
    assert_equal(cancelled.cancelled_unix.value(), 1234)
    assert_true(same_host(cancelled.hosts[0], host("host-a", "web", Step.NOT_REACHED, 1234)))
    assert_true(same_host(cancelled.hosts[1], host("host-b", "web", Step.NOT_REACHED, 1234)))
    for i in range(2, 5):
        assert_true(same_host(cancelled.hosts[i], before.hosts[i]))
    _is(state_at(cancelled, NOW), _CANCELLED, 1234)


# Proves: once a run's window has ended, its hosts that had not started (waiting, deferred) are shown not reached since the
# window's end with their reason kept, and every other host as held; before the end, and in a run with no end, every host is
# shown as held. Catches: a window that ends with its hosts shown still waiting, and one that rewrites a host that started.
def test_a_run_past_its_window_shows_its_unstarted_hosts_not_reached() raises:
    var r = run("run-1-1")
    var steps = Step.all()
    for i in range(len(steps)):
        var turn = host(steps[i].as_str(), "web", steps[i], 5)
        turn.reason = "why"
        r.hosts.append(turn^)
    r.window_end_unix = 100
    for i in range(len(r.hosts)):
        var turn = r.hosts[i].copy()
        assert_true(same_host(shown(r, turn, 99), turn), turn.step.as_str() + ": before the end")
        var after = shown(r, turn, 100)
        if turn.step == Step.WAITING or turn.step == Step.DEFERRED:
            assert_true(after.step == Step.NOT_REACHED, turn.step.as_str())
            assert_equal(after.since_unix, 100)
            assert_equal(after.reason, "why")
        else:
            assert_true(same_host(after, turn), turn.step.as_str())
    r.window_end_unix = 0
    for i in range(len(r.hosts)):
        assert_true(same_host(shown(r, r.hosts[i], UInt64.max), r.hosts[i]), "no end")


# Proves: in a cancelled run, a host that had not started, or that deferred after the cancel, is shown not reached since the
# cancel (whether or not its window has ended), and a host in its turn as held. Catches: a host of a cancelled run shown
# deferred for ever, as if it could still be offered.
def test_a_cancelled_run_shows_its_unstarted_hosts_not_reached_since_the_cancel() raises:
    var r = run("run-1-1")
    r.window_end_unix = 1_000
    r.cancelled_unix = Optional[UInt64](UInt64(50))
    var deferred = host("h1", "web", Step.DEFERRED, 60)
    var seen = shown(r, deferred, 70)
    assert_true(seen.step == Step.NOT_REACHED)
    assert_equal(seen.since_unix, 50)
    seen = shown(r, deferred, 2_000)
    assert_true(seen.step == Step.NOT_REACHED)
    assert_equal(seen.since_unix, 50, "the cancel's time")
    var draining = host("h2", "web", Step.DRAINING, 40)
    assert_true(same_host(shown(r, draining, 70), draining))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
