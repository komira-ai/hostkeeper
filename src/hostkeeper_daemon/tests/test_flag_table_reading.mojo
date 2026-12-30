# =============================================================================
# test_flag_table_reading.mojo -- how `read_flags` takes a command line through a table of flags, and the texts of its refusals.
# =============================================================================
#
# The Rust has no unit tests of this reader (it is clap); these are behaviour tests of the rules `flag_table.mojo` writes from
# clap 4.6.7 for the shapes the commands have, each refusal compared by exact equality with the text clap prints. The commands'
# own tables are tested through `cli_parse`; here the tables are small ones built for the test, and the one of `hostkeeper
# maintenance-hook`.
#
# Deviations from the Rust: none beyond those of the module. Not ported: nothing, there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import NameError

from hostkeeper_daemon.cli_help_text import help_of
from hostkeeper_daemon.flag_table import FlagSpec, Matches, read_flags
from hostkeeper_daemon.local_args import hook_table
from hostkeeper_daemon.usage_error import UsageError

comptime _USAGE = "Usage: hostkeeper cmd [OPTIONS]"
"""The usage line the tests give the reader."""
comptime _HINT = "\n\nFor more information, try '--help'.\n"
"""The tail of an error that is not a help text."""


def _words(*items: String) -> List[String]:
    """The items as a list."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _path(*items: String) -> List[String]:
    """The words of a command's path, as `read_flags` takes them."""
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _refused(args: List[String], table: List[FlagSpec], path: List[String]) raises -> UsageError:
    """The usage error `args` are refused with through `table`; the test fails when they are read."""
    try:
        _ = read_flags(args, 0, table, _USAGE, path)
    except e:
        return e^
    raise Error("the command line is accepted")


def _read(args: List[String], table: List[FlagSpec]) raises -> Matches:
    """The flags `args` give through `table`; the test fails when they are refused."""
    try:
        return read_flags(args, 0, table, _USAGE, _path("cmd"))
    except e:
        raise Error("the command line is refused: " + String(e))


def _numbers() -> List[FlagSpec]:
    """A table of one number flag, 1 to 3600, default 300."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.bounded("--wait-secs", 1, 3600, 300))
    return table^


def _excluding() -> List[FlagSpec]:
    """A table of two switches, `--alpha`, which cannot be used with `--beta`, and `--beta`."""
    var table = List[FlagSpec]()
    table.append(FlagSpec.switch("--alpha", _words("--beta")))
    table.append(FlagSpec.switch("--beta", List[String]()))
    return table^


# Proves the value name of a flag is its upper-cased name with dashes turned to underscores, and that a digit stays a digit.
# Catches a value name that drops or alters the characters that are not letters.
def test_value_name_keeps_digits() raises:
    var spec = FlagSpec.optional_path("--ip4-addr")
    assert_equal(spec.value_name, "IP4_ADDR")
    assert_equal(spec.display(), "--ip4-addr <IP4_ADDR>")


# Proves a required path flag is required, has no default, and a positional step is displayed in angle brackets, a switch by its
# name alone. Catches a required flag built optional, or a step displayed as a flag.
def test_required_path_and_step_display() raises:
    var spec = FlagSpec.required_path("--params")
    assert_true(spec.required)
    assert_false(Bool(spec.default))
    assert_equal(spec.display(), "--params <PARAMS>")
    var step = FlagSpec(
        "step", "STEP", FlagSpec.STEP, 0, 0, List[String](), Optional[String](), False, List[String]()
    )
    assert_equal(step.display(), "<STEP>")
    assert_equal(FlagSpec.switch("--pin", List[String]()).display(), "--pin")


# Proves a flag nobody gave and no row defaults answers the empty text and the number 0. Catches a lookup that fails or answers
# another flag's value.
def test_matches_without_a_value_or_default() raises:
    var matches = Matches()
    assert_equal(matches.path("--x"), "")
    assert_equal(matches.number("--x"), UInt64(0))
    assert_false(matches.given("--x"))
    assert_false(Bool(matches.value("--x")))


# Proves a number flag not given is its default, and given in either form is the number. Catches a default that is not applied or a
# `--name=value` form that is not split.
def test_number_default_and_both_forms() raises:
    assert_equal(_read(_words(), _numbers()).number("--wait-secs"), UInt64(300))
    assert_equal(_read(_words("--wait-secs", "7"), _numbers()).number("--wait-secs"), UInt64(7))
    assert_equal(_read(_words("--wait-secs=+9"), _numbers()).number("--wait-secs"), UInt64(9))


# Proves an empty number is refused with Rust's text for an empty integer. Catches an empty value read as 0.
def test_number_empty_is_refused() raises:
    var error = _refused(_words("--wait-secs="), _numbers(), _path("cmd"))
    assert_equal(error.kind, UsageError.VALUE_VALIDATION)
    assert_equal(
        String(error),
        "error: invalid value '' for '--wait-secs <WAIT_SECS>': cannot parse integer from empty string" + String(_HINT),
    )


# Proves a lone plus sign and a letter in a number are refused as an invalid digit. Catches a plus sign accepted alone.
def test_number_invalid_digit_is_refused() raises:
    for value in _words("+", "12a", "-3x", "1.5"):
        var error = _refused(_words("--wait-secs=" + value), _numbers(), _path("cmd"))
        assert_equal(
            String(error),
            "error: invalid value '"
            + value
            + "' for '--wait-secs <WAIT_SECS>': invalid digit found in string"
            + String(_HINT),
            value,
        )


# Proves a number past the largest u64 is refused as too large, the largest u64 itself is read by a non-zero flag, and a number
# outside the range of a bounded flag names the range. Catches an overflow that wraps around, or a range written with the wrong
# ends.
def test_number_too_large_and_out_of_range() raises:
    var error = _refused(_words("--wait-secs=18446744073709551616"), _numbers(), _path("cmd"))
    assert_equal(
        String(error),
        "error: invalid value '18446744073709551616' for '--wait-secs <WAIT_SECS>': number too large to fit in target type"
        + String(_HINT),
    )
    error = _refused(_words("--wait-secs=0"), _numbers(), _path("cmd"))
    assert_equal(
        String(error), "error: invalid value '0' for '--wait-secs <WAIT_SECS>': 0 is not in 1..=3600" + String(_HINT)
    )
    error = _refused(_words("--wait-secs=3601"), _numbers(), _path("cmd"))
    assert_equal(
        String(error), "error: invalid value '3601' for '--wait-secs <WAIT_SECS>': 3601 is not in 1..=3600" + String(_HINT)
    )
    var table = List[FlagSpec]()
    table.append(FlagSpec.nonzero("--count", 1))
    assert_equal(_read(_words("--count=18446744073709551615"), table).value("--count").value(), "18446744073709551615")
    error = _refused(_words("--count=0"), table, _path("cmd"))
    assert_equal(
        String(error),
        "error: invalid value '0' for '--count <COUNT>': number would be zero for non-zero type" + String(_HINT),
    )


# Proves a version flag refuses a value that is no version with the text of the name error, and a service flag likewise. Catches
# a version judged by the service rule or a refusal that loses the reason.
def test_version_and_service_values_are_judged() raises:
    var table = List[FlagSpec]()
    table.append(FlagSpec.service("--service"))
    table.append(FlagSpec.version("--version"))
    var error = _refused(_words("--service", "web", "--version", "1/0"), table, _path("cmd"))
    assert_equal(error.kind, UsageError.VALUE_VALIDATION)
    assert_equal(
        String(error),
        "error: invalid value '1/0' for '--version <VERSION>': " + String(NameError.version("1/0")) + String(_HINT),
    )
    error = _refused(_words("--service", "a/b"), table, _path("cmd"))
    assert_equal(
        String(error),
        "error: invalid value 'a/b' for '--service <SERVICE>': " + String(NameError.service("a/b")) + String(_HINT),
    )
    var matches = _read(_words("--version", "1.2.3+g1a", "--service", "web"), table)
    assert_equal(matches.path("--service"), "web")
    assert_equal(matches.path("--version"), "1.2.3+g1a")


# Proves `-h` raises the short help and `--help` the long help of the command's path, as help text to standard output with exit
# status 0. Catches the two swapped, or a help printed as an error.
def test_help_flags_raise_the_help() raises:
    var short = _refused(_words("-h"), _numbers(), _path("renew"))
    assert_equal(short.kind, UsageError.DISPLAY_HELP)
    assert_equal(String(short), help_of(_path("renew"), False))
    assert_equal(Int(short.exit_code()), 0)
    var long = _refused(_words("--help"), _numbers(), _path("daemon"))
    assert_equal(long.kind, UsageError.DISPLAY_HELP)
    assert_equal(String(long), help_of(_path("daemon"), True))
    assert_false(String(long) == help_of(_path("daemon"), False))


# Proves a bare word, a lone dash, a double dash, a short flag, `-V`, an unknown flag and an unknown flag with a value are each an
# unexpected argument named as given, with the usage block. Catches a positional word taken as a value or a flag whose name is cut
# at the equals sign in the message.
def test_unexpected_arguments_are_named_as_given() raises:
    for word in _words("word", "-", "--", "-x", "-V", "--version", "--nope", "--nope=1"):
        var error = _refused(_words(word), _numbers(), _path("cmd"))
        assert_equal(error.kind, UsageError.UNKNOWN_ARGUMENT, word)
        assert_equal(
            String(error),
            "error: unexpected argument '" + word + "' found\n\n" + String(_USAGE) + String(_HINT),
            word,
        )


# Proves a flag given twice is refused as used multiple times, in both forms of the second. Catches a second value that replaces
# the first.
def test_a_flag_given_twice_is_refused() raises:
    var error = _refused(_words("--wait-secs", "5", "--wait-secs=6"), _numbers(), _path("cmd"))
    assert_equal(error.kind, UsageError.ARGUMENT_CONFLICT)
    assert_equal(
        String(error),
        "error: the argument '--wait-secs <WAIT_SECS>' cannot be used multiple times\n\n"
        + String(_USAGE)
        + String(_HINT),
    )


# Proves two flags that exclude each other are refused whichever came first, naming the excluding flag first and giving the usage
# line of the command with that flag. Catches a conflict seen only when the excluding flag comes second.
def test_conflicting_flags_are_refused_in_either_order() raises:
    var text = (
        "error: the argument '--alpha' cannot be used with '--beta'\n\nUsage: hostkeeper cmd --alpha [OPTIONS]"
        + String(_HINT)
    )
    var first = _refused(_words("--beta", "--alpha"), _excluding(), _path("cmd"))
    assert_equal(first.kind, UsageError.ARGUMENT_CONFLICT)
    assert_equal(String(first), text)
    var second = _refused(_words("--alpha", "--beta"), _excluding(), _path("cmd"))
    assert_equal(String(second), text)
    var one = _read(_words("--beta"), _excluding())
    assert_true(one.given("--beta"))
    assert_false(one.given("--alpha"))


# Proves a switch given a value is refused with clap's text for a value no flag takes, kind unknown argument, and a switch alone is
# read with an empty value. Catches a value dropped silently.
def test_a_switch_with_a_value_is_refused() raises:
    var error = _refused(_words("--beta=yes"), _excluding(), _path("cmd"))
    assert_equal(error.kind, UsageError.UNKNOWN_ARGUMENT)
    assert_equal(
        String(error),
        "error: unexpected value 'yes' for '--beta' found; no more were expected\n\n"
        + String(_USAGE)
        + String(_HINT),
    )
    var matches = _read(_words("--beta"), _excluding())
    assert_equal(matches.value("--beta").value(), "")


# Proves a path flag takes `--name=value`, `--name value`, a lone dash and an empty value; a flag with no word after it, or whose
# next word starts with a dash and is longer than one character, is a missing value. Catches a flag value taken from the next
# flag.
def test_path_values_and_missing_values() raises:
    var table = List[FlagSpec]()
    table.append(FlagSpec.path("--config", "/etc/default"))
    table.append(FlagSpec.optional_path("--ready-file"))
    var matches = _read(_words("--config=/x", "--ready-file", "-"), table)
    assert_equal(matches.path("--config"), "/x")
    assert_equal(matches.path("--ready-file"), "-")
    matches = _read(_words("--config="), table)
    assert_equal(matches.path("--config"), "")
    matches = _read(_words(), table)
    assert_equal(matches.path("--config"), "/etc/default")
    assert_equal(matches.path("--ready-file"), "")
    var text = String("error: a value is required for '--config <CONFIG>' but none was supplied") + String(_HINT)
    var error = _refused(_words("--config"), table, _path("cmd"))
    assert_equal(error.kind, UsageError.INVALID_VALUE)
    assert_equal(String(error), text)
    error = _refused(_words("--config", "-x"), table, _path("cmd"))
    assert_equal(String(error), text)
    error = _refused(_words("--config", "--ready-file", "r"), table, _path("cmd"))
    assert_equal(String(error), text)


# Proves the words before `first` are not read. Catches a reader that starts at the program's name.
def test_words_before_first_are_skipped() raises:
    var matches = read_flags(_words("hostkeeper", "renew", "--wait-secs", "4"), 2, _numbers(), _USAGE, _path("renew"))
    assert_equal(matches.number("--wait-secs"), UInt64(4))


# Proves the flags of the maintenance hook without `--params` are refused as a missing required flag, with the usage line that
# lists the required flag, and that a line with it is read with the default wait. Catches a required flag left optional.
def test_missing_required_flag_of_the_hook() raises:
    var error = _refused(_words(), hook_table(), _path("maintenance-hook"))
    assert_equal(error.kind, UsageError.MISSING_REQUIRED)
    assert_equal(
        String(error),
        "error: the following required arguments were not provided:\n  --params <PARAMS>\n\n"
        + "Usage: hostkeeper maintenance-hook --params <PARAMS> [OPTIONS]"
        + String(_HINT),
    )
    assert_equal(Int(error.exit_code()), 2)
    var matches = _read(_words("--params", "p.json"), hook_table())
    assert_equal(matches.path("--params"), "p.json")
    assert_equal(matches.number("--package-lock-wait-secs"), UInt64(300))


# Proves every missing required flag is listed, in the order of the table. Catches a list that stops at the first.
def test_every_missing_required_flag_is_listed() raises:
    var table = List[FlagSpec]()
    table.append(FlagSpec.service("--service"))
    table.append(FlagSpec.optional_path("--out"))
    table.append(FlagSpec.version("--version"))
    var error = _refused(_words("--out", "o"), table, _path("pin"))
    assert_equal(
        String(error),
        "error: the following required arguments were not provided:\n  --service <SERVICE>\n  --version <VERSION>\n\n"
        + "Usage: hostkeeper pin --service <SERVICE> --version <VERSION> [OPTIONS]"
        + String(_HINT),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
