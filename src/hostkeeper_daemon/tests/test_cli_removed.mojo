# =============================================================================
# test_cli_removed.mojo -- what is no longer a verb or a flag of the `hostkeeper` command line: `ci`, `ctl`, the plumbing verbs of
# the update before the hand-over, `daemon --admin-socket` and `daemon --maintenance-macos-major`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/cli_ci.rs, cli_ctl.rs and cli_removed_verbs.rs, all eight tests:
# `ci_is_a_usage_error_whatever_follows_it`, `the_program_help_lists_daemon_and_not_ci`,
# `ctl_is_a_usage_error_whatever_follows_it`, `the_program_help_lists_daemon_and_not_ctl`, `a_removed_verb_is_a_usage_error`,
# `the_admin_socket_flag_is_a_usage_error`, `the_macos_major_flag_is_a_usage_error` and `the_help_lists_only_the_daemon`.
#
# Not ported: none.
#
# How the Rust seams read here:
#
#   * `Cli::try_parse_from(line).expect_err(..)` is `testing_cli.refused(words)` (the words after `hostkeeper`): the `UsageError` the
#     line is refused with, which fails the test when the line parses. `ErrorKind::InvalidSubcommand`, `UnknownArgument` and
#     `DisplayHelp` are `UsageError.INVALID_SUBCOMMAND`, `UNKNOWN_ARGUMENT` and `DISPLAY_HELP`; `exit_code()` and `to_string()` are
#     `exit_code()` and `String(error)`.
#   * The `{line:?}` of an assertion message is the words of the line joined by a space.
#   * The const `REMOVED` is the function `_removed()`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.testing_cli import refused
from hostkeeper_daemon.usage_error import UsageError


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _shown(words: List[String]) -> String:
    """The command line `hostkeeper <words>`, for a failure message."""
    var out = String("hostkeeper")
    for word in words:
        out += " " + String(word)
    return out^


def _removed() -> List[List[String]]:
    """The command lines the removed verbs were called with: the plumbing verbs of the fallback and the seed, the Mac config, the
    hook of hostkeeper's own package and the step words a launcher ran it with, and the check of a repositories directory."""
    var out = List[List[String]]()
    out.append(_words("self-update-protocol"))
    out.append(_words("self-update-fallback", "--dir", "/x"))
    out.append(_words("self-update-seed", "--state-dir", "/x", "--binary", "/y"))
    out.append(_words("mac-config"))
    out.append(_words("update-hook", "prepare"))
    out.append(_words("prepare"))
    out.append(_words("cutover"))
    out.append(_words("verify", "extra"))
    out.append(_words("rollback"))
    out.append(_words("cleanup"))
    out.append(_words("check-repositories", "--dir", "/x"))
    return out^


def _is_unknown_verb(words: List[String], verb: String) raises:
    """`hostkeeper <words>` is clap's unknown subcommand `verb`: kind, exit status 2, and the first line of its text."""
    var error = refused(words)
    var line = _shown(words)
    assert_equal(error.kind, UsageError.INVALID_SUBCOMMAND, line)
    assert_equal(Int(error.exit_code()), 2, line)
    var text = String(error)
    assert_true(text.startswith("error: unrecognized subcommand '" + verb + "'\n"), line + ": " + text)


def _is_unknown_flag(words: List[String], flag: String) raises:
    """`hostkeeper <words>` is clap's unexpected argument, `flag` first: kind, exit status 2, and the first line of its text."""
    var error = refused(words)
    var line = _shown(words)
    assert_equal(error.kind, UsageError.UNKNOWN_ARGUMENT, line)
    assert_equal(Int(error.exit_code()), 2, line)
    var text = String(error)
    assert_true(text.startswith("error: unexpected argument '" + flag), line + ": " + text)


def _help_of_program() raises -> String:
    """The text of `hostkeeper --help`."""
    var help = refused(_words("--help"))
    assert_equal(help.kind, UsageError.DISPLAY_HELP)
    return String(help)


# Proves `ci`, alone, with `--help`, with `set-desired --help`, or with the whole command line an older `set-desired.yml` ran, is a
# usage error: clap's unknown verb, exit status 2, naming `ci`, before anything runs (no token is asked for, no file is read).
# Catches a `ci` verb left in the command line, or its arguments taken by another verb.
def test_ci_is_a_usage_error_whatever_follows_it() raises:
    var digest = String()
    for _ in range(64):
        digest += "0"
    var lines = List[List[String]]()
    lines.append(_words("ci"))
    lines.append(_words("ci", "--help"))
    lines.append(_words("ci", "-h"))
    lines.append(_words("ci", "set-desired", "--help"))
    lines.append(
        _words(
            "ci",
            "set-desired",
            "--service",
            "web",
            "--version",
            "1.0.0",
            "--package-digest",
            digest,
            "--endpoint",
            "https://coordinator.example",
            "--ca-file",
            "ca.pem",
            "--audience",
            "web-release",
            "--work-dir",
            "work",
            "--web-roots",
            "roots.pem",
        )
    )
    for line in lines:
        _is_unknown_verb(line, "ci")


# Proves `hostkeeper --help` lists `daemon` and not `ci`. Catches a `ci` verb still offered in the program's help.
def test_the_program_help_lists_daemon_and_not_ci() raises:
    var text = _help_of_program()
    assert_true("\n  daemon " in text, text)
    assert_false("\n  ci " in text, text)


# Proves `ctl`, alone, with `--help` or with a command and flags it took before, is a usage error: clap's unknown verb, exit status 2,
# naming `ctl`, before anything runs. Catches a `ctl` verb left in the command line, or arguments after it taken by another verb.
def test_ctl_is_a_usage_error_whatever_follows_it() raises:
    var lines = List[List[String]]()
    lines.append(_words("ctl"))
    lines.append(_words("ctl", "--help"))
    lines.append(_words("ctl", "-h"))
    lines.append(_words("ctl", "hosts", "list", "--endpoint", "https://coordinator.example"))
    for line in lines:
        _is_unknown_verb(line, "ctl")


# Proves `hostkeeper --help` lists `daemon` and not `ctl`. Catches a `ctl` verb still offered in the program's help.
def test_the_program_help_lists_daemon_and_not_ctl() raises:
    var text = _help_of_program()
    assert_true("\n  daemon " in text, text)
    assert_false("\n  ctl " in text, text)


# Proves each removed verb, with the arguments it was called with, is clap's unknown subcommand, exit status 2, naming the verb,
# before anything runs. Catches a removed verb left in the command line, or its arguments taken by another verb.
def test_a_removed_verb_is_a_usage_error() raises:
    for words in _removed():
        _is_unknown_verb(words, words[0])


# Proves `daemon --admin-socket <path>`, the flag of the units before stage 2, is clap's unknown argument, exit status 2, naming the
# flag; with the rest of such a unit's flags too. Catches the flag accepted and ignored again.
def test_the_admin_socket_flag_is_a_usage_error() raises:
    _is_unknown_flag(_words("daemon", "--admin-socket", "/x"), "--admin-socket")
    _is_unknown_flag(
        _words(
            "daemon",
            "--config",
            "/etc/hostkeeper/hostkeeper.toml",
            "--admin-socket=/run/hostkeeper/admin.sock",
            "--notify-systemd",
        ),
        "--admin-socket",
    )


# Proves `daemon --maintenance-macos-major`, alone, with a value, or beside the flags the daemon still takes, is clap's unknown
# argument, exit status 2, naming the flag, so a launchd job that still passed it would not start the daemon. Catches the switch
# accepted and ignored, or kept as a second say beside the group's `macos_major` over a major upgrade.
def test_the_macos_major_flag_is_a_usage_error() raises:
    _is_unknown_flag(_words("daemon", "--maintenance-macos-major"), "--maintenance-macos-major")
    _is_unknown_flag(_words("daemon", "--maintenance-macos-major=true"), "--maintenance-macos-major")
    _is_unknown_flag(
        _words("daemon", "--maintenance-linux-scope", "all", "--maintenance-macos-major"), "--maintenance-macos-major"
    )


# Proves `hostkeeper --help` lists `daemon` and none of the removed verbs, and `daemon --help` lists none of the removed flags.
# Catches a removed verb or flag still offered in the help.
def test_the_help_lists_only_the_daemon() raises:
    var text = _help_of_program()
    assert_true("\n  daemon " in text, text)
    for words in _removed():
        assert_false("\n  " + words[0] + " " in text, text)
    var daemon = refused(_words("daemon", "--help"))
    assert_equal(daemon.kind, UsageError.DISPLAY_HELP)
    var daemon_text = String(daemon)
    assert_false("admin-socket" in daemon_text, daemon_text)
    assert_false("macos-major" in daemon_text, daemon_text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
