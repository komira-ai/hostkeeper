# =============================================================================
# cli_parse.mojo -- the `hostkeeper` command line: which command a line names and its arguments.
# =============================================================================
#
# The port of the clap derive of `Cli` and `Command` of crates/hostkeeper-daemon/src/cli.rs (lines 150 to 170) and of
# `Cli::try_parse_from`: `daemon` takes the daemon's flags, `maintenance-hook` the hook's, and the four local verbs
# (`activate`, `pin`, `unpin`, `renew`) theirs; `help [command]` prints a command's long help.
#
# Deviations from the Rust:
#   * There is no clap: a line is read by the table-driven parser of `flag_table`, and a mistake is a `UsageError` (the Mojo
#     `clap::Error`: its kind, its text, its exit status).
#   * `Cli::parse_from`, which prints the error and exits the process, is `usage_exit` (prints the error, answers the exit
#     status) after `parse` raised; `parse_or_exit` prints and answers nothing (`None`) for the caller to use `usage_exit` of.
#   * The one positional argument of the command line, the `<STEP>` of `maintenance-hook`, is taken out of the line before the
#     flags are read (`read_flags` knows no positional). A hook line with neither `--params` nor a step names only `--params`
#     in its missing-arguments error. `help help` prints the long help of the program.
#   * clap's `tip: a similar argument exists` line is not reproduced (every Rust test pins only the first line).
# =============================================================================

from hostkeeper_daemon.cli_help_text import help_of, version_line
from hostkeeper_daemon.daemon_flags import DaemonFlags, daemon_table, daemon_usage
from hostkeeper_daemon.flag_table import FlagSpec, read_flags
from hostkeeper_daemon.local_args import (
    ActivateArgs,
    HookArgs,
    LocalVerb,
    PinArgs,
    RenewArgs,
    UnpinArgs,
    activate_args,
    activate_table,
    hook_args,
    hook_table,
    pin_args,
    pin_table,
    renew_args,
    renew_table,
    unpin_args,
    unpin_table,
)
from hostkeeper_daemon.streams import Streams
from hostkeeper_daemon.usage_error import UsageError

comptime TOP_USAGE = "Usage: hostkeeper <COMMAND>"
"""The usage line of the program: what an unknown word and a bare `hostkeeper` name."""
comptime ACTIVATE_USAGE = "Usage: hostkeeper activate [OPTIONS] --service <SERVICE> --version <VERSION>"
"""The usage line of `activate`."""
comptime PIN_USAGE = "Usage: hostkeeper pin [OPTIONS] --service <SERVICE> --version <VERSION>"
"""The usage line of `pin`."""
comptime UNPIN_USAGE = "Usage: hostkeeper unpin [OPTIONS] --service <SERVICE>"
"""The usage line of `unpin`."""
comptime RENEW_USAGE = "Usage: hostkeeper renew [OPTIONS]"
"""The usage line of `renew`."""
comptime HOOK_USAGE = "Usage: hostkeeper maintenance-hook [OPTIONS] --params <PARAMS> <STEP>"
"""The usage line of `maintenance-hook`."""


struct Command(Copyable, Equatable, Movable):
    """The command a line names (the Rust `Command`): the daemon, the maintenance hook, or a local verb."""

    comptime DAEMON: Int = 0
    """`hostkeeper daemon`."""
    comptime MAINTENANCE_HOOK: Int = 1
    """`hostkeeper maintenance-hook`."""
    comptime LOCAL: Int = 2
    """`hostkeeper activate`, `pin`, `unpin` or `renew`."""

    var kind: Int
    """Which of the three this is."""
    var daemon: Optional[DaemonFlags]
    """The daemon's flags, for `DAEMON`."""
    var hook: Optional[HookArgs]
    """The hook's arguments, for `MAINTENANCE_HOOK`."""
    var local: Optional[LocalVerb]
    """The verb, for `LOCAL`."""

    def __init__(out self, kind: Int, var daemon: Optional[DaemonFlags], var hook: Optional[HookArgs], var local: Optional[LocalVerb]):
        self.kind = kind
        self.daemon = daemon^
        self.hook = hook^
        self.local = local^

    @staticmethod
    def of_daemon(var flags: DaemonFlags) -> Self:
        """The daemon command with `flags`."""
        return Self(Self.DAEMON, Optional[DaemonFlags](flags^), Optional[HookArgs](), Optional[LocalVerb]())

    @staticmethod
    def of_hook(var args: HookArgs) -> Self:
        """The maintenance hook with `args`."""
        return Self(Self.MAINTENANCE_HOOK, Optional[DaemonFlags](), Optional[HookArgs](args^), Optional[LocalVerb]())

    @staticmethod
    def of_local(var verb: LocalVerb) -> Self:
        """The local verb `verb`."""
        return Self(Self.LOCAL, Optional[DaemonFlags](), Optional[HookArgs](), Optional[LocalVerb](verb^))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.daemon == other.daemon
            and self.hook == other.hook
            and self.local == other.local
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Cli(Copyable, Equatable, Movable):
    """What a command line asks of the `hostkeeper` program."""

    var command: Command
    """The command."""

    def __init__(out self, var command: Command):
        self.command = command^

    def __eq__(self, other: Self) -> Bool:
        return self.command == other.command

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def command_names() -> List[String]:
    """The commands, in the order the program's help lists them."""
    var names = List[String]()
    names.append("daemon")
    names.append("maintenance-hook")
    names.append("activate")
    names.append("pin")
    names.append("unpin")
    names.append("renew")
    names.append("help")
    return names^


def _is_command(word: String) -> Bool:
    """Whether `word` names a command."""
    for name in command_names():
        if name == word:
            return True
    return False


def _path(name: String) -> List[String]:
    """The help path of the command `name`."""
    var path = List[String]()
    path.append(name.copy())
    return path^


def _help_command(args: List[String]) raises UsageError:
    """`help [command]`: raises the long help of the command the word after `help` names (the program's when there is none), or
    the error of a word that names none."""
    var path = List[String]()
    if len(args) > 2:
        var name = args[2].copy()
        if not _is_command(name):
            raise UsageError.unrecognized_subcommand(name, TOP_USAGE)
        if name != "help":
            path.append(name^)
    raise UsageError.help(help_of(path, True))


struct _Split(Copyable, Movable):
    """The words of a `maintenance-hook` line with its step taken out, and the step."""

    var rest: List[String]
    """The line without the step."""
    var step: Optional[String]
    """The step, when the line has one."""

    def __init__(out self, var rest: List[String], var step: Optional[String]):
        self.rest = rest^
        self.step = step^


def _takes_value(word: String, table: List[FlagSpec]) -> Bool:
    """Whether the flag `word` (given with no `=value`) is one the table has that takes a value."""
    for spec in table:
        if spec.name == word:
            return spec.kind != FlagSpec.SWITCH
    return False


def _split_step(args: List[String], table: List[FlagSpec], usage: String) raises UsageError -> _Split:
    """Takes the one positional word out of `args` (from word 2): a word that is no flag and no flag's value. A second one is an
    unexpected argument."""
    var rest = List[String]()
    rest.append(args[0].copy())
    rest.append(args[1].copy())
    var step = Optional[String]()
    var wants_value = False
    for i in range(2, len(args)):
        var word = args[i].copy()
        if wants_value:
            rest.append(word^)
            wants_value = False
        elif word.startswith("-") and word.byte_length() > 1:
            if word.find("=").or_else(-1) < 0 and _takes_value(word, table):
                wants_value = True
            rest.append(word^)
        elif step:
            raise UsageError.unexpected_argument(word, usage)
        else:
            step = Optional[String](word^)
    return _Split(rest^, step^)


def _hook(args: List[String]) raises UsageError -> Cli:
    """The `maintenance-hook` command of `args`: its flags and its step (`prepare`, `cutover` or `verify`)."""
    var table = hook_table()
    var split = _split_step(args, table, HOOK_USAGE)
    var matches = read_flags(split.rest, 2, table, HOOK_USAGE, _path("maintenance-hook"))
    var hook = hook_args(matches)
    if not split.step:
        var missing = List[String]()
        missing.append("<STEP>")
        raise UsageError.missing_required(missing, HOOK_USAGE)
    var step = split.step.value().copy()
    if step != "prepare" and step != "cutover" and step != "verify":
        var choices = List[String]()
        choices.append("prepare")
        choices.append("cutover")
        choices.append("verify")
        raise UsageError.invalid_choice("<STEP>", step, choices)
    hook.step = step^
    return Cli(Command.of_hook(hook^))


def _local(var verb: LocalVerb) -> Cli:
    """The command line of a local verb."""
    return Cli(Command.of_local(verb^))


def _verb(
    kind: Int,
    var activate: Optional[ActivateArgs],
    var pin: Optional[PinArgs],
    var unpin: Optional[UnpinArgs],
    var renew: Optional[RenewArgs],
) -> LocalVerb:
    """The local verb of `kind` holding the arguments that are given."""
    return LocalVerb(kind, activate^, pin^, unpin^, renew^)


def parse(args: List[String]) raises UsageError -> Cli:
    """The command line `args` (`args[0]` is the program's name) read as `hostkeeper` reads it: `Cli::try_parse_from`. Raises the
    usage error of a line that is wrong, and a `UsageError` of help or version for the lines that ask for them (exit status 0,
    standard output)."""
    var top = List[String]()
    if len(args) < 2:
        raise UsageError.help_on_missing(help_of(top, False))
    var word = args[1].copy()
    if word == "-h":
        raise UsageError.help(help_of(top, False))
    if word == "--help":
        raise UsageError.help(help_of(top, True))
    if word == "-V" or word == "--version":
        raise UsageError.version(version_line())
    if word.startswith("-"):
        raise UsageError.unexpected_argument(word, TOP_USAGE)
    if word == "help":
        _help_command(args)
    if word == "daemon":
        var matches = read_flags(args, 2, daemon_table(), daemon_usage(), _path("daemon"))
        return Cli(Command.of_daemon(DaemonFlags.of(matches)))
    if word == "maintenance-hook":
        return _hook(args)
    if word == "activate":
        var matches = read_flags(args, 2, activate_table(), ACTIVATE_USAGE, _path("activate"))
        var parsed = activate_args(matches)
        return _local(
            _verb(
                LocalVerb.ACTIVATE,
                Optional[ActivateArgs](parsed^),
                Optional[PinArgs](),
                Optional[UnpinArgs](),
                Optional[RenewArgs](),
            )
        )
    if word == "pin":
        var matches = read_flags(args, 2, pin_table(), PIN_USAGE, _path("pin"))
        var parsed = pin_args(matches)
        return _local(
            _verb(
                LocalVerb.PIN,
                Optional[ActivateArgs](),
                Optional[PinArgs](parsed^),
                Optional[UnpinArgs](),
                Optional[RenewArgs](),
            )
        )
    if word == "unpin":
        var matches = read_flags(args, 2, unpin_table(), UNPIN_USAGE, _path("unpin"))
        var parsed = unpin_args(matches)
        return _local(
            _verb(
                LocalVerb.UNPIN,
                Optional[ActivateArgs](),
                Optional[PinArgs](),
                Optional[UnpinArgs](parsed^),
                Optional[RenewArgs](),
            )
        )
    if word == "renew":
        var matches = read_flags(args, 2, renew_table(), RENEW_USAGE, _path("renew"))
        var parsed = renew_args(matches)
        return _local(
            _verb(
                LocalVerb.RENEW,
                Optional[ActivateArgs](),
                Optional[PinArgs](),
                Optional[UnpinArgs](),
                Optional[RenewArgs](parsed^),
            )
        )
    raise UsageError.unrecognized_subcommand(word, TOP_USAGE)


def usage_exit(error: UsageError, streams: Streams) -> UInt8:
    """Prints `error` as clap prints it (standard output for help and version, else standard error) and answers the exit status
    it asks for (`clap::Error::exit`)."""
    if error.use_stderr():
        streams.err.put(String(error))
    else:
        streams.out.put(String(error))
    return error.exit_code()


def parse_or_exit(args: List[String], streams: Streams) -> Optional[Cli]:
    """`Cli::parse_from` without the exit: the command line `args` read, or, when it is wrong or asks for help or version, its
    text printed to `streams` and `None` (the caller takes the exit status from `parse` and `usage_exit`)."""
    try:
        return Optional[Cli](parse(args))
    except error:
        _ = usage_exit(error, streams)
        return None
