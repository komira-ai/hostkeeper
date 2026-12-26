# =============================================================================
# test_program.mojo -- the built `hk` program, run as a child process
# =============================================================================
#
# Runs //src/hostkeeper_hk:hk, staged as this test's data (harness.mojo), so
# what is asked is what the program's `main` wires: its arguments, its
# output and error streams, its exit status, the real command table, the
# version, and `$HOME`. Nothing here is sent: every run stops before a call.
#
# What each test proves:
#   * test_the_version: `hk --version` prints `hk <VERSION>` on stdout and
#     nothing on stderr, exit 0.
#   * test_no_words_print_the_real_help_on_stderr: `hk` alone prints on
#     stderr, exit 2, the help `hk --help` prints on stdout, exit 0; and that
#     help lists the real table's services (`alerts`, `api-tokens`), not the
#     fixture's.
#   * test_an_unknown_service_is_a_usage_error: `hk no-such-service` says
#     `no service no-such-service` on stderr, exit 2, with nothing on stdout.
#   * test_the_settings_of_home_name_a_missing_token_file: with `$HOME`
#     holding `.hostkeeper/hk.toml` whose `token_file` does not exist,
#     `hk alerts list` takes its endpoint, CA file and token file from that
#     file and refuses the token file by name, exit 2, before any call.
from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_true

from libc.at_calls import at_cwd, fchmodat
from runtime_paths import test_tmpdir

from hostkeeper_hk import VERSION
from hostkeeper_hk_e2e import run_hk


def _home(name: String) raises -> String:
    """An empty home of the test's own, owned by this user."""
    var dir = test_tmpdir() + "/home_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def test_the_version() raises:
    # Catches a program that takes its version from anywhere but the
    # package's VERSION, or writes it to the wrong stream.
    var ran = run_hk(["--version"], _home("version"))
    assert_equal(ran.out, "hk " + String(VERSION) + "\n")
    assert_equal(ran.err, "")
    assert_equal(ran.status, 0)


def test_no_words_print_the_real_help_on_stderr() raises:
    # Catches a program built with the fixture's table, or one whose stdout
    # and stderr are swapped or whose exit status is lost.
    var home = _home("help")
    var help = run_hk(["--help"], home)
    assert_equal(help.status, 0)
    assert_equal(help.err, "")
    assert_true("\n  alerts" in help.out, help.out)
    assert_true("\n  api-tokens" in help.out, help.out)
    assert_true("gadgets" not in help.out, help.out)
    var bare = run_hk(List[String](), home)
    assert_equal(bare.out, "")
    assert_equal(bare.err, help.out)
    assert_equal(bare.status, 2)


def test_an_unknown_service_is_a_usage_error() raises:
    # Catches an argument the program drops before `run`, or a usage error
    # that does not reach the exit status.
    var ran = run_hk(["no-such-service"], _home("unknown"))
    assert_equal(ran.out, "")
    assert_equal(ran.err, "hk: no service no-such-service; 'hk --help' lists them\n")
    assert_equal(ran.status, 2)


def test_the_settings_of_home_name_a_missing_token_file() raises:
    # Catches a program that does not pass `$HOME` (the call would stop at
    # `a call needs --endpoint`), or reads a missing token as an empty one.
    var home = _home("settings")
    var dir = home + "/.hostkeeper"
    makedirs(dir, exist_ok=True)
    fchmodat(at_cwd(), dir, 0o700)
    var ca = home + "/ca.pem"
    with open(ca, "w") as f:
        f.write("not read: the call stops at the token\n")
    var token = home + "/no-such-token"
    var file = dir + "/hk.toml"
    with open(file, "w") as f:
        f.write(
            'endpoint = "https://coordinator.example"\nca_file = "' + ca
            + '"\ntoken_file = "' + token + '"\n'
        )
    fchmodat(at_cwd(), file, 0o600)
    var ran = run_hk(["alerts", "list"], home)
    assert_equal(ran.out, "")
    assert_equal(ran.err, "hk: cannot read the mode of --token-file " + token + "\n")
    assert_equal(ran.status, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
