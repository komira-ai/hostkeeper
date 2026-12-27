# =============================================================================
# test_unit_control.mojo -- `Systemctl`, the service manager's write side as systemctl commands, through a command launcher.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/unit_control.rs (start_and_is_active_are_one_systemctl_command_each,
# a_stop_of_a_unit_that_is_not_loaded_is_no_error, a_stop_that_fails_otherwise_and_a_start_of_a_unit_not_loaded_are_errors)
# and of crates/hostkeeper-placed/tests/errors.rs (daemon_reload_is_one_systemctl_command).
#
# `Systemctl[L]` is generic over its `CommandLauncher`; `launcher()` gives the launcher back, a handle that shares what it
# records. An argument vector is a `List[String]`. A launcher's error is `LaunchError` (`exit(code)`, `failed(text)`), its text
# `exit status <code>` or the text. No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.fakes import FakeLauncher
from hostkeeper_placed.rig import expect_list, lines
from hostkeeper_placed.unit_control import LaunchError, Systemctl, UnitControlError


def _reload_err(systemctl: Systemctl[FakeLauncher]) -> Optional[UnitControlError]:
    try:
        systemctl.daemon_reload()
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def _start_err(systemctl: Systemctl[FakeLauncher], unit: String) -> Optional[UnitControlError]:
    try:
        systemctl.start_unit(unit)
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def _stop_err(systemctl: Systemctl[FakeLauncher], unit: String) -> Optional[UnitControlError]:
    try:
        systemctl.stop_unit(unit)
    except e:
        return Optional[UnitControlError](e.copy())
    return None


def test_daemon_reload_is_one_systemctl_command() raises:
    """Proves a reload and a stop are one systemctl command each with the exact argument vector (a stop puts `--` before the
    unit name), and a launcher that fails is an error naming the command and the exit status, with the Display text. Catches
    a changed argument vector, a stop that lets the unit name act as an option, and a failure reported without the action."""
    var systemctl = Systemctl(FakeLauncher.new())
    systemctl.daemon_reload()
    expect_list(systemctl.launcher().runs_text(), lines("systemctl daemon-reload"))
    systemctl.stop_unit("tierstore@9301.service")
    expect_list(
        systemctl.launcher().runs_text(),
        lines("systemctl daemon-reload", "systemctl stop -- tierstore@9301.service"),
    )

    var failing = Systemctl(FakeLauncher.failing())
    var reload = _reload_err(failing)
    assert_true(Bool(reload))
    assert_true(reload.value() == UnitControlError("systemctl daemon-reload", "exit status 1"))
    assert_equal(String(reload.value()), "systemctl daemon-reload failed: exit status 1")
    var stop = _stop_err(failing, "tierstore@9301.service")
    assert_true(Bool(stop))
    assert_true(stop.value() == UnitControlError("systemctl stop -- tierstore@9301.service", "exit status 1"))
    assert_equal(len(failing.launcher().runs()), 2)


def test_start_and_is_active_are_one_systemctl_command_each() raises:
    """Proves a start and an is-active are one systemctl command each with a `--` before the unit, a start error names its
    action, and an is-active the launcher fails reads as false. Catches a start whose unit name could be read as an option,
    or an is-active that reads a failed command as active."""
    var systemctl = Systemctl(FakeLauncher.new())
    systemctl.start_unit("web@80.service")
    assert_true(systemctl.is_active("web@80.service"))
    expect_list(
        systemctl.launcher().runs_text(),
        lines("systemctl start -- web@80.service", "systemctl is-active --quiet -- web@80.service"),
    )

    var failing = Systemctl(FakeLauncher.failing())
    var started = _start_err(failing, "web@80.service")
    assert_true(Bool(started))
    assert_true(started.value() == UnitControlError("systemctl start -- web@80.service", "exit status 1"))
    assert_false(failing.is_active("web@80.service"))
    assert_equal(len(failing.launcher().runs()), 2)


def test_a_stop_of_a_unit_that_is_not_loaded_is_no_error() raises:
    """Proves a stop of a unit the service manager has not loaded (`systemctl stop` exits 5) is a stop that succeeded: one
    command, the exact argument vector, no error. Catches the rollback of a first install failing because its unit does
    not exist yet."""
    var systemctl = Systemctl(FakeLauncher.failing_with(LaunchError.exit(5)))
    systemctl.stop_unit("js-agent-crun.service")
    expect_list(systemctl.launcher().runs_text(), lines("systemctl stop -- js-agent-crun.service"))


def test_a_stop_that_fails_otherwise_and_a_start_of_a_unit_not_loaded_are_errors() raises:
    """Proves every other end of `systemctl stop` is an error naming the command and the end: exit 4, exit 1, an end with no
    exit code (a signal, even one whose text reads `exit status 5`), and exit 5 is forgiven for a stop only, never for a
    start or a reload. Catches a real stop failure read as stopped, or a start of a missing unit read as started."""
    var errors = List[LaunchError]()
    errors.append(LaunchError.exit(4))
    errors.append(LaunchError.exit(1))
    errors.append(LaunchError.failed("ended by a signal"))
    errors.append(LaunchError.failed("exit status 5"))
    var whys = lines("exit status 4", "exit status 1", "ended by a signal", "exit status 5")
    for i in range(len(errors)):
        var systemctl = Systemctl(FakeLauncher.failing_with(errors[i]))
        var failed = _stop_err(systemctl, "web.service")
        assert_true(Bool(failed), whys[i])
        assert_true(failed.value() == UnitControlError("systemctl stop -- web.service", whys[i]), whys[i])
        assert_equal(String(failed.value()), "systemctl stop -- web.service failed: " + whys[i])

    var absent = Systemctl(FakeLauncher.failing_with(LaunchError.exit(5)))
    var started = _start_err(absent, "web.service")
    assert_true(Bool(started))
    assert_true(started.value() == UnitControlError("systemctl start -- web.service", "exit status 5"))
    var reload = _reload_err(absent)
    assert_true(Bool(reload))
    assert_true(reload.value() == UnitControlError("systemctl daemon-reload", "exit status 5"))
    assert_false(absent.is_active("web.service"))


def test_a_launch_error_writes_its_text_and_compares_by_value() raises:
    """Proves `LaunchError` writes `exit status <code>` for an exit and the given text for any other end, and two errors are
    equal only when kind and content are. Catches an exit that reads equal to a failure whose text matches."""
    assert_equal(String(LaunchError.exit(3)), "exit status 3")
    assert_equal(String(LaunchError.failed("passed its deadline")), "passed its deadline")
    assert_true(LaunchError.exit(5) == LaunchError.exit(5))
    assert_true(LaunchError.exit(5) != LaunchError.exit(4))
    assert_true(LaunchError.exit(5) != LaunchError.failed("exit status 5"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
