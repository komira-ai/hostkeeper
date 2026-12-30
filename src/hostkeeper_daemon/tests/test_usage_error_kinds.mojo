# =============================================================================
# test_usage_error_kinds.mojo -- the Mojo `clap::Error`: the text, exit status and stream of each kind of usage error.
# =============================================================================
#
# The port of the behaviour clap's `Error` has for the cases crates/hostkeeper-daemon/tests/*.rs pin (`exit_code()` 2 for an
# error, 0 for help and version; `use_stderr()`; `to_string()`): the Rust tests pin the kinds and statuses of lines
# (`cli_removed_verbs.rs`, `maintenance_hook_params.rs`), not the constructors, which clap has.
#
# Not ported: clap's `tip:` lines, which `usage_error` does not reproduce.
#
# Deviations from the Rust: the constructors are called directly with their arguments; the texts are clap 4.6's with no colour.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon.daemon_flags import daemon_usage
from hostkeeper_daemon.testing_cli import refused
from hostkeeper_daemon.usage_error import UsageError

comptime HINT = "For more information, try '--help'.\n"
"""The last line of an error that is not help."""


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# Proves a flag given twice is clap's "cannot be used multiple times" error under the usage line, kind ARGUMENT_CONFLICT, exit
# status 2, standard error, both when built directly and when a daemon line repeats `--state-dir`. Catches a repeat that the last
# value silently wins.
def test_a_flag_given_twice_cannot_be_used_multiple_times() raises:
    var direct = UsageError.given_twice("--config <CONFIG>", "Usage: hostkeeper daemon [OPTIONS]")
    assert_equal(direct.kind, UsageError.ARGUMENT_CONFLICT)
    assert_equal(Int(direct.exit_code()), 2)
    assert_true(direct.use_stderr())
    assert_equal(
        String(direct),
        "error: the argument '--config <CONFIG>' cannot be used multiple times\n\nUsage: hostkeeper daemon [OPTIONS]\n\n" + HINT,
    )
    var parsed = refused(_words("daemon", "--state-dir", "/a", "--state-dir", "/b"))
    assert_equal(parsed.kind, UsageError.ARGUMENT_CONFLICT)
    assert_equal(
        String(parsed),
        "error: the argument '--state-dir <STATE_DIR>' cannot be used multiple times\n\n"
        + daemon_usage()
        + "\n\n"
        + HINT,
    )


# Proves the required flags that were not given are listed one to a line, two spaces in, under the usage line: one flag, then two.
# Catches a list that names only the first flag, or lines not indented.
def test_missing_required_arguments_are_listed_one_to_a_line() raises:
    var one = List[String]()
    one.append("--service <SERVICE>")
    var single = UsageError.missing_required(one, "Usage: hostkeeper unpin [OPTIONS] --service <SERVICE>")
    assert_equal(single.kind, UsageError.MISSING_REQUIRED)
    assert_equal(Int(single.exit_code()), 2)
    assert_true(single.use_stderr())
    assert_equal(
        String(single),
        "error: the following required arguments were not provided:\n  --service <SERVICE>\n\n"
        + "Usage: hostkeeper unpin [OPTIONS] --service <SERVICE>\n\n"
        + HINT,
    )
    var two = refused(_words("pin", "--state-dir", "/a"))
    assert_equal(two.kind, UsageError.MISSING_REQUIRED)
    assert_equal(
        String(two),
        "error: the following required arguments were not provided:\n  --service <SERVICE>\n  --version <VERSION>\n\n"
        + "Usage: hostkeeper pin --service <SERVICE> --version <VERSION> [OPTIONS]\n\n"
        + HINT,
    )


# Proves a version text is a DISPLAY_VERSION error that is its text alone, exit status 0, not on standard error; the short help of
# a bare line is DISPLAY_HELP_ON_MISSING, exit status 2, on standard error, its text alone; help is exit 0 on standard output.
# Catches a version printed with an error's hint, and a bare line that exits 0.
def test_help_and_version_are_their_text_with_their_status_and_stream() raises:
    var version = UsageError.version("hostkeeper 1.2.3\n")
    assert_equal(version.kind, UsageError.DISPLAY_VERSION)
    assert_equal(Int(version.exit_code()), 0)
    assert_false(version.use_stderr())
    assert_equal(String(version), "hostkeeper 1.2.3\n")
    var missing = UsageError.help_on_missing("the short help\n")
    assert_equal(missing.kind, UsageError.DISPLAY_HELP_ON_MISSING)
    assert_equal(Int(missing.exit_code()), 2)
    assert_true(missing.use_stderr())
    assert_equal(String(missing), "the short help\n")
    var help = UsageError.help("the long help\n")
    assert_equal(help.kind, UsageError.DISPLAY_HELP)
    assert_equal(Int(help.exit_code()), 0)
    assert_false(help.use_stderr())
    assert_equal(String(help), "the long help\n")


# Proves every error kind that is not help or version exits 2 on standard error: the unknown command, the unknown argument, the
# invalid value, the value refused by its parser, the conflict, the missing value, the missing required arguments. Catches a kind
# that exits 0 or is printed to standard output.
def test_every_error_kind_exits_two_on_standard_error() raises:
    var usage = String("Usage: hostkeeper <COMMAND>")
    var choices = List[String]()
    choices.append("a")
    choices.append("b")
    var required = List[String]()
    required.append("<X>")
    var errors = List[UsageError]()
    errors.append(UsageError.unrecognized_subcommand("w", usage))
    errors.append(UsageError.unexpected_argument("--f", usage))
    errors.append(UsageError.invalid_value("--n <N>", "x", "not a number"))
    errors.append(UsageError.invalid_choice("--c <C>", "z", choices))
    errors.append(UsageError.conflict("--a", "--b", usage))
    errors.append(UsageError.given_twice("--a", usage))
    errors.append(UsageError.missing_value("--a <A>"))
    errors.append(UsageError.missing_required(required, usage))
    for error in errors:
        assert_equal(Int(error.exit_code()), 2, String(error))
        assert_true(error.use_stderr(), String(error))
        assert_true(String(error).startswith("error: "), String(error))
    assert_equal(
        String(errors[2]), "error: invalid value 'x' for '--n <N>': not a number\n\n" + HINT
    )
    assert_equal(
        String(errors[3]),
        "error: invalid value 'z' for '--c <C>'\n  [possible values: a, b]\n\n" + HINT,
    )
    assert_equal(
        String(errors[4]),
        "error: the argument '--a' cannot be used with '--b'\n\n" + usage + "\n\n" + HINT,
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
