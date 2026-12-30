# =============================================================================
# usage_error.mojo -- why a command line was not accepted: the Mojo `clap::Error`.
# =============================================================================
#
# The Rust `hostkeeper` binary reads its command line with clap's derive (crates/hostkeeper-daemon/src/cli.rs, local.rs), and a
# line clap does not accept is a `clap::Error` whose `to_string()` is what the binary prints and whose `exit_code()` and
# `use_stderr()` say where and how it ends. There is no clap here: the table-driven parser (`flag_table`, `cli_parse`) raises a
# `UsageError` instead, one struct with a `kind` and the text clap 4.6 renders with no colour, byte for byte, for each of the
# cases the Rust tests and the shared goldens (`tests/fixtures/shared/cli/error_<n>.txt`) pin:
#
#   * an unknown command:        `error: unrecognized subcommand 'W'`, a blank line, the usage line, a blank line, the hint;
#   * an unknown flag:           `error: unexpected argument 'F' found`, the same tail;
#   * a value that is not valid: `error: invalid value 'V' for 'A': why` and the hint (no usage block);
#   * a value outside a choice:  the same with `  [possible values: a, b]` on the next line;
#   * a conflict or a repeat:    `error: the argument 'A' cannot be used with 'B'` / `cannot be used multiple times`, the usage;
#   * a missing value:           `error: a value is required for 'A' but none was supplied` and the hint;
#   * missing required flags:    the list of them, two spaces in, then the usage;
#   * help and version:          the text itself, to standard output, exit 0; a bare `hostkeeper` prints its short help to
#                                standard error and exits 2 (clap's `DisplayHelpOnMissingArgumentOrSubcommand`).
#
# Deviations from the Rust:
#   * `clap::ErrorKind` is the `kind` constants below, only the kinds this binary can raise.
#   * The `usage` argument of every constructor is the whole usage line, with its `Usage: ` in front (`cli_parse.TOP_USAGE`).
#   * The argument texts (`arg`, `other`, the entries of `args`) are what clap names an argument in its errors, already
#     rendered by the caller (`FlagSpec.display()`: `--config <CONFIG>`, `--notify-systemd`, `<STEP>`).
#   * The usage block is written as clap writes it for these cases only; clap's "tip:" lines (a similar value or flag) are not
#     reproduced: the shared goldens are rendered by clap for exactly the cases above.
# =============================================================================

comptime _HINT = "For more information, try '--help'."
"""The last line of every error that is not a help or version text."""

comptime _EXIT_USAGE: UInt8 = 2
"""clap's status for a usage error."""


struct UsageError(Copyable, Movable, Writable):
    """A command line that was not accepted, or asked for help or version: what clap's `Error` is."""

    comptime INVALID_SUBCOMMAND: Int = 0
    """A word that names no command."""
    comptime UNKNOWN_ARGUMENT: Int = 1
    """A flag or a word the command does not take."""
    comptime INVALID_VALUE: Int = 2
    """A value outside the choices of an enumerated flag, or a flag with no value."""
    comptime VALUE_VALIDATION: Int = 3
    """A value its parser refused (out of range, not a number, not a name)."""
    comptime ARGUMENT_CONFLICT: Int = 4
    """A flag used with another it excludes, or given twice."""
    comptime MISSING_REQUIRED: Int = 5
    """A required flag that was not given."""
    comptime DISPLAY_HELP: Int = 6
    """`-h` or `--help`: the help text, to standard output, exit 0."""
    comptime DISPLAY_VERSION: Int = 7
    """`-V` or `--version`: the version line, to standard output, exit 0."""
    comptime DISPLAY_HELP_ON_MISSING: Int = 8
    """`hostkeeper` with no word: the short help, to standard error, exit 2."""

    var kind: Int
    """Which kind of error."""
    var text: String
    """What clap's `to_string()` gives, with no colour."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    def exit_code(self) -> UInt8:
        """The exit status of the process: 0 for help and version, else 2."""
        if self.kind == Self.DISPLAY_HELP or self.kind == Self.DISPLAY_VERSION:
            return 0
        return _EXIT_USAGE

    def use_stderr(self) -> Bool:
        """Whether the text goes to standard error: everything but help and version."""
        return not (self.kind == Self.DISPLAY_HELP or self.kind == Self.DISPLAY_VERSION)

    def write_to(self, mut writer: Some[Writer]):
        """The text clap's `Display` prints."""
        writer.write(self.text)

    @staticmethod
    def _with_usage(kind: Int, line: String, usage: String) -> Self:
        """An error of `kind` whose first line is `line`, then the usage block and the hint."""
        return Self(kind, "error: " + line + "\n\n" + usage + "\n\n" + String(_HINT) + "\n")

    @staticmethod
    def _without_usage(kind: Int, line: String) -> Self:
        """An error of `kind` whose first line is `line`, then the hint (no usage block)."""
        return Self(kind, "error: " + line + "\n\n" + String(_HINT) + "\n")

    @staticmethod
    def unrecognized_subcommand(word: String, usage: String) -> Self:
        """`word` names no command."""
        return Self._with_usage(Self.INVALID_SUBCOMMAND, "unrecognized subcommand '" + word + "'", usage)

    @staticmethod
    def unexpected_argument(arg: String, usage: String) -> Self:
        """`arg`, as given, is no flag of the command."""
        return Self._with_usage(Self.UNKNOWN_ARGUMENT, "unexpected argument '" + arg + "' found", usage)

    @staticmethod
    def invalid_value(arg: String, value: String, why: String) -> Self:
        """The parser of the flag `arg` refused `value`, saying `why` (a value-parser failure: no usage block)."""
        return Self._without_usage(
            Self.VALUE_VALIDATION, "invalid value '" + value + "' for '" + arg + "': " + why
        )

    @staticmethod
    def invalid_choice(arg: String, value: String, choices: List[String]) -> Self:
        """`value` is none of the `choices` of the enumerated flag `arg`."""
        var possible = String()
        for i in range(len(choices)):
            if i > 0:
                possible += ", "
            possible += choices[i]
        return Self._without_usage(
            Self.INVALID_VALUE,
            "invalid value '" + value + "' for '" + arg + "'\n  [possible values: " + possible + "]",
        )

    @staticmethod
    def conflict(arg: String, other: String, usage: String) -> Self:
        """`arg` cannot be used with `other`."""
        return Self._with_usage(
            Self.ARGUMENT_CONFLICT, "the argument '" + arg + "' cannot be used with '" + other + "'", usage
        )

    @staticmethod
    def given_twice(arg: String, usage: String) -> Self:
        """`arg` was given more than once."""
        return Self._with_usage(
            Self.ARGUMENT_CONFLICT, "the argument '" + arg + "' cannot be used multiple times", usage
        )

    @staticmethod
    def missing_value(arg: String) -> Self:
        """The flag `arg` was given no value."""
        return Self._without_usage(
            Self.INVALID_VALUE, "a value is required for '" + arg + "' but none was supplied"
        )

    @staticmethod
    def missing_required(args: List[String], usage: String) -> Self:
        """The required flags `args` were not given."""
        var line = String("the following required arguments were not provided:")
        for i in range(len(args)):
            line += "\n  " + args[i]
        return Self._with_usage(Self.MISSING_REQUIRED, line, usage)

    @staticmethod
    def help(text: String) -> Self:
        """The help `text` was asked for (`-h`, `--help`, `help`): printed to standard output."""
        return Self(Self.DISPLAY_HELP, text)

    @staticmethod
    def version(text: String) -> Self:
        """The version line `text` was asked for (`-V`, `--version`): printed to standard output."""
        return Self(Self.DISPLAY_VERSION, text)

    @staticmethod
    def help_on_missing(text: String) -> Self:
        """No command was given: the short help `text`, printed to standard error, exit 2."""
        return Self(Self.DISPLAY_HELP_ON_MISSING, text)
