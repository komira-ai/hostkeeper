# =============================================================================
# test_tool_run.mojo -- running a Mac's program through the `Launchctl` port, and the reasons a program that did not do what was
# asked gives.
# =============================================================================
#
# The reasons of `run`, `run_ok`, `run_ok_named` and `exit_failure` of crates/hostkeeper-daemon/src/login_account.rs, by equality:
# each names the step and an exit code, never an argument.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_mac.testing import output
from hostkeeper_daemon_mac.tool_run import exit_failure, run, run_failure, run_ok, run_ok_named
from hostkeeper_launchd.launchctl import LaunchctlError, LaunchctlOutput
from hostkeeper_launchd.testing import FakeLaunchctl, words


# Proves a program that did not run to its end is said by its step and why: its spawn error's words, or its deadline. Catches a
# reason that names the arguments, which may hold an account name.
def test_a_program_that_did_not_run_is_said_by_its_step() raises:
    assert_equal(run_failure("dscl read", LaunchctlError.spawn("-read x", "No such file")), "dscl read could not be run: No such file")
    assert_equal(run_failure("dscl read", LaunchctlError.timed_out("-read x")), "dscl read did not finish within its deadline")


# Proves an exit is said by its code, with the first line of standard error only when asked for, and a run ended by a signal says so.
# Catches a second line of error output, or an account name from the error output, in a reason.
def test_an_exit_is_said_by_its_code_and_the_first_line_of_its_error_output_when_asked() raises:
    var out = output(Optional[Int](3), "", "  first line  \nsecond line\n")
    assert_equal(exit_failure("step", out, True), "step failed with exit code 3: first line")
    assert_equal(exit_failure("step", out, False), "step failed with exit code 3")
    assert_equal(exit_failure("step", output(Optional[Int](4), "", "\n"), True), "step failed with exit code 4")
    assert_equal(exit_failure("step", output(Optional[Int](), "", "x"), True), "step was ended by a signal")


# Proves `run` gives how a program ended and fails with the reason of one that did not run. Catches a failure to run taken for an exit.
def test_run_gives_the_end_or_the_reason() raises:
    var fake = FakeLaunchctl()
    fake.then(words("-x"), LaunchctlOutput.exit(5, "e"))
    fake.then_error(words("-y"), LaunchctlError.timed_out("-y"))
    assert_equal(run(fake, "step", words("-x")).code.value(), 5)
    var failed = String()
    try:
        _ = run(fake, "step", words("-y"))
    except e:
        failed = e^
    assert_equal(failed, "step did not finish within its deadline")


# Proves `run_ok` gives the standard output of an exit 0 and the reason, with the error line, of anything else; `run_ok_named` the
# reason with the code alone. Catches an exit 1 taken for a success, or an account name in the named form.
def test_run_ok_and_run_ok_named_give_the_output_or_the_reason() raises:
    var fake = FakeLaunchctl()
    fake.always(words("ok"), LaunchctlOutput.success("fine\n"))
    fake.always(words("bad"), LaunchctlOutput.exit(1, "who: hkupdate\n"))
    fake.always(words("sig"), output(Optional[Int](), "", ""))
    assert_equal(run_ok(fake, "step", words("ok")), "fine\n")
    assert_equal(run_ok_named(fake, "step", words("ok")), "fine\n")
    var failed = String()
    try:
        _ = run_ok(fake, "step", words("bad"))
    except e:
        failed = e^
    assert_equal(failed, "step failed with exit code 1: who: hkupdate")
    try:
        _ = run_ok_named(fake, "step", words("bad"))
    except e:
        failed = e^
    assert_equal(failed, "step failed with exit code 1")
    try:
        _ = run_ok(fake, "step", words("sig"))
    except e:
        failed = e^
    assert_equal(failed, "step was ended by a signal")
    try:
        _ = run_ok(fake, "step", words("unscripted"))
    except e:
        failed = e^
    assert_equal(failed, "step could not be run: the fake has no answer")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
