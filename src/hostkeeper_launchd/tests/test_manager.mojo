# =============================================================================
# test_manager.mojo -- the observer's service manager over `launchctl print`: what each state of a job reads as, its restarts,
# and every way a state cannot be read.
# =============================================================================
#
# The port of crates/hostkeeper-launchd/tests/manager.rs. The launchctl behind the manager is the scripted fake.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlOutput, print_args
from hostkeeper_launchd.manager import LaunchdServiceManager
from hostkeeper_launchd.testing import FakeLaunchctl
from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.ports import ActiveState, UnitRestarts, UnitState

comptime UNIT = "dev.hostkeeper.web-main"


def _job(lines: List[String]) -> LaunchctlOutput:
    var body = String()
    for line in lines:
        body += "\t" + line + "\n"
    return LaunchctlOutput.success("system/" + String(UNIT) + " = {\n" + body + "}\n")


def _answer(*lines: String) -> LaunchctlOutput:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return _job(out)


def _manager(answer: LaunchctlOutput) raises -> LaunchdServiceManager[FakeLaunchctl]:
    var fake = FakeLaunchctl()
    fake.then(print_args(Label.parse(UNIT)), answer.copy())
    return LaunchdServiceManager[FakeLaunchctl](fake)


def _state(answer: LaunchctlOutput) raises -> UnitState:
    return _manager(answer).unit_state(UNIT)


def _failure(manager: LaunchdServiceManager[FakeLaunchctl], unit: String) -> ObserveError:
    try:
        _ = manager.unit_state(unit)
    except e:
        return e^
    return ObserveError.manager("none", "no error")


# Proves a job launchd does not hold is not found, with the words `not loaded` and neither a pid nor restarts. Catches a job
# that is not loaded read as inactive.
def test_a_job_that_is_not_loaded_is_not_found() raises:
    var state = _state(LaunchctlOutput.not_loaded())
    assert_true(state.active == ActiveState.NOT_FOUND)
    assert_equal(state.sub, "not loaded")
    assert_true(not state.main_pid)
    assert_true(not state.restarts)


# Proves a running job is active with its pid, and the words are launchd's. Catches the main pid lost.
def test_a_running_job_is_active_with_its_pid() raises:
    var state = _state(_answer("state = running", "pid = 4242", "runs = 1"))
    assert_true(state.active == ActiveState.ACTIVE)
    assert_equal(state.sub, "running")
    assert_equal(state.main_pid.value(), UInt32(4242))


# Proves a job being spawned (spawn scheduled, xpcproxy) is activating and has no main pid. Catches a job that is about to run
# read as inactive.
def test_a_job_being_spawned_is_activating() raises:
    var scheduled = _state(_answer("state = spawn scheduled", "pid = 9"))
    assert_true(scheduled.active == ActiveState.ACTIVATING)
    assert_true(not scheduled.main_pid)
    assert_equal(scheduled.sub, "spawn scheduled")
    var proxy = _state(_answer("state = xpcproxy"))
    assert_true(proxy.active == ActiveState.ACTIVATING)
    assert_equal(proxy.sub, "xpcproxy")


# Proves a job that is waiting or not running is failed when a signal ended it or its last exit was not 0, and inactive
# otherwise (exit 0, or no exit). Catches a crashed job read as inactive, or a clean one as failed.
def test_a_job_that_is_not_running_is_failed_or_inactive() raises:
    assert_true(_state(_answer("state = waiting", "last exit code = 0")).active == ActiveState.INACTIVE)
    assert_true(_state(_answer("state = not running")).active == ActiveState.INACTIVE)
    assert_true(_state(_answer("state = waiting", "last exit code = 3")).active == ActiveState.FAILED)
    assert_true(_state(_answer("state = not running", "last terminating signal = Killed: 9")).active == ActiveState.FAILED)
    assert_true(_state(_answer("state = exited", "last exit code = 1")).active == ActiveState.FAILED)
    assert_true(not _state(_answer("state = waiting", "last exit code = 3", "pid = 5")).main_pid)


# Proves restarts are `runs` less the first spawn, with the result word `success`, `exit-code` or `signal` and the last exit
# code, and are none when the print has no `runs`. Catches the first start counted as a restart, or the result mislabelled.
def test_runs_are_read_as_restarts() raises:
    var done = _state(_answer("state = waiting", "last exit code = 0", "runs = 4"))
    assert_equal(done.restarts.value(), UnitRestarts(3, "success", Optional[Int32](Int32(0))))
    var failed = _state(_answer("state = waiting", "last exit code = 7", "runs = 2"))
    assert_equal(failed.restarts.value(), UnitRestarts(1, "exit-code", Optional[Int32](Int32(7))))
    var signaled = _state(_answer("state = waiting", "last terminating signal = 9", "runs = 1"))
    assert_equal(signaled.restarts.value(), UnitRestarts(0, "signal", Optional[Int32]()))
    var never = _state(_answer("state = running", "pid = 3", "runs = 0"))
    assert_equal(never.restarts.value(), UnitRestarts(0, "", Optional[Int32]()))
    assert_true(not _state(_answer("state = running", "pid = 3")).restarts)


# Proves a state this daemon does not know is an error naming the word, never a state. Catches an unknown state guessed.
def test_an_unknown_state_is_an_error() raises:
    var manager = _manager(_answer("state = frobnicating"))
    var failure = _failure(manager, UNIT)
    assert_equal(failure, ObserveError.manager(UNIT, 'the job state "frobnicating" is not known'))


# Proves a launchctl that cannot be run, a print that is not a job, an exit that is not 0 and a unit that is no label are errors
# of the manager that name the unit. Catches an unreadable answer turned into a state.
def test_what_cannot_be_read_is_an_error_not_a_state() raises:
    var fake = FakeLaunchctl()
    fake.then_error(print_args(Label.parse(UNIT)), LaunchctlError.spawn("print", "gone"))
    assert_equal(
        _failure(LaunchdServiceManager[FakeLaunchctl](fake), UNIT),
        ObserveError.manager(UNIT, "cannot run launchctl print: gone"),
    )
    assert_equal(
        _failure(_manager(LaunchctlOutput.success("garbage\n")), UNIT),
        ObserveError.manager(UNIT, "launchctl print did not start with a job header"),
    )
    assert_equal(
        _failure(_manager(LaunchctlOutput.exit(5, "denied")), UNIT),
        ObserveError.manager(UNIT, "launchctl print exited with Some(5): denied"),
    )
    assert_equal(
        _failure(_manager(LaunchctlOutput.not_loaded()), "a b"),
        ObserveError.manager("a b", 'launchd label "a b" holds the byte 0x20, which a label may not'),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
