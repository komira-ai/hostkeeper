# =============================================================================
# test_cli_help_text_paths.mojo -- which help text `help_of` gives for which command and which flag, and the version line.
# =============================================================================
#
# The Rust has no test of its own for this: clap picks the text, and the Rust tests pin goldens under
# crates/hostkeeper-daemon/tests/fixtures/shared/cli. These are behaviour tests of the Mojo table that stands for clap's choice.
#
# Not ported: the golden equality of every text against the shared files is a test of its own, not here.
#
# Deviations from the Rust: there is no clap; `help_of(path, long)` is `render_long_help()` for `long` and `render_help()` else.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.cli_help_text import (
    HELP_ACTIVATE_LONG,
    HELP_ACTIVATE_SHORT,
    HELP_DAEMON_LONG,
    HELP_DAEMON_SHORT,
    HELP_HOOK_LONG,
    HELP_HOOK_SHORT,
    HELP_PIN_LONG,
    HELP_PIN_SHORT,
    HELP_RENEW_LONG,
    HELP_RENEW_SHORT,
    HELP_TOP_LONG,
    HELP_TOP_SHORT,
    HELP_UNPIN_LONG,
    HELP_UNPIN_SHORT,
    help_of,
    version_line,
)
from hostkeeper_daemon.stamp import version


def _path(*names: String) -> List[String]:
    """The names as a help path."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


# Proves each command's path gives that command's long help for `long` and its short help else, and that the two differ: the
# hook, `activate`, `pin`, `unpin` and `renew` (the daemon's and the program's are pinned too). Catches a command answered another
# command's help, or its long help where the short was asked.
def test_each_command_has_its_own_long_and_short_help() raises:
    assert_equal(help_of(_path("daemon"), True), String(HELP_DAEMON_LONG))
    assert_equal(help_of(_path("daemon"), False), String(HELP_DAEMON_SHORT))
    assert_equal(help_of(_path("maintenance-hook"), True), String(HELP_HOOK_LONG))
    assert_equal(help_of(_path("maintenance-hook"), False), String(HELP_HOOK_SHORT))
    assert_equal(help_of(_path("activate"), True), String(HELP_ACTIVATE_LONG))
    assert_equal(help_of(_path("activate"), False), String(HELP_ACTIVATE_SHORT))
    assert_equal(help_of(_path("pin"), True), String(HELP_PIN_LONG))
    assert_equal(help_of(_path("pin"), False), String(HELP_PIN_SHORT))
    assert_equal(help_of(_path("unpin"), True), String(HELP_UNPIN_LONG))
    assert_equal(help_of(_path("unpin"), False), String(HELP_UNPIN_SHORT))
    assert_equal(help_of(_path("renew"), True), String(HELP_RENEW_LONG))
    assert_equal(help_of(_path("renew"), False), String(HELP_RENEW_SHORT))
    for name in _path("daemon", "maintenance-hook", "activate", "pin", "unpin", "renew"):
        var one = _path(name)
        assert_true(help_of(one, True) != help_of(one, False), name)
        assert_true(("Usage: hostkeeper " + name) in help_of(one, False), name)
        assert_true(("Usage: hostkeeper " + name) in help_of(one, True), name)


# Proves the empty path, and a path that names no command (`help`, a word that is none), give the program's help, long for `long`
# and short else, and the last word of a longer path picks the command. Catches a path that names no command answered with a
# command's help or with nothing.
def test_the_program_help_is_the_help_of_any_path_that_names_no_command() raises:
    var top = List[String]()
    assert_equal(help_of(top, True), String(HELP_TOP_LONG))
    assert_equal(help_of(top, False), String(HELP_TOP_SHORT))
    assert_equal(help_of(_path("help"), True), String(HELP_TOP_LONG))
    assert_equal(help_of(_path("bogus"), False), String(HELP_TOP_SHORT))
    assert_true(help_of(top, True) != help_of(top, False))
    assert_equal(help_of(_path("hostkeeper", "renew"), True), String(HELP_RENEW_LONG))


# Proves the version line is the program's name, a space, the binary's version and a newline, and nothing else. Catches a version
# line with the name missing or no end of line.
def test_the_version_line_is_the_name_and_the_version() raises:
    assert_equal(version_line(), "hostkeeper " + version() + "\n")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
