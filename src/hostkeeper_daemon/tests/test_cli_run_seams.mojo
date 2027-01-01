# =============================================================================
# test_cli_run_seams.mojo -- what `hostkeeper` does with a command line that is wrong, that is the maintenance hook, or that is
# a daemon that cannot start: the exit status and the text on each stream.
# =============================================================================
#
# The port of the behaviour of `run_from`, `run_with` and `exit_status` of crates/hostkeeper-daemon/src/cli.rs that the Rust
# tests reach through the binary (`cli_removed_verbs.rs` and `startup.rs` check the status of a refused line and of a daemon whose
# config is missing; `maintenance_hook_params.rs` runs the hook, whose steps `test_cli_hook_run` and `test_maintenance_hook_host`
# run here).
#
# Not ported: the Mac's paths.
#
# Deviations from the Rust:
#   * `cli::run_from` takes the exec as a `PackagedExec`; the exec of these tests is `RecordedExec`, which runs nothing and
#     records the argv it is asked for.
#   * `maintenance-hook` is run by `maintenance_hook_host.hook_main`; it is never exec'd into `current`, as the Rust: only `daemon` is.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import lstat

from hostkeeper_daemon.cli import run, run_from, run_with
from hostkeeper_daemon.cli_notify import SystemdVars
from hostkeeper_daemon.cli_parse import parse
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_cli import RecordedExec, line, refused
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_maintenance.testing_hook import failed


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# Proves a line `run_from` cannot parse prints its error to standard error and exits 2 with nothing on standard output and no exec,
# and a line that asks for help prints it to standard output and exits 0. Catches a wrong line that goes on to run, and a status
# that is not clap's.
def test_a_wrong_line_is_printed_and_exits_with_the_usage_status() raises:
    var exec = RecordedExec()
    var streams = Streams.captured()
    var packaged = List[String]()
    packaged.append("/usr/bin/hostkeeper")
    var code = run_from(
        line(_words("bogus")), "/usr/bin/hostkeeper", packaged, SystemdVars.none(), exec, streams
    )
    assert_equal(Int(code), 2)
    assert_equal(streams.out.text(), "")
    assert_equal(streams.err.text(), String(refused(_words("bogus"))))
    assert_equal(len(exec.calls()), 0)
    var helped = Streams.captured()
    var ok = run_from(line(_words("--help")), "/usr/bin/hostkeeper", packaged, SystemdVars.none(), exec, helped)
    assert_equal(Int(ok), 0)
    assert_equal(helped.out.text(), String(refused(_words("--help"))))
    assert_equal(helped.err.text(), "")
    assert_equal(len(exec.calls()), 0)


# Proves `maintenance-hook` is run by the binary and not handed to `current`: a hook line over a parameters file that is not there is
# read as the hook reads it (`params_invalid`, naming the file and why), on standard output as the contract's one line with the
# failure status, nothing on standard error, whether it is run from a parsed line, from `run_from` (which execs nothing for it) or
# through `run_with`. Catches a hook that is exec'd into another binary, one that says its report on standard error, or one that
# exits 0 without reading its parameters.
def test_the_maintenance_hook_is_run_here_and_reports_on_standard_output() raises:
    var scratch = Scratch.new("cli-run-seams-hook")
    var missing = scratch.join("params.json")
    var hook = _words("maintenance-hook", "verify", "--params", missing)
    var expected = (
        failed(
            "params_invalid",
            "the parameters could not be read: " + missing + ": No such file or directory (os error 2)",
        ).line
        + "\n"
    )
    var parsed = Streams.captured()
    var code = run(parse(line(hook)), parsed)
    assert_equal(Int(code), EXIT_FAILED)
    assert_equal(parsed.out.text(), expected)
    assert_equal(parsed.err.text(), "")
    var exec = RecordedExec()
    var from_main = Streams.captured()
    var packaged = List[String]()
    packaged.append("/usr/bin/hostkeeper")
    var status = run_from(line(hook), "/usr/bin/hostkeeper", packaged, SystemdVars.none(), exec, from_main)
    assert_equal(Int(status), EXIT_FAILED)
    assert_equal(from_main.out.text(), expected)
    assert_equal(from_main.err.text(), "")
    assert_equal(len(exec.calls()), 0)
    var through = Streams.captured()
    assert_equal(Int(run_with(parse(line(hook)), SystemdVars.none(), through)), EXIT_FAILED)
    assert_equal(through.out.text(), expected)
    assert_equal(through.err.text(), "")
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here


# Proves a daemon whose config is not there says so on standard error as `hostkeeper daemon: <the start error>` and exits with the
# config error's status, nothing on standard output, and makes no state directory. Catches a start error that is said without its
# prefix, or exits with another status.
def test_a_daemon_that_cannot_start_says_why_and_exits_with_the_errors_status() raises:
    var scratch = Scratch.new("cli-run-seams-daemon")
    var missing = scratch.join("missing.toml")
    var state = scratch.join("state")
    var args = _words("--config", missing, "--state-dir", state, "--packages-dir", scratch.join("packages"))
    var words = _words("daemon")
    words.extend(args.copy())
    var expected = missing + ": the daemon config is not a file the host trusts: No such file or directory (os error 2)"
    var streams = Streams.captured()
    var code = run(parse(line(words)), streams)
    assert_equal(Int(code), EXIT_CONFIG)
    # A Mac makes its daemon config from the managed preferences, whatever `--config` names: the same status, and its own text.
    comptime if CompilationTarget.is_macos():
        assert_true(
            streams.err.text().startswith("hostkeeper daemon: the daemon config is not made from the managed preferences: "),
            msg=streams.err.text(),
        )
    else:
        assert_equal(streams.err.text(), "hostkeeper daemon: " + expected + "\n")
    assert_equal(streams.out.text(), "")
    assert_false(Bool(lstat(state)))
    assert_true(scratch.path.byte_length() > 0)
    _ = scratch.path  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
