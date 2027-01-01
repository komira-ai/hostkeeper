# =============================================================================
# test_keep_awake.mojo -- a Mac that builds never sleeps: the power settings the start of a Mac's daemon makes, computed from the
# output of `pmset -g custom` and made through a scripted `pmset`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/keep_awake.rs, every test of it but the one of a host that is not a Mac, which is the
# daemon's (`mac_start`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.keep_awake import (
    Change,
    PMSET,
    PMSET_DEADLINE_SECS,
    args,
    at_start,
    plan,
    read_args,
    wanted,
)
from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_daemon_mac.testing import calls_text, daemon_config, joined, output
from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl

comptime STUDIO_FACTORY = """AC Power:
 lowpowermode         0
 powermode            0
 womp                 1
 networkoversleep     0
 sleep                1
 Sleep On Power Button 1
 ttyskeepawake        1
 hibernatemode        0
 disksleep            10
 displaysleep         10
 standbydelayhigh     86400
 standby              1
 powernap             1
 autopoweroffdelay    259200
 autopoweroff         1
 highstandbythreshold 50
 standbydelaylow      10800
 autorestart          0
"""

comptime STUDIO_SET = """AC Power:
 lowpowermode         0
 powermode            0
 womp                 1
 networkoversleep     0
 sleep                0
 Sleep On Power Button 1
 ttyskeepawake        1
 hibernatemode        0
 disksleep            0
 displaysleep         10
 standbydelayhigh     86400
 standby              0
 powernap             0
 autopoweroffdelay    259200
 autopoweroff         0
 highstandbythreshold 50
 standbydelaylow      10800
 autorestart          1
"""

comptime NOTEBOOK = """Battery Power:
 lowpowermode         0
 powermode            0
 womp                 0
 sleep                1
 disksleep            10
 displaysleep         2
 standby              0
 powernap             0
 autopoweroff         0
 autorestart          1
AC Power:
 lowpowermode         0
 powermode            0
 womp                 1
 sleep                0
 disksleep            0
 displaysleep         10
 standby              0
 powernap             0
 autopoweroff         0
 autorestart          1
"""


def _changes(found: List[Change]) -> String:
    """The changes written one to a line, as `key from to`."""
    var out = String()
    for change in found:
        out += change.key + " " + change.from_ + " " + String(change.to) + "\n"
    return out^


def _command(changes: List[Change]) raises -> String:
    """The words of the one command that makes `changes`."""
    return " ".join(args(changes).value())


def _start(keep_awake: Bool, pmset: FakeLaunchctl, said: KeptSay) raises -> List[Change]:
    return at_start(daemon_config(keep_awake), pmset.copy(), said.copy())


# Proves the wanted settings are those of a build Mac, in order, and the read is `-g custom`. Catches a setting dropped or changed
# in value.
def test_the_wanted_settings_are_those_of_a_build_mac() raises:
    var text = String()
    for want in wanted():
        text += want.key + "=" + String(want.value) + " "
    assert_equal(text, "sleep=0 disksleep=0 standby=0 autopoweroff=0 powernap=0 autorestart=1 womp=1 ")
    assert_equal(" ".join(read_args()), "-g custom")
    assert_equal(PMSET, "/usr/bin/pmset")
    assert_equal(PMSET_DEADLINE_SECS, 30)


# Proves a Mac Studio as Apple ships it gets one command that sets what differs: womp is 1 already and is left out, so is
# displaysleep. Catches a setting set that is right, or a display kept awake.
def test_a_factory_mac_studio_gets_one_pmset_command_for_what_differs() raises:
    var changes = plan(STUDIO_FACTORY)
    assert_equal(
        _changes(changes),
        "sleep 1 0\ndisksleep 10 0\nstandby 1 0\nautopoweroff 1 0\npowernap 1 0\nautorestart 0 1\n",
    )
    assert_equal(_command(changes), "-a sleep 0 disksleep 0 standby 0 autopoweroff 0 powernap 0 autorestart 1")


# Proves a Mac that is set already has nothing to change, so no command is made. Catches a command for a Mac that is right.
def test_a_mac_that_is_set_gets_no_command() raises:
    assert_equal(len(plan(STUDIO_SET)), 0)
    assert_false(Bool(args(List[Change]())))


# Proves a key is matched by its whole first word: `Sleep On Power Button`, `autopoweroffdelay`, `displaysleep` and `sleepx` are
# other settings than the wanted ones. Catches a key matched by its prefix.
def test_a_key_is_matched_by_its_whole_first_word() raises:
    var text = "AC Power:\n Sleep On Power Button 7\n autopoweroffdelay 9\n displaysleep 3\n sleepx 5\n sleep 0\n"
    assert_equal(len(plan(text)), 0)


# Proves a setting the machine does not list is not set. Catches a command for a setting a Mac does not have.
def test_a_setting_the_host_does_not_list_is_not_set() raises:
    assert_equal(_changes(plan("AC Power:\n sleep 1\n womp 1\n")), "sleep 1 0\n")
    assert_equal(len(plan("")), 0)
    assert_equal(len(plan("not pmset output at all\n")), 0)


# Proves with two power sources one that differs is enough: the change names its value, and `-a` sets both. Catches a notebook's
# battery settings left unset.
def test_a_power_source_that_differs_is_changed_for_all() raises:
    var changes = plan(NOTEBOOK)
    assert_equal(_changes(changes), "sleep 1 0\ndisksleep 10 0\nwomp 0 1\n")
    assert_equal(_command(changes), "-a sleep 0 disksleep 0 womp 1")


# Proves a note after a value is not read as part of it, and a value that is not a number, or a key with none, is changed. Catches
# a value `0 (prevented by powerd)` set again, or an `n/a` left.
def test_a_note_is_ignored_and_a_value_that_is_not_a_number_is_changed() raises:
    assert_equal(len(plan("AC Power:\n sleep 0 (prevented by powerd)\n")), 0)
    assert_equal(_changes(plan("AC Power:\n sleep n/a\n disksleep\n")), "sleep n/a 0\ndisksleep  0\n")
    assert_equal(len(plan("AC Power:\n sleep +0\n disksleep 00\n")), 0)
    assert_equal(_changes(plan("AC Power:\n sleep 4294967296\n")), "sleep 4294967296 0\n")


# Proves a line that is not indented is a power source's name, never a setting. Catches a header line read as a setting.
def test_an_unindented_line_is_not_a_setting() raises:
    assert_equal(len(plan("sleep 1\nAC Power:\n")), 0)


# Proves the log line of a change names the key, what it was and what it is set to. Catches a line that names the wrong value.
def test_a_change_logs_its_key_and_both_values() raises:
    assert_equal(Change("sleep", "1", 0).line(), "level=info keep_awake: pmset sleep was 1, set to 0")


# Proves the start on a factory Mac reads the settings, makes them with one command and logs each change once. Catches a change
# made twice, or never said.
def test_the_start_reads_then_sets_what_differs_and_logs_each_change() raises:
    var pmset = FakeLaunchctl()
    pmset.always(read_args(), LaunchctlOutput.success(STUDIO_FACTORY))
    var command = args(plan(STUDIO_FACTORY)).value().copy()
    pmset.always(command, LaunchctlOutput.success(""))
    var said = KeptSay()
    var changes = _start(True, pmset, said)
    assert_equal(_changes(changes), _changes(plan(STUDIO_FACTORY)))
    assert_equal(calls_text(pmset.calls()), "-g custom\n" + " ".join(command) + "\n")
    assert_equal(
        joined(said.lines()),
        "level=info keep_awake: pmset sleep was 1, set to 0\n"
        + "level=info keep_awake: pmset disksleep was 10, set to 0\n"
        + "level=info keep_awake: pmset standby was 1, set to 0\n"
        + "level=info keep_awake: pmset autopoweroff was 1, set to 0\n"
        + "level=info keep_awake: pmset powernap was 1, set to 0\n"
        + "level=info keep_awake: pmset autorestart was 0, set to 1\n",
    )


# Proves the start of a set Mac runs no command and says nothing. Catches a command or a line for a Mac that is right.
def test_the_start_of_a_set_mac_runs_no_command_and_says_nothing() raises:
    var pmset = FakeLaunchctl()
    pmset.always(read_args(), LaunchctlOutput.success(STUDIO_SET))
    var said = KeptSay()
    assert_equal(len(_start(True, pmset, said)), 0)
    assert_equal(calls_text(pmset.calls()), "-g custom\n")
    assert_equal(joined(said.lines()), "")


# Proves with `keep_awake` off the Mac's power settings are not read or set, and the start says so once. Catches a setting made
# against the config.
def test_with_keep_awake_off_no_pmset_runs() raises:
    var pmset = FakeLaunchctl()
    var said = KeptSay()
    assert_equal(len(_start(False, pmset, said)), 0)
    assert_equal(len(pmset.calls()), 0)
    assert_equal(
        joined(said.lines()), "level=info keep_awake: is off in the config; the power settings are not touched\n"
    )


# Proves a `pmset -g custom` that cannot run, or that ends with a failure, is logged as an error and nothing is set. Catches a
# failed read taken for settings.
def test_a_read_that_fails_is_logged_and_nothing_is_set() raises:
    var pmset = FakeLaunchctl()
    var said = KeptSay()
    assert_equal(len(_start(True, pmset, said)), 0)
    assert_equal(calls_text(pmset.calls()), "-g custom\n")
    assert_equal(
        joined(said.lines()), "level=error keep_awake: pmset -g custom did not run: the fake has no answer\n"
    )
    var failing = FakeLaunchctl()
    failing.always(read_args(), LaunchctlOutput.exit(1, "pmset: no\n"))
    var again = KeptSay()
    assert_equal(len(_start(True, failing, again)), 0)
    assert_equal(calls_text(failing.calls()), "-g custom\n")
    assert_equal(joined(again.lines()), "level=error keep_awake: pmset -g custom ended with Some(1): pmset: no\n")


# Proves a command that cannot run, or that ends with a failure, logs the error and no change: the settings are not said to be
# made. Catches a failed command reported as made.
def test_a_set_that_fails_logs_an_error_and_no_change() raises:
    var command = " ".join(args(plan(STUDIO_FACTORY)).value())
    var pmset = FakeLaunchctl()
    pmset.always(read_args(), LaunchctlOutput.success(STUDIO_FACTORY))
    var said = KeptSay()
    assert_equal(len(_start(True, pmset, said)), 0)
    assert_equal(calls_text(pmset.calls()), "-g custom\n" + command + "\n")
    assert_equal(
        joined(said.lines()), "level=error keep_awake: pmset " + command + " did not run: the fake has no answer\n"
    )
    var failing = FakeLaunchctl()
    failing.always(read_args(), LaunchctlOutput.success(STUDIO_FACTORY))
    failing.always(args(plan(STUDIO_FACTORY)).value().copy(), output(Optional[Int](77), "", "Must be root\n"))
    var again = KeptSay()
    assert_equal(len(_start(True, failing, again)), 0)
    assert_equal(
        joined(again.lines()), "level=error keep_awake: pmset " + command + " ended with Some(77): Must be root\n"
    )


# Proves a `pmset` that is killed at its deadline is logged with the deadline, for the read and for the command that sets. Catches
# a kill said as a spawn failure.
def test_a_pmset_killed_at_its_deadline_says_so() raises:
    var killed = "killed at its deadline of 30 seconds"
    var pmset = FakeLaunchctl()
    pmset.then_error(read_args(), LaunchctlError.timed_out("-g custom"))
    var said = KeptSay()
    assert_equal(len(_start(True, pmset, said)), 0)
    assert_equal(joined(said.lines()), "level=error keep_awake: pmset -g custom did not run: " + String(killed) + "\n")
    var command = args(plan(STUDIO_FACTORY)).value().copy()
    var second = FakeLaunchctl()
    second.always(read_args(), LaunchctlOutput.success(STUDIO_FACTORY))
    second.then_error(command, LaunchctlError.timed_out(" ".join(command)))
    var again = KeptSay()
    assert_equal(len(_start(True, second, again)), 0)
    assert_equal(
        joined(again.lines()), "level=error keep_awake: pmset " + " ".join(command) + " did not run: " + String(killed) + "\n"
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
