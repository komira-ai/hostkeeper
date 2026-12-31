# =============================================================================
# tool_run.mojo -- running a Mac's program through the `Launchctl` port, and what is said when it does not do what was asked.
# =============================================================================
#
# The port of `run`, `run_ok`, `run_ok_named`, `run_failure` and `exit_failure` of crates/hostkeeper-daemon/src/login_account.rs,
# which the Mac's maintenance modules (`xcode_clt`, the macOS kind of the maintenance hook) use over a `Launchctl` port. A reason
# names the step and never the arguments (they may hold an account name): `what`, then why it did not run or did not exit 0.
#
# Deviations from the Rust:
#   * A failure is the text itself (`raises String`), as the Rust's `Result<_, String>`; the arguments are a `List[String]`.
#   * `run_failure` names a deadline's kind by the `LaunchctlError` the port gave, as the Rust does.
# Not ported: nothing.
# =============================================================================

from hostkeeper_install._text import lines, trim
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlError, LaunchctlOutput


def run_failure(what: String, error: LaunchctlError) -> String:
    """What a program that could not run to its end says: `<what> could not be run: <why>`, or `<what> did not finish within its
    deadline`."""
    if error.kind == LaunchctlError.SPAWN:
        return what + " could not be run: " + error.why
    return what + " did not finish within its deadline"


def exit_failure(what: String, output: LaunchctlOutput, with_stderr: Bool) -> String:
    """What a program that did not exit 0 said: `what`, its exit code and, when `with_stderr`, the first line of its standard
    error; no arguments. `with_stderr` is false for a step whose arguments name an account, since what the tool writes may name it
    too."""
    if not output.code:
        return what + " was ended by a signal"
    var code = String(output.code.value())
    if with_stderr:
        var all = lines(output.stderr_text())
        if len(all) > 0:
            var line = trim(all[0])
            if line.byte_length() > 0:
                return what + " failed with exit code " + code + ": " + line
    return what + " failed with exit code " + code


def run[T: Launchctl](tool: T, what: String, args: List[String]) raises String -> LaunchctlOutput:
    """Runs `tool` with `args`; how it ended, or why it did not run (`run_failure`)."""
    try:
        return tool.run(args)
    except e:
        raise run_failure(what, e)


def run_ok[T: Launchctl](tool: T, what: String, args: List[String]) raises String -> String:
    """`run`, and the program's standard output when it exited 0, else why not (`exit_failure`, with the first line of its standard
    error): for a step whose arguments name no account."""
    var output = run(tool, what, args)
    if output.code and output.code.value() == 0:
        return output.stdout_text()
    raise exit_failure(what, output, True)


def run_ok_named[T: Launchctl](tool: T, what: String, args: List[String]) raises String -> String:
    """`run_ok` for a step whose arguments name an account: its reason is the step and the exit code alone."""
    var output = run(tool, what, args)
    if output.code and output.code.value() == 0:
        return output.stdout_text()
    raise exit_failure(what, output, False)
