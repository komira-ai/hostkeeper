# =============================================================================
# test_cli_parse_hook.mojo -- the command line of `hostkeeper maintenance-hook`: its step word, `--params`, and the wait for the
# package manager's lock.
# =============================================================================
#
# The port of the two command-line tests of crates/hostkeeper-daemon/tests/maintenance_hook_params.rs,
# `the_command_line_takes_the_three_steps_and_the_params_file` and `the_hooks_package_lock_wait_flag_is_taken_within_its_range`.
#
# Not ported: the Rust tests that run the hook's steps (`a_cutover_is_refused_while_the_host_keeps_no_run_record` and the others
# of that file) are step H22's; here the hook is a seam.
#
# Deviations from the Rust:
#   * `Cli::try_parse_from(words)` is `cli_parse.parse(line(words))`, and `expect_err` is `testing_cli.refused(words)`; the Rust
#     `ErrorKind` values are the `kind` constants of `UsageError`.
#   * The step is a word of the line, not a clap value enum: the tests below pin where the word may stand in the line, what its
#     missing and its second are, and the whole text of each error (the Rust tests pin the kind and the exit status only).
#   * The exact texts are clap's, byte for byte, as `usage_error` renders them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.cli_parse import HOOK_USAGE, Command, parse
from hostkeeper_daemon.defaults import MAX_PACKAGE_LOCK_WAIT_SECS
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS
from hostkeeper_daemon.testing_cli import line, refused
from hostkeeper_daemon.usage_error import UsageError

comptime HINT = "For more information, try '--help'.\n"
"""The last line of an error that is not help."""


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# Proves `maintenance-hook <step> --params -` parses to the hook command with that step, the params word `-` and the default wait,
# for each of the three steps, with the step before the flags, after them, and between a flag and its `=value` form. Catches a step
# taken for a flag's value, or lost when it follows the flags.
def test_the_command_line_takes_the_three_steps_and_the_params_file() raises:
    for step in _words("prepare", "cutover", "verify"):
        var lines = List[List[String]]()
        lines.append(_words("maintenance-hook", step, "--params", "-"))
        lines.append(_words("maintenance-hook", "--params", "-", step))
        lines.append(_words("maintenance-hook", "--params=-", step))
        lines.append(_words("maintenance-hook", step, "--params=-"))
        for words in lines:
            var cli = parse(line(words))
            assert_equal(cli.command.kind, Command.MAINTENANCE_HOOK, step)
            var hook = cli.command.hook.value().copy()
            assert_equal(hook.step, step)
            assert_equal(hook.params, "-")
            assert_equal(hook.package_lock_wait_secs, DEFAULT_PACKAGE_LOCK_WAIT_SECS)
            assert_false(Bool(cli.command.daemon))
            assert_false(Bool(cli.command.local))


# Proves a params file given by name is kept as given, and the hook command built from a line equals the one built from the same
# line again and differs from one with another step. Catches a params path cut or changed on its way, and an equality that ignores
# the step.
def test_the_params_file_is_kept_and_the_hook_command_compares_by_its_arguments() raises:
    var cli = parse(line(_words("maintenance-hook", "verify", "--params", "/run/params.json")))
    assert_equal(cli.command.hook.value().params, "/run/params.json")
    var again = parse(line(_words("maintenance-hook", "--params", "/run/params.json", "verify")))
    assert_true(cli == again)
    assert_false(cli != again)
    var other = parse(line(_words("maintenance-hook", "prepare", "--params", "/run/params.json")))
    assert_true(cli != other)
    assert_false(cli == other)


# Proves a step word that is none of the three (`rollback`, a word in another case, a lone dash) is clap's invalid value: kind
# INVALID_VALUE, exit status 2 on standard error, the text naming the word, the argument `<STEP>` and the three steps, with no usage
# block. Catches a step of an update taken as a hook step, or a refusal with another text.
def test_another_step_word_is_an_invalid_value_naming_the_three_steps() raises:
    for word in _words("rollback", "Prepare", "-"):
        var error = refused(_words("maintenance-hook", word, "--params", "-"))
        assert_equal(error.kind, UsageError.INVALID_VALUE, word)
        assert_equal(Int(error.exit_code()), 2, word)
        assert_true(error.use_stderr(), word)
        assert_equal(
            String(error),
            "error: invalid value '"
            + word
            + "' for '<STEP>'\n  [possible values: prepare, cutover, verify]\n\n"
            + HINT,
        )


# Proves a hook line with no `--params` is clap's missing required argument naming `--params <PARAMS>` (and not the step) under the
# usage line with the flag in front, whether or not the step is given; a line with `--params` and no step names `<STEP>` under the
# hook's usage line. Catches a run with no parameters, and a missing step that is run.
def test_no_params_and_no_step_are_missing_required_arguments() raises:
    var no_params = refused(_words("maintenance-hook", "prepare"))
    assert_equal(no_params.kind, UsageError.MISSING_REQUIRED)
    assert_equal(Int(no_params.exit_code()), 2)
    var params_text = (
        "error: the following required arguments were not provided:\n  --params <PARAMS>\n\n"
        + "Usage: hostkeeper maintenance-hook --params <PARAMS> [OPTIONS]\n\n"
        + HINT
    )
    assert_equal(String(no_params), params_text)
    var neither = refused(_words("maintenance-hook"))
    assert_equal(neither.kind, UsageError.MISSING_REQUIRED)
    assert_equal(String(neither), params_text)
    var no_step = refused(_words("maintenance-hook", "--params", "-"))
    assert_equal(no_step.kind, UsageError.MISSING_REQUIRED)
    assert_equal(Int(no_step.exit_code()), 2)
    assert_equal(
        String(no_step),
        "error: the following required arguments were not provided:\n  <STEP>\n\n" + HOOK_USAGE + "\n\n" + HINT,
    )


# Proves a second word that is no flag and no flag's value is an unexpected argument under the hook's usage line, wherever it
# stands (before or after the flags), and an unknown flag is one too. Catches a second step that replaces the first, and an unknown
# flag taken for a flag that has a value.
def test_a_second_word_and_an_unknown_flag_are_unexpected_arguments() raises:
    var second = refused(_words("maintenance-hook", "prepare", "cutover", "--params", "-"))
    assert_equal(second.kind, UsageError.UNKNOWN_ARGUMENT)
    assert_equal(Int(second.exit_code()), 2)
    assert_equal(
        String(second), "error: unexpected argument 'cutover' found\n\n" + HOOK_USAGE + "\n\n" + HINT
    )
    var after = refused(_words("maintenance-hook", "--params", "-", "verify", "prepare"))
    assert_equal(after.kind, UsageError.UNKNOWN_ARGUMENT)
    assert_equal(
        String(after), "error: unexpected argument 'prepare' found\n\n" + HOOK_USAGE + "\n\n" + HINT
    )
    var unknown = refused(_words("maintenance-hook", "prepare", "--bogus", "--params", "-"))
    assert_equal(unknown.kind, UsageError.UNKNOWN_ARGUMENT)
    assert_equal(
        String(unknown), "error: unexpected argument '--bogus' found\n\n" + HOOK_USAGE + "\n\n" + HINT
    )


# Proves `--package-lock-wait-secs` of the hook is taken as given from 1 to the longest wait, in both spellings of a value, and 0,
# a number past the longest and a word are refused as invalid values naming the flag and the value. Catches a wait of none, and a
# wait past the longest the daemon's flag allows.
def test_the_hooks_package_lock_wait_flag_is_taken_within_its_range() raises:
    var top = String(MAX_PACKAGE_LOCK_WAIT_SECS)
    var accepted = _words("1", "42", top)
    for secs in accepted:
        var spaced = parse(line(_words("maintenance-hook", "cutover", "--params", "-", "--package-lock-wait-secs", secs)))
        assert_equal(String(spaced.command.hook.value().package_lock_wait_secs), secs)
        var joined = parse(line(_words("maintenance-hook", "--package-lock-wait-secs=" + secs, "cutover", "--params", "-")))
        assert_equal(String(joined.command.hook.value().package_lock_wait_secs), secs)
        assert_equal(joined.command.hook.value().step, "cutover")
    var over = String(MAX_PACKAGE_LOCK_WAIT_SECS + 1)
    for refused_value in _words("0", over, "five"):
        var error = refused(
            _words("maintenance-hook", "cutover", "--params", "-", "--package-lock-wait-secs", refused_value)
        )
        assert_equal(error.kind, UsageError.VALUE_VALIDATION, refused_value)
        assert_equal(Int(error.exit_code()), 2, refused_value)
        assert_true(
            String(error).startswith(
                "error: invalid value '"
                + refused_value
                + "' for '--package-lock-wait-secs <PACKAGE_LOCK_WAIT_SECS>': "
            ),
            String(error),
        )
        assert_true(String(error).endswith("\n\n" + HINT), String(error))


# Proves `maintenance-hook --help` and `-h` raise the long and the short help of the hook, to standard output with status 0, and a
# flag whose value is missing is clap's missing value. Catches a help that is taken for the step, and a flag at the end of the line
# that is given the next flag as its value.
def test_the_hook_asks_for_help_and_for_a_missing_value() raises:
    var long = refused(_words("maintenance-hook", "--help"))
    assert_equal(long.kind, UsageError.DISPLAY_HELP)
    assert_equal(Int(long.exit_code()), 0)
    assert_false(long.use_stderr())
    assert_true("Usage: " in String(long) and "maintenance-hook" in String(long), String(long))
    var short = refused(_words("maintenance-hook", "prepare", "-h"))
    assert_equal(short.kind, UsageError.DISPLAY_HELP)
    assert_true(String(short) != String(long))
    var at_end = refused(_words("maintenance-hook", "prepare", "--params"))
    assert_equal(at_end.kind, UsageError.INVALID_VALUE)
    assert_equal(
        String(at_end),
        "error: a value is required for '--params <PARAMS>' but none was supplied\n\n" + HINT,
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
