# =============================================================================
# flag_table.mojo -- the flags of a command as rows, and the reader that takes a command line through them.
# =============================================================================
#
# The clap `#[arg(...)]` attributes of crates/hostkeeper-daemon/src/cli.rs, local.rs and maintenance_hook.rs as data: a
# `FlagSpec` is one flag (its long name, its value's kind and range, its default, whether it is required, the flags it cannot
# be used with), `read_flags` reads the words of a command line through a table of them and answers the `Matches`, or raises
# the `UsageError` clap would. The texts of the errors are `usage_error`'s; the text of `-h` and `--help` is `cli_help_text`'s.
#
# Deviations from the Rust:
#   * There is no clap: the rules below are clap 4.6.7's, written from its source, for the shapes these commands have. A flag
#     is `--name=value` or `--name value`; a value word that starts with `-` and is longer than one character is no value
#     (so `--keep-versions -1` is a missing value), a lone `-` is a value; a flag given twice, or with a flag it excludes, is
#     refused; a bare word, a short flag other than `-h` and an unknown `--name` are unexpected arguments (named as given,
#     `--name=value` whole). `--version` and `-V` belong to the program alone, so they are unexpected here.
#   * The one positional argument of the command line (`maintenance-hook`'s `<STEP>`) is not read here: `cli_parse` takes it
#     out of the line first. The kind `STEP` is kept for the display of such an argument (`<STEP>`), nothing reads it.
#   * A switch given a value (`--notify-systemd=yes`) is clap's `unexpected value ... found; no more were expected`.
#   * The usage block of an error is the command's usage line; for a conflict it is `Usage: hostkeeper <command> <the flag>
#     [OPTIONS]` and for a missing required flag `Usage: hostkeeper <command> <required flags> [OPTIONS]`, as clap writes them.
#   * `SERVICE` and `VERSION` values are judged here by `ServiceName.parse` and `Version.parse`, their text is the
#     `NameError`'s: `invalid value '1/0' for '--version <VERSION>': "1/0" ...`.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version

from hostkeeper_daemon.cli_help_text import help_of
from hostkeeper_daemon.usage_error import UsageError

comptime _U64_MAX: UInt64 = 18446744073709551615
"""The largest `u64`: the bound of the digits `_parse_u64` accepts."""


def _value_name_of(name: String) -> String:
    """The value name clap derives from a flag: `--package-lock-wait-secs` is `PACKAGE_LOCK_WAIT_SECS`."""
    var out = String()
    var bytes = name.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if i < 2 and b == ord("-"):
            continue
        if b == ord("-"):
            out += "_"
        elif b >= ord("a") and b <= ord("z"):
            out += chr(b - 32)
        else:
            out += chr(b)
    return out^


struct FlagSpec(Copyable, Movable):
    """One flag of a command: its name, the kind of its value, its default, and the rules it is read by."""

    comptime PATH: Int = 0
    """A value that is any text (a path)."""
    comptime SWITCH: Int = 1
    """A flag with no value."""
    comptime U64_RANGE: Int = 2
    """An unsigned number from `lo` to `hi`, both included."""
    comptime NONZERO_U64: Int = 3
    """An unsigned number of at least 1."""
    comptime CHOICE: Int = 4
    """One of `choices`."""
    comptime SERVICE: Int = 5
    """A service name (`ServiceName.parse`)."""
    comptime VERSION: Int = 6
    """A version (`Version.parse`)."""
    comptime STEP: Int = 7
    """A positional argument, named in angle brackets: only displayed (`cli_parse` reads it)."""

    var name: String
    """The long name, `--config` (the Rust arguments have no short flag)."""
    var value_name: String
    """Clap's upper-cased field name, `CONFIG` (empty for a switch): the `<CONFIG>` of an error."""
    var kind: Int
    """Which kind of value."""
    var lo: UInt64
    """The least value of a `U64_RANGE`."""
    var hi: UInt64
    """The greatest value of a `U64_RANGE`."""
    var choices: List[String]
    """The values of a `CHOICE`."""
    var default: Optional[String]
    """The text the flag has when it is not given."""
    var required: Bool
    """Whether the command line must give it."""
    var conflicts: List[String]
    """The names of the flags it cannot be used with."""

    def __init__(
        out self,
        name: String,
        value_name: String,
        kind: Int,
        lo: UInt64,
        hi: UInt64,
        choices: List[String],
        default: Optional[String],
        required: Bool,
        conflicts: List[String],
    ):
        self.name = name.copy()
        self.value_name = value_name.copy()
        self.kind = kind
        self.lo = lo
        self.hi = hi
        self.choices = choices.copy()
        self.default = default.copy()
        self.required = required
        self.conflicts = conflicts.copy()

    @staticmethod
    def path(name: String, default: String) -> Self:
        """A path flag with a default (`--config`)."""
        return Self(name, _value_name_of(name), Self.PATH, 0, 0, List[String](), Optional[String](default.copy()), False, List[String]())

    @staticmethod
    def optional_path(name: String) -> Self:
        """A path flag with no default (`--ready-file`)."""
        return Self(name, _value_name_of(name), Self.PATH, 0, 0, List[String](), Optional[String](), False, List[String]())

    @staticmethod
    def required_path(name: String) -> Self:
        """A path flag the command line must give (`--params`)."""
        return Self(name, _value_name_of(name), Self.PATH, 0, 0, List[String](), Optional[String](), True, List[String]())

    @staticmethod
    def switch(name: String, conflicts: List[String]) -> Self:
        """A flag with no value, which cannot be used with the flags `conflicts` names."""
        return Self(name, String(), Self.SWITCH, 0, 0, List[String](), Optional[String](), False, conflicts.copy())

    @staticmethod
    def bounded(name: String, lo: UInt64, hi: UInt64, default: UInt64) -> Self:
        """A number flag from `lo` to `hi` that is `default` when not given."""
        return Self(name, _value_name_of(name), Self.U64_RANGE, lo, hi, List[String](), Optional[String](String(default)), False, List[String]())

    @staticmethod
    def nonzero(name: String, default: UInt64) -> Self:
        """A number flag of at least 1 that is `default` when not given."""
        return Self(
            name, _value_name_of(name), Self.NONZERO_U64, 1, _U64_MAX, List[String](), Optional[String](String(default)), False, List[String]()
        )

    @staticmethod
    def choice(name: String, choices: List[String], default: String) -> Self:
        """A flag of one of `choices` that is `default` when not given."""
        return Self(name, _value_name_of(name), Self.CHOICE, 0, 0, choices.copy(), Optional[String](default.copy()), False, List[String]())

    @staticmethod
    def service(name: String) -> Self:
        """A required flag that names a service."""
        return Self(name, _value_name_of(name), Self.SERVICE, 0, 0, List[String](), Optional[String](), True, List[String]())

    @staticmethod
    def version(name: String) -> Self:
        """A required flag that names a version."""
        return Self(name, _value_name_of(name), Self.VERSION, 0, 0, List[String](), Optional[String](), True, List[String]())

    def display(self) -> String:
        """What clap names the argument in an error: `--config <CONFIG>`, `--notify-systemd`, `<STEP>`."""
        if self.kind == Self.SWITCH:
            return self.name.copy()
        if self.kind == Self.STEP:
            return "<" + self.value_name + ">"
        return self.name + " <" + self.value_name + ">"


struct Matches(Copyable, Movable):
    """The flags a command line gave, in order, with their text values, and the defaults of the table they were read through."""

    var names: List[String]
    """The flags given."""
    var values: List[String]
    """Their values (empty for a switch)."""
    var default_names: List[String]
    """The flags of the table that have a default."""
    var default_values: List[String]
    """Those defaults."""

    def __init__(out self):
        self.names = List[String]()
        self.values = List[String]()
        self.default_names = List[String]()
        self.default_values = List[String]()

    def put(mut self, name: String, value: String):
        """Records that `name` was given with `value`."""
        self.names.append(name.copy())
        self.values.append(value.copy())

    def value(self, name: String) -> Optional[String]:
        """The value `name` was given, none when it was not given."""
        for i in range(len(self.names)):
            if self.names[i] == name:
                return Optional[String](self.values[i].copy())
        return None

    def given(self, name: String) -> Bool:
        """Whether `name` was given."""
        for i in range(len(self.names)):
            if self.names[i] == name:
                return True
        return False

    def path(self, name: String) -> String:
        """The value `name` was given, else the default of its row, else empty."""
        var given = self.value(name)
        if given:
            return given.value().copy()
        for i in range(len(self.default_names)):
            if self.default_names[i] == name:
                return self.default_values[i].copy()
        return String()

    def number(self, name: String) -> UInt64:
        """The number of `name`: given or default. `read_flags` has judged every value, so the digits are good; no number is 0."""
        var text = self.path(name)
        var bytes = text.as_bytes()
        var total: UInt64 = 0
        for i in range(len(bytes)):
            var b = Int(bytes[i])
            if b >= ord("0") and b <= ord("9"):
                total = total * 10 + UInt64(b - ord("0"))
        return total


def _parse_u64(text: String, mut why: String) -> UInt64:
    """The number `text` spells as Rust's `u64::from_str` reads it (digits, one leading `+` allowed); `why` is set to the
    `ParseIntError` text when it is none."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    if n == 0:
        why = "cannot parse integer from empty string"
        return 0
    var at = 0
    if Int(bytes[0]) == ord("+"):
        at = 1
        if n == 1:
            why = "invalid digit found in string"
            return 0
    var total: UInt64 = 0
    while at < n:
        var b = Int(bytes[at])
        if b < ord("0") or b > ord("9"):
            why = "invalid digit found in string"
            return 0
        var digit = UInt64(b - ord("0"))
        if total > (_U64_MAX - digit) // 10:
            why = "number too large to fit in target type"
            return 0
        total = total * 10 + digit
        at += 1
    return total


def _check(spec: FlagSpec, value: String) raises UsageError:
    """Judges `value` as the value of `spec`: raises the error clap's value parser of that flag gives."""
    var display = spec.display()
    if spec.kind == FlagSpec.U64_RANGE:
        var why = String()
        var number = _parse_u64(value, why)
        if why.byte_length() > 0:
            raise UsageError.invalid_value(display, value, why)
        if number < spec.lo or number > spec.hi:
            raise UsageError.invalid_value(display, value, String(number) + " is not in " + String(spec.lo) + "..=" + String(spec.hi))
    elif spec.kind == FlagSpec.NONZERO_U64:
        var why = String()
        var number = _parse_u64(value, why)
        if why.byte_length() > 0:
            raise UsageError.invalid_value(display, value, why)
        if number == 0:
            raise UsageError.invalid_value(display, value, "number would be zero for non-zero type")
    elif spec.kind == FlagSpec.CHOICE:
        var known = False
        for choice in spec.choices:
            if choice == value:
                known = True
        if not known:
            raise UsageError.invalid_choice(display, value, spec.choices)
    elif spec.kind == FlagSpec.SERVICE:
        try:
            _ = ServiceName.parse(value)
        except e:
            raise UsageError.invalid_value(display, value, String(e))
    elif spec.kind == FlagSpec.VERSION:
        try:
            _ = Version.parse(value)
        except e:
            raise UsageError.invalid_value(display, value, String(e))


def _index_of(table: List[FlagSpec], name: String) -> Int:
    """The row of `table` named `name`, -1 when there is none."""
    for i in range(len(table)):
        if table[i].name == name:
            return i
    return -1


def _command_words(help_path: List[String]) -> String:
    """`hostkeeper daemon`: the program's name and the words of the command's path."""
    var out = String("hostkeeper")
    for word in help_path:
        out += " " + word
    return out^


def _lists(spec: FlagSpec, name: String) -> Bool:
    """Whether `spec` says it cannot be used with the flag `name`."""
    for other in spec.conflicts:
        if other == name:
            return True
    return False


def read_flags(
    args: List[String], first: Int, table: List[FlagSpec], usage: String, help_path: List[String]
) raises UsageError -> Matches:
    """Reads `args` from the word `first` through `table`: the flags a command line gave. `-h` and `--help` raise the help of
    `help_path`, a mistake raises the usage error clap gives. `usage` is the command's usage line, `Usage: hostkeeper ...`."""
    var matches = Matches()
    for spec in table:
        if spec.default:
            matches.default_names.append(spec.name.copy())
            matches.default_values.append(spec.default.value().copy())
    var i = first
    while i < len(args):
        var word = args[i].copy()
        i += 1
        if word == "-h":
            raise UsageError.help(help_of(help_path, False))
        if word == "--help":
            raise UsageError.help(help_of(help_path, True))
        if not word.startswith("--") or word.byte_length() == 2:
            raise UsageError.unexpected_argument(word, usage)
        var eq = word.find("=").or_else(-1)
        var name = word.copy()
        if eq >= 0:
            name = String(word[byte=0:eq])
        var at = _index_of(table, name)
        if at < 0:
            raise UsageError.unexpected_argument(word, usage)
        ref spec = table[at]
        var display = spec.display()
        if matches.given(name):
            raise UsageError.given_twice(display, usage)
        for j in range(len(table)):
            if j == at or not matches.given(table[j].name):
                continue
            var by = String()
            if _lists(spec, table[j].name):
                by = String("a")
            elif _lists(table[j], name):
                by = String("b")
            if by == "a":
                var line = "Usage: " + _command_words(help_path) + " " + display + " [OPTIONS]"
                raise UsageError.conflict(display, table[j].display(), line)
            if by == "b":
                var line = "Usage: " + _command_words(help_path) + " " + table[j].display() + " [OPTIONS]"
                raise UsageError.conflict(table[j].display(), display, line)
        if spec.kind == FlagSpec.SWITCH:
            if eq >= 0:
                var text = (
                    "error: unexpected value '" + String(word[byte=eq + 1:]) + "' for '" + display + "' found; no more were expected\n\n"
                )
                text += usage + "\n\nFor more information, try '--help'.\n"
                raise UsageError(UsageError.UNKNOWN_ARGUMENT, text)
            matches.put(name, String())
            continue
        var value = String()
        if eq >= 0:
            value = String(word[byte=eq + 1:])
        else:
            if i >= len(args):
                raise UsageError.missing_value(display)
            var next = args[i].copy()
            if next.startswith("-") and next.byte_length() > 1:
                raise UsageError.missing_value(display)
            value = next^
            i += 1
        _check(spec, value)
        matches.put(name, value)
    var missing = List[String]()
    for spec in table:
        if spec.required and not matches.given(spec.name):
            missing.append(spec.display())
    if len(missing) > 0:
        var line = "Usage: " + _command_words(help_path)
        for spec in table:
            if spec.required:
                line += " " + spec.display()
        line += " [OPTIONS]"
        raise UsageError.missing_required(missing, line)
    return matches^
