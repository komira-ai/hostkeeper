# =============================================================================
# test_update_account_run.mojo -- the one call the update account's password goes to: its standard input, and the one line said.
# =============================================================================
#
# The port of the three tests of the update call of crates/hostkeeper-daemon/src/update_account_tests.rs:
# the_password_reaches_the_update_call_on_its_standard_input_alone, a_failing_update_call_names_its_step_and_exit_code_alone and
# a_run_error_of_the_update_call_is_logged_as_its_own_text. The real runner runs a shell script of the scratch directory in the
# place of `softwareupdate`; the Rust ran its own test binary. The line the call says goes to a `KeptSay` (the Rust `Log`).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_daemon_mac.update_account import UpdateAccount
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.stdin_process import FakeStdinRun, StdinError, StdinProcess
from hostkeeper_steps._sys import chmod, geteuid, join, read_file, write_atomic
from hostkeeper_steps.fakes import scratch


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _password() -> List[UInt8]:
    var out = _bytes('Pa ss=w"rd$1\\')
    out.append(UInt8(1))
    return out^


def _account(dir: String) raises -> UpdateAccount:
    var text = _bytes("name=hkupdate\npassword=")
    text.extend(_password())
    text.append(UInt8(ord("\n")))
    write_atomic(dir, "update-account", Span(text))
    chmod(join(dir, "update-account"), 0o600)
    return UpdateAccount.read(join(dir, "update-account"), geteuid())


def _script(dir: String, body: String) raises -> String:
    write_atomic(dir, "program", String("#!/bin/sh\n" + body + "\n").as_bytes())
    chmod(join(dir, "program"), 0o755)
    return join(dir, "program")


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(String(word))
    return out^


# Proves the password reaches the update call on its standard input alone, followed by one newline: the child's arguments are
# exactly those given, its environment is the one variable the runner gives, its standard input is the password and a newline, and
# the one line said is the step and the exit code. Catches the password in an argument or the environment, a missing newline, or a
# line that says more than the step and the code.
def test_the_password_reaches_the_update_call_on_its_standard_input_alone() raises:
    var dir = scratch(test_tmpdir(), "update_account_run_input")
    var account = _account(dir)
    var sink = join(dir, "seen")
    var runner = StdinProcess(_script(dir, 'cat > "$1"; echo "args:$# $2 ${HOME-unset}" >&2'), UInt64(60_000))
    var say = KeptSay()
    var out = account.run(runner, "softwareupdate", _args(sink, "--install"), say)
    assert_equal(out.stderr_text(), "args:2 --install unset\n")
    var expected = _password()
    expected.append(UInt8(ord("\n")))
    assert_equal(String(unsafe_from_utf8=Span(read_file(sink))), String(unsafe_from_utf8=Span(expected)))
    var lines = say.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "softwareupdate: exited with code 0")


# Proves a failing update call names its step and exit code alone, in the error and in the line said, though the child echoed the
# password to both streams. Catches a password in an error or a log line.
def test_a_failing_update_call_names_its_step_and_exit_code_alone() raises:
    var dir = scratch(test_tmpdir(), "update_account_run_fail")
    var account = _account(dir)
    var runner = StdinProcess(_script(dir, "tee /dev/stderr; exit 3"), UInt64(60_000))
    var say = KeptSay()
    var failure = StdinError.spawn("none", "no error")
    try:
        _ = account.run(runner, "softwareupdate", _args("--install"), say)
    except e:
        failure = e^
    assert_equal(failure, StdinError.exit("softwareupdate", 3))
    assert_equal(String(failure), "softwareupdate: the program exited with code 3")
    var lines = say.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "softwareupdate: the program exited with code 3")


# Proves a run error of the update call (a deadline, a program that cannot start) is said as its own text, and the call was given the
# password and a newline. Catches an error not said, or said with more than the error's own text.
def test_a_run_error_of_the_update_call_is_said_as_its_own_text() raises:
    var dir = scratch(test_tmpdir(), "update_account_run_error")
    var account = _account(dir)
    var fake = FakeStdinRun()
    var args = _args("--install")
    fake.then_error(args, StdinError.timed_out("softwareupdate"))
    var say = KeptSay()
    var failure = StdinError.spawn("none", "no error")
    try:
        _ = account.run(fake, "softwareupdate", args, say)
    except e:
        failure = e^
    var lines = say.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "softwareupdate: the program did not finish within its deadline and was killed")
    assert_equal(lines[0], String(failure))
    var calls = fake.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].args, args)
    var expected = _password()
    expected.append(UInt8(ord("\n")))
    assert_equal(String(unsafe_from_utf8=Span(calls[0].input)), String(unsafe_from_utf8=Span(expected)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
