# =============================================================================
# test_replace.mojo -- the replacement of the container: the swap, and the way
# back.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/tests/replace.rs. One
# message ends with the text of an operating-system error (a marker that
# cannot be written because a directory is where it goes): the Rust prints
# `Is a directory (os error 21)`, Mojo's standard library its own words, so
# that test holds everything before them and that a reason follows.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_update.fakes import (
    NAME,
    NEW_ID,
    NEXT,
    OLD_ID,
    FakeProbe,
    NewBehaviour,
    answers,
    assert_strings,
    v,
    world,
)
from hostkeeper_coordinator_update.files import join, make_dir
from hostkeeper_coordinator_update.ports import Probed
from hostkeeper_coordinator_update.replace import StepError, prune


def _rolled_back_text(extra: String) -> String:
    """The marker text and error of a roll back to the old container with the
    usual three checks."""
    return (
        "v0.1.219 did not become ready within 3 checks: the old container runs again\nthe last log lines of hostkeeper-coordinator-next:\nthe new coordinator's last words"
        + extra
    )


# Proves: when the coordinator never answers at_least, the new container is
# stopped and deleted, the old one is started and checked, its last 50 log
# lines are in the error, the version is marked failed with the reason, and the
# pauses are one fewer than the checks; the failed version is then refused on
# the next run. Catches: a roll back that leaves the new container, forgets the
# old one, drops the log or does not remember the failure.
def test_a_new_container_that_is_not_ready_is_removed_and_the_old_one_runs_again() raises:
    var w = world(test_tmpdir(), "cu-notready")
    w.probe = FakeProbe(Probed.running(v("0.1.218")), answers(Probed.older()))
    assert_equal(w.refused(), _rolled_back_text(""))
    var all_calls = w.engine.calls()
    var calls = List[String]()
    for i in range(5, len(all_calls)):
        calls.append(all_calls[i].copy())
    var want_calls: List[String] = [
        "create " + NEXT,
        "stop " + OLD_ID + " 30",
        "start " + NEW_ID,
        "inspect " + NEW_ID,
        "inspect " + NEW_ID,
        "inspect " + NEW_ID,
        "logs " + NEW_ID + " 50",
        "stop " + NEW_ID + " 30",
        "remove " + NEW_ID,
        "start " + OLD_ID,
        "inspect " + OLD_ID,
    ]
    assert_strings(calls, want_calls)
    var want_waits: List[String] = ["5", "5"]
    assert_strings(w.pause.waits_text(), want_waits)
    assert_true(w.engine.is_running(NAME) and not w.engine.exists(NEXT))
    var marker = w.marker()
    assert_true(Bool(marker))
    assert_equal(
        marker.value(),
        "v0.1.219 did not become ready within 3 checks: the old container runs again\n",
    )
    # The failed version is refused on the next run, and not tried again.
    assert_true(w.refused().find("remove it to try v0.1.219 again").or_else(-1) >= 0)


def _never_ready(name: String, behaviour: NewBehaviour) raises:
    var w = world(test_tmpdir(), name)
    w.probe = FakeProbe(Probed.running(v("0.1.218")), answers(Probed.running(v("0.1.219"))))
    w.engine.new_behaviour = behaviour.copy()
    assert_equal(w.refused(), _rolled_back_text(""))
    assert_true(w.engine.is_running(NAME))


# Proves: a container that exited, that restarts, or that has restarted is not
# ready even when the coordinator answers; a container that vanished is not
# ready either. Catches: a readiness check that trusts the coordinator's answer
# alone.
def test_a_new_container_that_crashes_or_loops_is_never_ready() raises:
    _never_ready("cu-crash-exits", NewBehaviour(True, False, 0))
    _never_ready("cu-crash-restarting", NewBehaviour(False, True, 0))
    _never_ready("cu-crash-restarted", NewBehaviour(False, False, 1))
    # A container that vanished is not ready either.
    var w = world(test_tmpdir(), "cu-vanished")
    w.engine.vanish.append(String(NEW_ID))
    assert_equal(w.refused(), _rolled_back_text(""))


# Proves: a new container that fails to start rolls back with the reason, the
# old container runs again, and the version is marked failed with the reason.
# Catches: a failed start that leaves the old container stopped.
def test_a_new_container_that_does_not_start_rolls_back_with_the_reason() raises:
    var w = world(test_tmpdir(), "cu-start-fails")
    w.engine.failing("start " + NEW_ID)
    assert_equal(
        w.refused(),
        "v0.1.219: starting hostkeeper-coordinator-next failed: docker start newid0000000000: HTTP 500: it failed: the old container runs again\nthe last log lines of hostkeeper-coordinator-next:\nthe new coordinator's last words",
    )
    assert_true(w.engine.is_running(NAME))
    var marker = w.marker()
    assert_true(Bool(marker) and marker.value().startswith("v0.1.219: starting"))


# Proves: when the old container cannot be started again, the error says the
# coordinator is down and what to do, and the marker is still written, so the
# broken version is not retried; an old container that starts and does not run
# is the same. Catches: a roll back that reports success while the coordinator
# is down.
def test_a_old_container_that_will_not_start_again_is_reported_as_down() raises:
    var w = world(test_tmpdir(), "cu-down")
    w.probe = FakeProbe(Probed.running(v("0.1.218")), answers(Probed.older()))
    w.engine.failing("start " + OLD_ID)
    var down = "v0.1.219 did not become ready within 3 checks: the old container oldid0000000000 could not be started again (docker start oldid0000000000: HTTP 500: it failed): hostkeeper-coordinator IS DOWN; start it (docker start oldid0000000000), or deploy the coordinator by hand"
    assert_equal(
        w.refused(),
        down + "\nthe last log lines of hostkeeper-coordinator-next:\nthe new coordinator's last words",
    )
    var marker = w.marker()
    assert_true(Bool(marker))
    assert_equal(marker.value(), down + "\n")

    var quiet = world(test_tmpdir(), "cu-down-quiet")
    quiet.probe = FakeProbe(Probed.running(v("0.1.218")), answers(Probed.older()))
    quiet.engine.stay_down.append(String(OLD_ID))
    var msg = quiet.refused()
    assert_true(
        msg.find("could not be started again (docker start oldid0000000000: it started and is not running)").or_else(-1) >= 0,
        msg,
    )


# Proves: a log that cannot be read, a new container that cannot be deleted
# and a marker that cannot be written are each said, and the rollback goes on.
# Catches: a roll back that stops at its first trouble and leaves the old
# container down.
def test_trouble_while_rolling_back_is_added_to_the_error() raises:
    var w = world(test_tmpdir(), "cu-rollback-trouble")
    w.probe = FakeProbe(Probed.running(v("0.1.218")), answers(Probed.older()))
    w.engine.failing("logs " + NEW_ID + " 50")
    w.engine.failing("remove " + NEW_ID)
    var marker = join(w.download, "failed-v0.1.219")
    make_dir(marker, "a directory where the marker goes")
    var msg = w.refused()
    var prefix = (
        "v0.1.219 did not become ready within 3 checks: the old container runs again\nthe last log lines of hostkeeper-coordinator-next:\n(the log could not be read: docker logs newid0000000000 50: HTTP 500: it failed)\nhostkeeper-coordinator-next could not be deleted: docker remove newid0000000000: HTTP 500: it failed; delete it (docker rm -f hostkeeper-coordinator-next) before the next run\n"
        + marker
        + " could not be written: "
    )
    assert_true(msg.startswith(prefix), msg)
    assert_true(msg.byte_length() > prefix.byte_length(), msg)
    assert_true(w.engine.is_running(NAME))


# Proves: a failed create leaves the old container as it was; a failed stop
# deletes the new container and says so (or says it could not). Catches: a
# failed create or stop that leaves the old container stopped or the new one
# behind.
def test_a_container_that_cannot_be_created_or_the_old_one_stopped_changes_nothing() raises:
    var w = world(test_tmpdir(), "cu-create-fails")
    w.engine.failing("create " + NEXT)
    assert_equal(w.refused(), "docker create hostkeeper-coordinator-next: HTTP 500: it failed")
    assert_true(w.engine.is_running(NAME))
    var calls = w.engine.calls()
    for i in range(len(calls)):
        assert_false(calls[i].startswith("stop "))
    assert_false(Bool(w.marker()))

    var stop = world(test_tmpdir(), "cu-stop-fails")
    stop.engine.failing("stop " + OLD_ID + " 30")
    assert_equal(
        stop.refused(),
        "hostkeeper-coordinator could not be stopped: docker stop oldid0000000000 30: HTTP 500: it failed; hostkeeper-coordinator-next was deleted and hostkeeper-coordinator was left as it was",
    )
    assert_true(stop.engine.is_running(NAME) and not stop.engine.exists(NEXT))
    assert_false(Bool(stop.marker()))

    var both = world(test_tmpdir(), "cu-stop-remove-fails")
    both.engine.failing("stop " + OLD_ID + " 30")
    both.engine.failing("remove " + NEW_ID)
    assert_equal(
        both.refused(),
        "hostkeeper-coordinator could not be stopped: docker stop oldid0000000000 30: HTTP 500: it failed; hostkeeper-coordinator-next could not be deleted either (docker remove newid0000000000: HTTP 500: it failed): delete it by hand",
    )


# Proves: a ready container whose old one cannot be deleted, or whose swap of
# names fails, says what to do by hand. Catches: a swap that fails without
# telling the operator which container holds the coordinator.
def test_a_ready_container_whose_swap_does_not_finish_says_what_to_do() raises:
    var w = world(test_tmpdir(), "cu-remove-fails")
    w.engine.failing("remove " + OLD_ID)
    assert_equal(
        w.refused(),
        "hostkeeper-coordinator-next runs v0.1.219 and is ready, but the old container oldid0000000000 could not be deleted: docker remove oldid0000000000: HTTP 500: it failed; delete it (docker rm oldid0000000000) and rename hostkeeper-coordinator-next to hostkeeper-coordinator",
    )
    var other = world(test_tmpdir(), "cu-rename-fails")
    other.engine.failing("rename " + NEW_ID + " " + NAME)
    assert_equal(
        other.refused(),
        "hostkeeper-coordinator-next runs v0.1.219 (was v0.1.218) and the old container is deleted, but hostkeeper-coordinator-next could not be renamed to hostkeeper-coordinator: docker rename newid0000000000 hostkeeper-coordinator: HTTP 500: it failed; rename it (docker rename hostkeeper-coordinator-next hostkeeper-coordinator)",
    )


# Proves: an inspect of the new container that fails during the checks is a
# check that is not ready, never an early end with the old container stopped:
# every check is made, then the new container goes, the old one runs again and
# the version is marked failed. Catches: a docker error during the wait that
# ends the run with the old container stopped.
def test_a_docker_error_while_waiting_rolls_back_instead_of_ending_the_run() raises:
    var w = world(test_tmpdir(), "cu-inspect-fails")
    w.engine.failing("inspect " + NEW_ID)
    assert_equal(w.refused(), _rolled_back_text(""))
    var inspects = 0
    var calls = w.engine.calls()
    for i in range(len(calls)):
        if calls[i] == "inspect " + NEW_ID:
            inspects += 1
    assert_equal(inspects, 3)
    assert_true(w.engine.is_running(NAME) and not w.engine.exists(NEXT))
    var marker = w.marker()
    assert_true(Bool(marker))
    assert_equal(
        marker.value(),
        "v0.1.219 did not become ready within 3 checks: the old container runs again\n",
    )


# Proves: pruning a download directory that cannot be read is a release error, `read <dir>` followed by the reason, and removes nothing.
def test_pruning_a_directory_that_cannot_be_read_is_a_release_error() raises:
    var dir = join(test_tmpdir(), "cu-prune-missing")
    var kind = -1
    var got = String()
    var floor = v("0.1.0")
    try:
        _ = prune(dir, floor)
    except e:
        kind = e.kind
        got = String(e)
    assert_equal(kind, StepError.RELEASE)
    var want = "read " + dir + ": "
    assert_true(got.startswith(want), got)
    assert_true(got.byte_length() > want.byte_length(), got)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
