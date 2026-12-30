# =============================================================================
# test_auto_install.mojo -- a Mac's own automatic install of macOS updates is turned off at the start of its daemon, through a
# scripted `defaults`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/auto_install.rs (the_constants_and_arguments_name_the_local_software_update_key,
# a_key_that_is_off_is_only_read, a_key_that_is_on_is_written_false_and_logged, a_key_that_is_absent_is_written_and_logged_as_unset,
# another_value_is_written_over, a_write_that_fails_says_an_error_and_no_change, a_write_that_does_not_run_says_why and
# a_read_that_does_not_run_says_why_and_still_writes). `a_linux_host_runs_nothing` is the daemon's (`mac_start`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.auto_install import (
    Change,
    DEFAULTS,
    DEFAULTS_DEADLINE_SECS,
    DOMAIN,
    KEY,
    at_start,
    line,
    read_args,
    write_args,
)
from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_daemon_mac.testing import calls_text, joined, output
from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl

comptime READ = "read /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates"
comptime WRITE = "write /Library/Preferences/com.apple.SoftwareUpdate AutomaticallyInstallMacOSUpdates -bool false"


def _start(defaults: FakeLaunchctl, said: KeptSay) -> Optional[Change]:
    return at_start(defaults.copy(), said.copy())


def _text(change: Optional[Change]) -> String:
    if change:
        return "Some(" + change.value().from_ + ")"
    return "None"


# Proves the tool, the domain, the key, the deadline and the arguments are those of the Mac's own Software Update preference.
# Catches a start that writes another preference, or with another tool.
def test_the_constants_and_arguments_name_the_local_software_update_key() raises:
    assert_equal(DEFAULTS, "/usr/bin/defaults")
    assert_equal(DOMAIN, "/Library/Preferences/com.apple.SoftwareUpdate")
    assert_equal(KEY, "AutomaticallyInstallMacOSUpdates")
    assert_equal(DEFAULTS_DEADLINE_SECS, 30)
    assert_equal(" ".join(read_args()), READ)
    assert_equal(" ".join(write_args()), WRITE)


# Proves a key that reads 0 is only read: no write, nothing said. Catches a write over a key that is off already.
def test_a_key_that_is_off_is_only_read() raises:
    var defaults = FakeLaunchctl()
    defaults.always(read_args(), LaunchctlOutput.success("0\n"))
    var said = KeptSay()
    assert_equal(_text(_start(defaults, said)), "None")
    assert_equal(calls_text(defaults.calls()), READ + "\n")
    assert_equal(joined(said.lines()), "")


# Proves a key that reads 1 is written false with exactly those arguments, and the line names the value it replaced. Catches a
# write with other arguments, or a line that names the wrong value.
def test_a_key_that_is_on_is_written_false_and_logged() raises:
    var defaults = FakeLaunchctl()
    defaults.always(read_args(), LaunchctlOutput.success("1\n"))
    defaults.always(write_args(), LaunchctlOutput.success(""))
    var said = KeptSay()
    var changed = _start(defaults, said)
    assert_equal(_text(changed), "Some(1)")
    assert_equal(calls_text(defaults.calls()), READ + "\n" + WRITE + "\n")
    assert_equal(joined(said.lines()), "level=info auto_install: AutomaticallyInstallMacOSUpdates was 1, set to 0\n")
    assert_equal(line(changed.value()), said.lines()[0])


# Proves a key that does not exist (`defaults read` exits 1) is written and logged as unset. Catches an absent key left on.
def test_a_key_that_is_absent_is_written_and_logged_as_unset() raises:
    var defaults = FakeLaunchctl()
    defaults.always(read_args(), LaunchctlOutput.exit(1, "The domain/default pair does not exist\n"))
    defaults.always(write_args(), LaunchctlOutput.success(""))
    var said = KeptSay()
    assert_equal(_text(_start(defaults, said)), "Some(unset)")
    assert_equal(calls_text(defaults.calls()), READ + "\n" + WRITE + "\n")
    assert_equal(joined(said.lines()), "level=info auto_install: AutomaticallyInstallMacOSUpdates was unset, set to 0\n")


# Proves any other value, a boolean's spelling included, is written over. Catches a key read as off for a word that is not 0.
def test_another_value_is_written_over() raises:
    var defaults = FakeLaunchctl()
    defaults.always(read_args(), LaunchctlOutput.success("true\n"))
    defaults.always(write_args(), LaunchctlOutput.success(""))
    var said = KeptSay()
    assert_equal(_text(_start(defaults, said)), "Some(true)")
    assert_equal(joined(said.lines()), "level=info auto_install: AutomaticallyInstallMacOSUpdates was true, set to 0\n")


# Proves a write that exits non-zero says the error with the exit code and the error output, and the start reports no change.
# Catches a failed write reported as a change.
def test_a_write_that_fails_says_an_error_and_no_change() raises:
    var defaults = FakeLaunchctl()
    defaults.always(read_args(), LaunchctlOutput.success("1\n"))
    defaults.always(write_args(), output(Optional[Int](77), "", "Must be root\n"))
    var said = KeptSay()
    assert_equal(_text(_start(defaults, said)), "None")
    assert_equal(calls_text(defaults.calls()), READ + "\n" + WRITE + "\n")
    assert_equal(joined(said.lines()), "level=error auto_install: defaults " + String(WRITE) + " ended with Some(77): Must be root\n")


# Proves a write that cannot be started, and one killed at its deadline, say so and report no change. Catches a start that stops,
# or that reports a change it did not make.
def test_a_write_that_does_not_run_says_why() raises:
    var defaults = FakeLaunchctl()
    defaults.always(read_args(), LaunchctlOutput.success("1\n"))
    defaults.then_error(write_args(), LaunchctlError.spawn(WRITE, "No such file or directory"))
    var said = KeptSay()
    assert_equal(_text(_start(defaults, said)), "None")
    assert_equal(
        joined(said.lines()),
        "level=error auto_install: defaults " + String(WRITE) + " did not run: No such file or directory\n",
    )
    var killed = FakeLaunchctl()
    killed.always(read_args(), LaunchctlOutput.success("1\n"))
    killed.then_error(write_args(), LaunchctlError.timed_out(WRITE))
    var again = KeptSay()
    assert_equal(_text(_start(killed, again)), "None")
    assert_equal(
        joined(again.lines()),
        "level=error auto_install: defaults " + String(WRITE) + " did not run: killed at its deadline of 30 seconds\n",
    )


# Proves a read that cannot run says so and the write is still attempted, the state being unknown. Catches a failed read that
# leaves the key on.
def test_a_read_that_does_not_run_says_why_and_still_writes() raises:
    var errors = List[LaunchctlError]()
    errors.append(LaunchctlError.spawn(READ, "No such file or directory"))
    errors.append(LaunchctlError.timed_out(READ))
    var whys = List[String]()
    whys.append("No such file or directory")
    whys.append("killed at its deadline of 30 seconds")
    for i in range(2):
        var defaults = FakeLaunchctl()
        defaults.then_error(read_args(), errors[i].copy())
        defaults.always(write_args(), LaunchctlOutput.success(""))
        var said = KeptSay()
        assert_equal(_text(_start(defaults, said)), "Some(unset)")
        assert_equal(calls_text(defaults.calls()), READ + "\n" + WRITE + "\n")
        assert_equal(
            joined(said.lines()),
            "level=error auto_install: defaults " + String(READ) + " did not run: " + whys[i] + "\n"
            + "level=info auto_install: AutomaticallyInstallMacOSUpdates was unset, set to 0\n",
        )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
