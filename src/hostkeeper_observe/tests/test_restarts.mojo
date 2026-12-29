# =============================================================================
# test_restarts.mojo -- a unit's restarts, from systemd's properties to the heartbeat's `ServiceRestarts`: the systemd
# adapter over recorded `systemctl show` answers (a unit in a crash loop, one at `start-limit-hit`, a healthy one, and the
# answers it cannot read), the observer carrying the counts of each run unit even in a discarded round, and the window that
# counts the recent ones. Nothing here sleeps, reads a clock or runs a program. The port of
# crates/hostkeeper-observe/tests/restarts.rs.
# =============================================================================
#
# Ported: systemd_reads_the_restarts_of_a_crash_loop_a_start_limit_and_a_healthy_unit, systemd_restarts_boundaries,
# systemd_restart_properties_it_cannot_read_are_errors, an_observation_carries_each_run_units_restarts_in_run_order,
# a_discarded_round_keeps_the_restarts_of_its_last_read, a_service_with_no_unit_read_has_no_restarts,
# recent_counts_the_rise_within_ten_minutes, a_fallen_count_or_an_earlier_time_starts_the_window_again,
# the_window_keeps_at_most_256_observations_of_a_unit, a_services_restarts_sum_its_units,
# the_window_forgets_what_it_no_longer_sees. Not ported: none. New in the Mojo port:
# a_unit_named_twice_in_one_observation_keeps_the_last_mention.
#
# Changes from the Rust: the Rust Result-scripting of the fakes is split in two (`then` and `then_error`); the generated
# `ServiceRestarts` has no equality, so a result is compared field by field (`_expect`); a recorded `systemctl show` answer
# is the standard output of the first call of a `FakeCommandRunner`, as in the Rust.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config._text import same_optional

from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.limits import MAX_LAST_RESULT
from hostkeeper_observe.observe import (
    Current,
    ObserveOptions,
    RunUnitRestarts,
    ServiceInput,
    ServiceState,
    UnobservedReason,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, CommandOutput, Deadline, UnitRestarts, UnitState
from hostkeeper_observe.restarts import MAX_SAMPLES, RECENT_SECS, RestartWindow
from hostkeeper_observe.systemd import SystemdManager

comptime UNIT = "js-agent-crun.service"
"""The unit whose `systemctl show` answers are recorded."""
comptime A = "tierstore@9301.service"
"""The first instance of the run set."""
comptime B = "tierstore@9302.service"
"""The second instance of the run set."""

comptime _Obs = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer over the four fakes."""


def _deadline() -> Deadline:
    """The deadline of every round: one second to connect, one to read."""
    return Deadline(UInt64(1000), UInt64(1000))


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    var view = text.as_bytes()
    for i in range(len(view)):
        out.append(view[i])
    return out^


def _repeat(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _joined(items: List[String]) -> String:
    """The items as one text, each ended by a bar."""
    var out = String()
    for i in range(len(items)):
        out += items[i] + "|"
    return out^


def _shown(stdout: String) raises ObserveError -> UnitState:
    """What the systemd adapter reads of `stdout`, printed by `systemctl show` for the unit."""
    var runner = FakeCommandRunner()
    runner.then(CommandOutput(Optional[Int32](Int32(0)), _bytes(stdout), False))
    var manager = SystemdManager(runner^, UInt64(5000))
    return manager.unit_state(UNIT)


def _shown_error(stdout: String) -> Optional[ObserveError]:
    """The error the adapter fails with on `stdout`, none when it reads a state."""
    try:
        _ = _shown(stdout)
    except e:
        return Optional[ObserveError](e^)
    return None


def _restarts(count: UInt32, result: String, exit_status: Optional[Int32]) -> UnitRestarts:
    """A unit's restarts."""
    return UnitRestarts(count, result, exit_status.copy())


def _no_exit() -> Optional[Int32]:
    """No exit code."""
    return None


def _code(code: Int32) -> Optional[Int32]:
    """An exit code."""
    return Optional[Int32](code)


def _state(
    active: ActiveState, sub: String, main_pid: Optional[UInt32], restarts: Optional[UnitRestarts]
) -> UnitState:
    """A unit as the manager reports it."""
    return UnitState(active, sub, main_pid.copy(), restarts.copy())


def _same_restarts(got: Optional[UnitRestarts], want: Optional[UnitRestarts]) -> Bool:
    """Both are none, or both are the same restarts."""
    if Bool(got) != Bool(want):
        return False
    if not got:
        return True
    return got.value() == want.value()


# Proves the adapter reads a unit's restarts from recorded `systemctl show` answers: a unit in a crash loop, waiting to be
# started again, has its count, `exit-code` and the exit code 1; a unit systemd stopped at its start limit says
# `start-limit-hit`; a healthy unit has a count of 0, `success` and no exit code, since its main process has not exited.
#
# Catches: `NRestarts`, `Result` or the exit code not read, read from the wrong property, or a unit at its start limit
# reported as merely failed.
def test_systemd_reads_the_restarts_of_a_crash_loop_a_start_limit_and_a_healthy_unit() raises:
    var crash_loop = (
        "Result=exit-code\nNRestarts=89\nExecMainCode=1\nExecMainStatus=1\n"
        + "MainPID=0\nLoadState=loaded\nActiveState=activating\nSubState=auto-restart\n"
    )
    assert_true(
        _shown(crash_loop)
        == _state(
            ActiveState.ACTIVATING, "auto-restart", None, Optional[UnitRestarts](_restarts(89, "exit-code", _code(1)))
        )
    )
    var start_limit = (
        "Result=start-limit-hit\nNRestarts=5\nExecMainCode=1\nExecMainStatus=1\n"
        + "MainPID=0\nLoadState=loaded\nActiveState=failed\nSubState=failed\n"
    )
    assert_true(
        _shown(start_limit)
        == _state(
            ActiveState.FAILED, "failed", None, Optional[UnitRestarts](_restarts(5, "start-limit-hit", _code(1)))
        )
    )
    var healthy = (
        "Result=success\nNRestarts=0\nExecMainCode=0\nExecMainStatus=0\n"
        + "MainPID=4242\nLoadState=loaded\nActiveState=active\nSubState=running\n"
    )
    assert_true(
        _shown(healthy)
        == _state(
            ActiveState.ACTIVE,
            "running",
            Optional[UInt32](UInt32(4242)),
            Optional[UnitRestarts](_restarts(0, "success", _no_exit())),
        )
    )


def _read(extra: String) raises ObserveError -> Optional[UnitRestarts]:
    """The restarts the adapter reads of a failed unit whose properties are the base ones and `extra`."""
    var base = "LoadState=loaded\nActiveState=failed\nSubState=failed\nMainPID=0\n"
    return _shown(base + extra).restarts.copy()


def _boundary(extra: String, want: Optional[UnitRestarts]) raises:
    """The base properties and `extra` read as `want`."""
    assert_true(_same_restarts(_read(extra), want), extra)


# Proves the boundary cases of the restart properties: a main process a signal ended (code 2) or that dumped core (code 3)
# has no exit code; a unit systemd does not know, a systemd that prints no `NRestarts`, and a unit type with none have no
# restarts; a unit with a count and no `Result` has an empty result; and the exit code may be negative or 255.
#
# Catches: a signal number reported as an exit code, a default count of 0 made up where systemd gave none, or a not-found
# unit's `NRestarts=0` reported as restarts.
def test_systemd_restarts_boundaries() raises:
    _boundary(
        "NRestarts=3\nResult=signal\nExecMainCode=2\nExecMainStatus=9\n",
        Optional[UnitRestarts](_restarts(3, "signal", _no_exit())),
    )
    _boundary(
        "NRestarts=3\nResult=core-dump\nExecMainCode=3\nExecMainStatus=11\n",
        Optional[UnitRestarts](_restarts(3, "core-dump", _no_exit())),
    )
    _boundary(
        "NRestarts=4294967295\nResult=exit-code\nExecMainCode=1\nExecMainStatus=255\n",
        Optional[UnitRestarts](_restarts(UInt32(4294967295), "exit-code", _code(255))),
    )
    _boundary(
        "NRestarts=1\nResult=exit-code\nExecMainCode=1\nExecMainStatus=-2\n",
        Optional[UnitRestarts](_restarts(1, "exit-code", _code(-2))),
    )
    _boundary("NRestarts=2\n", Optional[UnitRestarts](_restarts(2, "", _no_exit())))
    _boundary("Result=exit-code\nExecMainCode=1\nExecMainStatus=1\n", None)
    _boundary("", None)
    var not_found = (
        "LoadState=not-found\nActiveState=inactive\nSubState=dead\nMainPID=0\n"
        + "NRestarts=0\nResult=success\nExecMainCode=0\nExecMainStatus=0\n"
    )
    assert_true(_shown(not_found) == _state(ActiveState.NOT_FOUND, "dead", None, None))


def _unreadable(extra: String, why: String) raises:
    """The properties `extra` after an active unit's base ones make the adapter fail naming `why`."""
    var base = "LoadState=loaded\nActiveState=active\nSubState=running\nMainPID=7\n"
    var got = _shown_error(base + extra)
    assert_true(Bool(got), extra)
    assert_true(got.value() == ObserveError.manager(UNIT, why), extra)


# Proves a restart property systemd printed and this adapter cannot read is an error naming it, never a count: an
# `NRestarts` that is not a number or is past `u32`, and, with `ExecMainCode=1`, an `ExecMainStatus` that is missing or not
# a number.
#
# Catches: an unreadable count read as 0 or as no restarts, which would hide a restart loop.
def test_systemd_restart_properties_it_cannot_read_are_errors() raises:
    _unreadable("NRestarts=-1\n", 'NRestarts "-1" is not a number')
    _unreadable("NRestarts=4294967296\n", 'NRestarts "4294967296" is not a number')
    _unreadable("NRestarts=1\nExecMainCode=1\n", 'ExecMainStatus "" is not a number')
    _unreadable("NRestarts=1\nExecMainCode=1\nExecMainStatus=x\n", 'ExecMainStatus "x" is not a number')
    # A sign with no digits after it, and a status past the `i32` range on either side of the last digit that overflows while
    # being read and the one that overflows once the sign is applied.
    _unreadable("NRestarts=+\n", 'NRestarts "+" is not a number')
    _unreadable("NRestarts=1\nExecMainCode=1\nExecMainStatus=-\n", 'ExecMainStatus "-" is not a number')
    _unreadable(
        "NRestarts=1\nExecMainCode=1\nExecMainStatus=2147483648\n", 'ExecMainStatus "2147483648" is not a number'
    )
    _unreadable(
        "NRestarts=1\nExecMainCode=1\nExecMainStatus=2147483649\n", 'ExecMainStatus "2147483649" is not a number'
    )


struct _Rig(Movable):
    """An observer over a scripted service manager, with no process, health URL or seal."""

    var manager: FakeServiceManager
    var observer: _Obs

    def __init__(out self):
        var manager = FakeServiceManager()
        self.observer = _Obs(
            manager.copy(), FakeProcessProbe(), FakeHealthClient(), FakeExpectedExe(), ObserveOptions()
        )
        self.manager = manager^


def _tierstore(run: List[String]) -> ServiceInput:
    """Tierstore running `run`, with no health URL and no recorded version."""
    return ServiceInput("tierstore", Optional[Current](Current(run.copy(), None)), None)


def _of(unit: String, restarts: UnitRestarts) -> RunUnitRestarts:
    """One run unit's restarts."""
    return RunUnitRestarts(unit, restarts.copy())


def _same_runs(got: List[RunUnitRestarts], want: List[RunUnitRestarts]) -> Bool:
    """The two lists hold the same restarts in the same order."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if not (got[i] == want[i]):
            return False
    return True


def _one(a: String) -> List[String]:
    """A list of one text."""
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    """A list of two texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


def _three(a: String, b: String, c: String) -> List[String]:
    """A list of three texts."""
    var out = List[String]()
    out.append(a)
    out.append(b)
    out.append(c)
    return out^


def _counted(n: UInt32) -> Optional[UnitRestarts]:
    """A count of `n` with the result `success`."""
    return Optional[UnitRestarts](_restarts(n, "success", _no_exit()))


# Proves an observation carries the restarts of every run unit the manager counts, in run order, and none of a unit it
# counts none of; and a stopped service (every unit failed at its start limit) carries them as a live one does.
#
# Catches: the restarts of the second instance lost, units reordered, or the counts dropped when the service is not live.
def test_an_observation_carries_each_run_units_restarts_in_run_order() raises:
    var rig = _Rig()
    rig.manager.set_state(B, _state(ActiveState.ACTIVE, "running", Optional[UInt32](UInt32(9)), _counted(2)))
    rig.manager.set_state(A, _state(ActiveState.ACTIVE, "running", Optional[UInt32](UInt32(8)), _counted(7)))
    rig.manager.set("tierstore-sidecar.service", ActiveState.ACTIVE, Optional[UInt32](UInt32(10)))
    var seen = rig.observer.observe(_tierstore(_three(B, "tierstore-sidecar.service", A)), _deadline())
    assert_true(seen.state == ServiceState.live())
    var want = List[RunUnitRestarts]()
    want.append(_of(B, _restarts(2, "success", _no_exit())))
    want.append(_of(A, _restarts(7, "success", _no_exit())))
    assert_true(_same_runs(seen.restarts, want), String(seen))

    var limit = Optional[UnitRestarts](_restarts(5, "start-limit-hit", _code(1)))
    rig.manager.set_state(A, _state(ActiveState.FAILED, "failed", None, limit))
    rig.manager.set_state(B, _state(ActiveState.FAILED, "failed", None, limit))
    var stopped = rig.observer.observe(_tierstore(_two(A, B)), _deadline())
    assert_true(stopped.state == ServiceState.stopped())
    assert_true(same_optional(stopped.reason_token(), Optional[String]("stopped")))
    var stopped_want = List[RunUnitRestarts]()
    stopped_want.append(_of(A, _restarts(5, "start-limit-hit", _code(1))))
    stopped_want.append(_of(B, _restarts(5, "start-limit-hit", _code(1))))
    assert_true(_same_runs(stopped.restarts, stopped_want), String(stopped))


def _unit_at(active: ActiveState, pid: Optional[UInt32], n: UInt32) -> UnitState:
    """A unit in `active` whose count is `n`, the last result `exit-code` and the exit code 1."""
    return _state(active, "sub", pid, Optional[UnitRestarts](_restarts(n, "exit-code", _code(1))))


# Proves a round discarded after a read of the unit set keeps that read's restarts: a unit that restarts while it is
# observed (active as pid 8, then waiting to start again, one restart more) gives an `unobserved` round with the later
# count; a manager that fails on the second read keeps the first read's; one that fails on the first read gives none.
#
# Catches: the counts of exactly the unit in a restart loop dropped, because its round is the one that keeps being
# discarded.
def test_a_discarded_round_keeps_the_restarts_of_its_last_read() raises:
    var rig = _Rig()
    rig.manager.then(A, _unit_at(ActiveState.ACTIVE, Optional[UInt32](UInt32(8)), 88))
    rig.manager.set_state(A, _unit_at(ActiveState.ACTIVATING, None, 89))
    var seen = rig.observer.observe(_tierstore(_one(A)), _deadline())
    assert_true(seen.state.kind == ServiceState.UNOBSERVED, String(seen))
    assert_true(seen.state.reason == UnobservedReason.CHANGED_DURING_ROUND, String(seen))
    var first = List[RunUnitRestarts]()
    first.append(_of(A, _restarts(89, "exit-code", _code(1))))
    assert_true(_same_runs(seen.restarts, first), String(seen))

    var failure = ObserveError.manager(A, "systemctl show exited with code 1")
    rig.manager.then(A, _unit_at(ActiveState.ACTIVE, Optional[UInt32](UInt32(8)), 90))
    rig.manager.then_error(A, failure.copy())
    var seen2 = rig.observer.observe(_tierstore(_one(A)), _deadline())
    assert_true(seen2.state.kind == ServiceState.UNOBSERVED, String(seen2))
    assert_true(seen2.state.reason == UnobservedReason.MANAGER_ERROR, String(seen2))
    var second = List[RunUnitRestarts]()
    second.append(_of(A, _restarts(90, "exit-code", _code(1))))
    assert_true(_same_runs(seen2.restarts, second), String(seen2))

    rig.manager.then_error(A, failure^)
    var seen3 = rig.observer.observe(_tierstore(_one(A)), _deadline())
    assert_equal(len(seen3.restarts), 0, String(seen3))


# Proves a service with no unit to read has no restarts: one with no `current`, and one whose manifest runs no unit.
#
# Catches: restarts made up for a service whose units the manager was never asked about.
def test_a_service_with_no_unit_read_has_no_restarts() raises:
    var rig = _Rig()
    var absent = _tierstore(_one(A))
    absent.current = None
    assert_equal(len(rig.observer.observe(absent, _deadline()).restarts), 0)
    assert_equal(len(rig.observer.observe(_tierstore(List[String]()), _deadline()).restarts), 0)
    assert_equal(len(rig.manager.calls()), 0)


def _restarted_is(
    got: Optional[ServiceRestarts], count: UInt32, recent: UInt32, last_result: String, exit_status: Optional[Int32],
    what: String,
) raises:
    """The service's restarts are present and are these."""
    assert_true(Bool(got), what)
    var seen = got.value().copy()
    assert_equal(seen.count, count, what)
    assert_equal(seen.recent, recent, what)
    assert_equal(seen.last_result, last_result, what)
    assert_true(same_optional(seen.exit_status, exit_status), what)


def _looping(unit: String, count: UInt32) -> List[RunUnitRestarts]:
    """`unit`'s count `count`, with a result of `exit-code`."""
    var out = List[RunUnitRestarts]()
    out.append(_of(unit, _restarts(count, "exit-code", _code(1))))
    return out^


def _at(mut window: RestartWindow, now: UInt64, count: UInt32, count_want: UInt32, recent_want: UInt32) raises:
    """Records `count` for the unit at `now` and expects the service's count and recent count."""
    var what = "at " + String(now) + " count " + String(count)
    var seen = window.record("js-agent", _looping(UNIT, count), now)
    assert_true(Bool(seen), what)
    assert_equal(seen.value().count, count_want, what)
    assert_equal(seen.value().recent, recent_want, what)


# Proves `recent` counts the restarts of the last ten minutes: none at a unit's first observation (its count's restarts may
# be older), the rise since its oldest observation in the window after that, an observation exactly 600 seconds old still in
# the window and one 601 seconds old out of it.
#
# Catches: the whole counter sent as recent (the 89 restarts of a loop that ended an hour ago raising a crash-loop alert), or
# restarts older than ten minutes counted.
def test_recent_counts_the_rise_within_ten_minutes() raises:
    assert_equal(RECENT_SECS, UInt64(600))
    var window = RestartWindow()
    _at(window, UInt64(1000), 80, 80, 0)
    _at(window, UInt64(1060), 85, 85, 5)
    _at(window, UInt64(1600), 88, 88, 8)
    _at(window, UInt64(1601), 89, 89, 4)
    _at(window, UInt64(1660), 89, 89, 4)
    _at(window, UInt64(1661), 89, 89, 1)
    _at(window, UInt64(3000), 89, 89, 0)


# Proves a count that fell, as systemd's does when a deploy restarts the unit by hand, starts the unit's window again, so the
# deploy's restart and the loop before it are not counted, and restarts after it are; and an observation at a time before the
# last starts it again too.
#
# Catches: a deploy's restart counted as a crash, or a fallen count giving a recent count that wraps around.
def test_a_fallen_count_or_an_earlier_time_starts_the_window_again() raises:
    var window = RestartWindow()
    _at(window, UInt64(1000), 10, 10, 0)
    _at(window, UInt64(1010), 12, 12, 2)
    _at(window, UInt64(1020), 0, 0, 0)
    _at(window, UInt64(1030), 3, 3, 3)
    _at(window, UInt64(900), 4, 4, 0)
    _at(window, UInt64(910), 6, 6, 2)


# Proves the window keeps at most `MAX_SAMPLES` observations of a unit, dropping the oldest: 257 observations a second apart,
# the count rising by one each, give a recent count of 255.
#
# Catches: a window that grows without bound while a daemon observes a unit often.
def test_the_window_keeps_at_most_256_observations_of_a_unit() raises:
    assert_equal(MAX_SAMPLES, 256)
    var window = RestartWindow()
    var last = Optional[ServiceRestarts]()
    for n in range(257):
        last = window.record("js-agent", _looping(UNIT, UInt32(n)), UInt64(1000 + n))
    _restarted_is(last, 256, 255, "exit-code", _code(1), "257 observations")


def _both(a: UnitRestarts, b: UnitRestarts) -> List[RunUnitRestarts]:
    """The restarts of the two instances of tierstore."""
    var out = List[RunUnitRestarts]()
    out.append(_of(A, a))
    out.append(_of(B, b))
    return out^


# Proves the service's restarts sum its units' counts and recent counts, and take the result and exit code of the first
# unit, in run order, whose result is not `success` or empty, else of the first unit; a result past 32 bytes is cut; and the
# sums saturate.
#
# Catches: the restarts of one instance standing for the service's, a healthy instance's `success` hiding another's
# `start-limit-hit`, or a sum that wraps.
def test_a_services_restarts_sum_its_units() raises:
    var window = RestartWindow()
    _restarted_is(
        window.record("tierstore", _both(_restarts(3, "success", _no_exit()), _restarts(4, "", _no_exit())), UInt64(1000)),
        7,
        0,
        "success",
        _no_exit(),
        "first",
    )
    _restarted_is(
        window.record(
            "tierstore",
            _both(_restarts(5, "success", _no_exit()), _restarts(9, "start-limit-hit", _code(2))),
            UInt64(1010),
        ),
        14,
        7,
        "start-limit-hit",
        _code(2),
        "second",
    )
    _restarted_is(
        window.record(
            "tierstore", _both(_restarts(5, "", _no_exit()), _restarts(9, "", _no_exit())), UInt64(1020)
        ),
        14,
        7,
        "",
        _no_exit(),
        "third",
    )

    var long = _repeat("r", MAX_LAST_RESULT + 8)
    var odd = List[RunUnitRestarts]()
    odd.append(_of(A, _restarts(1, long, _no_exit())))
    _restarted_is(window.record("odd", odd, UInt64(1000)), 1, 0, _repeat("r", MAX_LAST_RESULT), _no_exit(), "cut")

    var huge = RestartWindow()
    _ = huge.record("big", _both(_restarts(0, "", _no_exit()), _restarts(0, "", _no_exit())), UInt64(1000))
    var most = UInt32(4294967295)
    _restarted_is(
        huge.record("big", _both(_restarts(most, "", _no_exit()), _restarts(most, "", _no_exit())), UInt64(1010)),
        most,
        most,
        "",
        _no_exit(),
        "saturated",
    )


def _recent_of(seen: Optional[ServiceRestarts], want: UInt32, what: String) raises:
    """The restarts are present and their recent count is `want`."""
    assert_true(Bool(seen), what)
    assert_equal(seen.value().recent, want, what)


# Proves the window forgets a service observed with no counts (its restarts are none) and a unit that left the run set, so
# either counts from scratch when it comes back; and that two services with a unit of the same name are counted apart.
#
# Catches: a unit's old count read against a new one after it was gone, or one service's restarts counted against another's.
def test_the_window_forgets_what_it_no_longer_sees() raises:
    var window = RestartWindow()
    _recent_of(window.record("web", _looping(A, 5), UInt64(1000)), 0, "web first")
    _recent_of(window.record("db", _looping(A, 50), UInt64(1000)), 0, "db first")
    assert_false(Bool(window.record("web", List[RunUnitRestarts](), UInt64(1010))))
    _recent_of(window.record("web", _looping(A, 9), UInt64(1020)), 0, "web again")
    _recent_of(window.record("db", _looping(A, 52), UInt64(1020)), 2, "db rise")

    _recent_of(window.record("db", _looping(B, 1), UInt64(1030)), 0, "db other unit")
    _recent_of(window.record("db", _looping(A, 60), UInt64(1040)), 0, "db unit back")


# Proves a unit named twice in one observation is one unit of the window: the first mention continues the unit's history,
# the second starts from nothing and is the one kept, and both count into the service's sums, as the Rust map's insert
# replaces the first with the second.
#
# Catches: both mentions kept in the window and counted against each other on the next round.
def test_a_unit_named_twice_in_one_observation_keeps_the_last_mention() raises:
    var window = RestartWindow()
    _recent_of(window.record("web", _looping(A, 1), UInt64(1000)), 0, "first")
    var twice = List[RunUnitRestarts]()
    twice.append(_of(A, _restarts(5, "exit-code", _code(1))))
    twice.append(_of(A, _restarts(7, "exit-code", _code(1))))
    var both = window.record("web", twice, UInt64(1010))
    assert_true(Bool(both), "both")
    assert_equal(both.value().count, UInt32(12), "both")
    assert_equal(both.value().recent, UInt32(4), "both")
    _recent_of(window.record("web", _looping(A, 8), UInt64(1020)), 1, "third")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
