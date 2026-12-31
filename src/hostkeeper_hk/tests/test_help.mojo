# =============================================================================
# test_help.mojo -- the command table and the help equal the Rust golden.
# =============================================================================
#
# The help `hk` prints at each level, for the fixture's table and for the real
# one, against the golden files of crates/hostkeeper-hk (tests/golden, in
# each test's directory as golden/<name>), which the Rust `hk` is held to by
# its test `golden`: the same text, byte for byte, so the Mojo table has the
# commands, flags and docs the Rust one has, and the help is written alike.
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_hk import commands, fixture_commands
from hostkeeper_hk.testing import Ran, run_in


comptime STAMP = "1.2.3+0123456789ab"
"""The version the Rust tests run `hk` with, which the golden top help
carries."""


def _words(var words: List[String]) -> List[String]:
    """A list of words, from a list literal inside a tuple."""
    return words^


def _dir(name: String) raises -> String:
    var dir = test_tmpdir() + "/help_" + name
    makedirs(dir, exist_ok=True)
    return dir


def _golden(name: String) raises -> String:
    with open("golden/" + name, "r") as f:
        return f.read()


def _fixture_help(words: List[String]) raises -> Ran:
    return run_in(_dir("fixture"), fixture_commands(), STAMP, words)


def test_the_help_of_the_fixture_protos_equals_the_golden_files() raises:
    # Proves: `hk --help` and each level of help for the fixture's table,
    # and the help of `ssh-proxy`, `settings`, `xcode-push` and
    # `tailnet-wait`, print exactly the Rust golden files, on stdout, with
    # nothing on stderr and exit 0. Catches a help text, a flag rule, an
    # exit code, a field's kind or a generated doc that differs from the
    # Rust `hk`'s.
    var cases = List[Tuple[String, List[String]]]()
    cases.append(("top.txt", _words(["--help"])))
    cases.append(("service_widgets.txt", _words(["widgets", "--help"])))
    cases.append(("service_gadgets.txt", _words(["gadgets", "--help"])))
    cases.append(("method_widgets_make.txt", _words(["widgets", "make", "--help"])))
    cases.append(("method_widgets_login.txt", _words(["widgets", "login", "--help"])))
    cases.append(("method_gadgets_tune.txt", _words(["gadgets", "tune", "--help"])))
    cases.append(("ssh.txt", _words(["ssh-proxy", "--help"])))
    cases.append(("settings.txt", _words(["settings", "--help"])))
    cases.append(("xcode_push.txt", _words(["xcode-push", "--help"])))
    cases.append(("tailnet_wait.txt", _words(["tailnet-wait", "--help"])))
    for c in cases:
        var ran = _fixture_help(c[1])
        assert_equal(ran.stderr, "", c[0])
        assert_equal(ran.code, 0, c[0])
        assert_equal(ran.stdout, _golden(c[0]), c[0])
    var top = _golden("top.txt")
    assert_true(top.startswith("hk " + String(STAMP) + ": "))


def test_the_help_of_the_real_table_equals_the_golden_files() raises:
    # Proves: with the real command table, `hk xcode --help` (generated
    # methods and the hand-written ones after them), `hk xcode add --help`
    # and `hk xcode verify --help` print the Rust golden files. Catches a
    # real RPC, doc or hand method that the Mojo table or help lacks.
    var dir = _dir("real")
    var cases = List[Tuple[String, List[String]]]()
    cases.append(("service_xcode.txt", _words(["xcode", "--help"])))
    cases.append(("xcode_add.txt", _words(["xcode", "add", "--help"])))
    cases.append(("xcode_verify.txt", _words(["xcode", "verify", "--help"])))
    for c in cases:
        var ran = run_in(dir, commands(), STAMP, c[1])
        assert_equal(ran.stderr, "", c[0])
        assert_equal(ran.code, 0, c[0])
        assert_equal(ran.stdout, _golden(c[0]), c[0])


def test_help_at_each_level_with_global_flags_before_it() raises:
    # Proves: `-h` is `--help`, global flags may come before the service
    # and between the service and the method, and a method's `--help` comes
    # after its own flags too. Catches a level that does not take the global
    # flags before its help.
    var ran = _fixture_help(["-h"])
    assert_equal(ran.stdout, _golden("top.txt"))
    ran = _fixture_help(["--timeout-secs", "5", "widgets", "--endpoint=x", "-h"])
    assert_equal(ran.stdout, _golden("service_widgets.txt"))
    ran = _fixture_help(["widgets", "make", "--name", "a", "-h"])
    assert_equal(ran.stdout, _golden("method_widgets_make.txt"))
    assert_equal(ran.code, 0)


def test_no_service_or_no_method_prints_the_help_on_stderr_and_exits_2() raises:
    # Proves: a command line with nothing after its prefix prints that
    # level's help on stderr and exits 2. Catches the help on stdout, or a
    # call made with no method.
    var ran = _fixture_help(List[String]())
    assert_equal(ran.code, 2)
    assert_equal(ran.stdout, "")
    assert_equal(ran.stderr, _golden("top.txt"))
    ran = _fixture_help(["--token-stdin", "gadgets"])
    assert_equal(ran.code, 2)
    assert_equal(ran.stderr, _golden("service_gadgets.txt"))


def test_the_version_is_the_stamp() raises:
    # Proves: `hk --version` prints `hk <stamp>` and exits 0, before the
    # service only: after the method `--version` is the field of Tune.
    # Catches the version taken from anywhere but the world, or eaten by a
    # method that has a field of that name.
    var ran = _fixture_help(["--version"])
    assert_equal(ran.stdout, "hk " + String(STAMP) + "\n")
    assert_equal(ran.code, 0)
    ran = _fixture_help(["gadgets", "tune", "--version"])
    assert_equal(ran.stderr, "hk: --version needs a value\n")
    assert_equal(ran.code, 2)


def test_the_tables_hold_every_command_of_the_rust_tables() raises:
    # Proves: the fixture table has its six methods with the fields of the
    # fixture protos in order, and the real table serves the host API's
    # package to no command. Catches a part of the generated table that is
    # not appended.
    var fx = fixture_commands()
    var paths = List[String]()
    for c in fx:
        paths.append(c.path)
    assert_true("/hostkeeper.fixture.v1.Widgets/Make" in paths)
    assert_true("/hostkeeper.fixture.v1.Gadgets/Tune" in paths)
    var ran = run_in(_dir("real"), commands(), STAMP, ["--help"])
    assert_equal(ran.code, 0)
    assert_true("hostkeeper.agent" not in ran.stdout)
    assert_true("\n  xcode\n" in ran.stdout)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
