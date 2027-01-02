# =============================================================================
# test_program.mojo -- the built `hostkeeper-coordinator` program, run as a child process
# =============================================================================
#
# Runs //src/hostkeeper_coordinator:hostkeeper-coordinator, staged as this test's data (harness.mojo), so what is asked is what
# the program's `main` wires: its arguments, its output and error streams and its exit status. Every run stops before a database
# or a socket is touched.
#
# What each test proves:
#   * test_the_version: `--version` prints the version line on stdout and nothing on stderr, exit 0.
#   * test_an_unknown_verb_is_a_usage_error: `no-such-verb` is refused on stderr naming it, nothing on stdout, exit 2.
#   * test_a_verb_of_the_file_store_is_refused_by_name: `backup` is refused by name, exit 2.
#   * test_serve_without_its_flags_is_a_usage_error: `serve` alone names the missing required flags, exit 2, with no start.
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator.version import version_line
from hostkeeper_coordinator_e2e import run_coordinator


def test_the_version() raises:
    # Proves: `--version` prints the version line and a line end on stdout, nothing on stderr, exit 0.
    # Catches: a program that takes its version from anywhere but the package, or writes it to the wrong stream.
    var ran = run_coordinator(["--version"])
    assert_equal(ran.out, version_line() + "\n")
    assert_equal(ran.err, "")
    assert_equal(ran.status, 0)


def test_an_unknown_verb_is_a_usage_error() raises:
    # Proves: an unknown verb is refused on stderr, naming it, with nothing on stdout, exit 2.
    # Catches: an argument the program drops before `main_with`, or a usage error that does not reach the exit status.
    var ran = run_coordinator(["no-such-verb"])
    assert_equal(ran.out, "")
    assert_true("no-such-verb" in ran.err, ran.err)
    assert_equal(ran.status, 2)


def test_a_verb_of_the_file_store_is_refused_by_name() raises:
    # Proves: `backup` is refused by name with the exact sentence on stderr, nothing on stdout, exit 2.
    # Catches: a program whose file-store verbs are parsed as unknown subcommands, or that loses the exit status.
    var ran = run_coordinator(["backup", "--out", "/x"])
    assert_equal(ran.out, "")
    assert_equal(
        ran.err,
        "hostkeeper-coordinator: backup is not served by this build: the file store and its verbs stay with the Rust release\n",
    )
    assert_equal(ran.status, 2)


def test_serve_without_its_flags_is_a_usage_error() raises:
    # Proves: `serve` with none of its flags is refused on stderr naming the first required flag, nothing on stdout, exit 2,
    # before any database or socket is touched.
    # Catches: a program that starts a serve without its flags, or prints the refusal on stdout.
    var ran = run_coordinator(["serve"])
    assert_equal(ran.out, "")
    assert_true(ran.err.startswith("error: the following required arguments were not provided:"), ran.err)
    assert_true("--heartbeat-listen <HEARTBEAT_LISTEN>" in ran.err, ran.err)
    assert_equal(ran.status, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
