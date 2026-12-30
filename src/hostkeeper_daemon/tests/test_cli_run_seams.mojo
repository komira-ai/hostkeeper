# =============================================================================
# test_cli_run_seams.mojo -- what `hostkeeper` does with a command line that is wrong, that is the maintenance hook, or that is
# a daemon that cannot start: the exit status and the text on each stream.
# =============================================================================
#
# The port of the behaviour of `run_from`, `run_with` and `exit_status` of crates/hostkeeper-daemon/src/cli.rs that the Rust
# tests reach through the binary (`cli_removed_verbs.rs` and `startup.rs` check the status of a refused line and of a daemon whose
# config is missing; `maintenance_hook_params.rs` runs the hook, which is step H22's here).
#
# Not ported: running the hook's steps (step H22); the Mac's paths.
#
# Deviations from the Rust:
#   * `cli::run_from` takes the exec as a `PackagedExec`; the exec of these tests is `RecordedExec`, which runs nothing and
#     records the argv it is asked for.
#   * `maintenance-hook` is a seam in this build: it says `not_implemented` on standard error and exits with the failure status.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import lstat

from hostkeeper_daemon.cli import HOOK_NOT_IMPLEMENTED, maintenance_hook_seam, run, run_from, run_with
from hostkeeper_daemon.cli_notify import SystemdVars
from hostkeeper_daemon.cli_parse import parse
from hostkeeper_daemon.local_args import HookArgs
from hostkeeper_daemon.settings import EXIT_CONFIG, EXIT_FAILED
from hostkeeper_daemon.start import load_config
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.testing_cli import RecordedExec, line, refused, settings_of
from hostkeeper_daemon.testing_scratch import Scratch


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


# Proves `maintenance-hook` is answered `not_implemented` on standard error with the failure status and nothing on standard output,
# whether it is run from a parsed line, from `run_from` (which does not exec it), or through `maintenance_hook_seam` with its
# arguments. Catches a hook that exits 0 without running, or one that is handed to `current`.
def test_the_maintenance_hook_is_a_seam_that_exits_with_the_failure_status() raises:
    var hook = _words("maintenance-hook", "prepare", "--params", "-")
    var parsed = Streams.captured()
    var code = run(parse(line(hook)), parsed)
    assert_equal(Int(code), EXIT_FAILED)
    assert_equal(parsed.err.text(), String(HOOK_NOT_IMPLEMENTED))
    assert_equal(parsed.out.text(), "")
    var exec = RecordedExec()
    var from_main = Streams.captured()
    var packaged = List[String]()
    packaged.append("/usr/bin/hostkeeper")
    var status = run_from(line(hook), "/usr/bin/hostkeeper", packaged, SystemdVars.none(), exec, from_main)
    assert_equal(Int(status), EXIT_FAILED)
    assert_equal(from_main.err.text(), String(HOOK_NOT_IMPLEMENTED))
    assert_equal(len(exec.calls()), 0)
    var direct = Streams.captured()
    var seam = maintenance_hook_seam(HookArgs("verify", "-", 300), direct)
    assert_equal(Int(seam), EXIT_FAILED)
    assert_equal(direct.err.text(), "hostkeeper maintenance-hook: not_implemented: this build runs no maintenance step\n")
    assert_equal(direct.out.text(), "")
    var through = Streams.captured()
    assert_equal(Int(run_with(parse(line(hook)), SystemdVars.none(), through)), EXIT_FAILED)
    assert_equal(through.err.text(), String(HOOK_NOT_IMPLEMENTED))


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
    var expected = String()
    var settings = settings_of(args)
    try:
        _ = load_config(settings)
    except failed:
        expected = String(failed)
    assert_true(expected.byte_length() > 0)
    var streams = Streams.captured()
    var code = run(parse(line(words)), streams)
    assert_equal(Int(code), EXIT_CONFIG)
    assert_equal(streams.err.text(), "hostkeeper daemon: " + expected + "\n")
    assert_equal(streams.out.text(), "")
    assert_false(Bool(lstat(state)))
    assert_true(scratch.path.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
