# =============================================================================
# hello/cli.mojo -- the command line: what hello was asked to be.
# =============================================================================
#
# Port of examples/hello/src/cli.rs over komira's `cli_flags`. The update hook
# is routed by hand before the flags are read, as the Rust program does: its
# command line (`<step> [<artifact>] --params <file>`) has a positional
# argument, which `cli_flags` does not take. Everything else is `cli_flags`:
# `--port <PORT>` (1 to 65535, default 9310), `--fail-ready`, `--version`, and
# its refusals with exit status 2.
# =============================================================================

from cli_flags import CliError, Command, Flag

from hello.version import VERSION

comptime DEFAULT_PORT = 9310
"""The port the server listens on unless `--port` says otherwise."""

comptime HOOK_WORD = "update-hook"
"""The word that starts the update hook; the hook's arguments follow it."""


def is_step_word(word: String) -> Bool:
    """Whether `word` starts the update hook without `update-hook` before it:
    the launcher of a hostkeeper package may run `<hook> <step> ...`."""
    return (
        word == "prepare"
        or word == "cutover"
        or word == "verify"
        or word == "rollback"
        or word == "cleanup"
        or word == "uninstall"
    )


@fieldwise_init
struct CallKind(Equatable, ImplicitlyCopyable):
    """What the command line asks for."""

    var _value: Int

    comptime SERVE = CallKind(0)
    """Serve on `127.0.0.1:<port>`."""
    comptime HOOK = CallKind(1)
    """Run the update hook."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


struct Call(Movable):
    """A parsed command line."""

    var kind: CallKind
    var port: Int
    """The port to serve on (`SERVE`)."""
    var fail_ready: Bool
    """Answer `GET /readyz` with 503 (`SERVE`)."""
    var hook_args: List[String]
    """The hook's arguments, from the step on (`HOOK`)."""

    def __init__(
        out self, kind: CallKind, port: Int, fail_ready: Bool, var hook_args: List[String]
    ):
        self.kind = kind
        self.port = port
        self.fail_ready = fail_ready
        self.hook_args = hook_args^


def program() -> Command:
    """The flags of the server side of the command line."""
    return (
        Command("hello", "The example service of hostkeeper: an HTTP server on loopback")
        .with_version(String(VERSION))
        .flag(
            Flag.unsigned("port", "The port to listen on, on 127.0.0.1")
            .value("PORT")
            .default(String(DEFAULT_PORT))
        )
        .flag(Flag.switch("fail-ready", "Answer GET /readyz with 503"))
    )


def parse(args: List[String]) raises CliError -> Call:
    """Reads the arguments after the program name. `--version` and a refused
    command line raise the `CliError` to print (its `text`) and exit with (its
    `exit_status`)."""
    if len(args) > 0 and args[0] == HOOK_WORD:
        var rest = List[String]()
        for i in range(1, len(args)):
            rest.append(args[i])
        return Call(CallKind.HOOK, 0, False, rest^)
    if len(args) > 0 and is_step_word(args[0]):
        return Call(CallKind.HOOK, 0, False, args.copy())
    var flags = program().parse(args)
    var port = flags.unsigned("port")
    if port < 1 or port > 65535:
        var refused = flags.value_error("port", "a port is a number from 1 to 65535")
        raise refused^
    return Call(CallKind.SERVE, Int(port), flags.switch("fail-ready"), List[String]())
