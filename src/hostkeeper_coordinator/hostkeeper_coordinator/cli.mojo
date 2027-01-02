# =============================================================================
# cli.mojo -- the program `hostkeeper-coordinator`: its verbs, what each prints and the exit status.
# =============================================================================
#
# The port of `main`, `main_with_clock` and `start` of crates/hostkeeper-coordinator/src/config.rs (`config_clocked.rs`) over komira's
# `cli_flags`, and of the exits of `backup::finish`:
#
#   hostkeeper-coordinator serve [--config <file>] --heartbeat-listen <addr> --private-listen <addr> ... (flags_serve.mojo)
#   hostkeeper-coordinator ssh-ca init --out <dir>
#   hostkeeper-coordinator ssh-ca sign --ca-key-file <file> --public-key-file <file> --host-id <id> --operator <name> [--ttl-s <secs>]
#   hostkeeper-coordinator check-ca enrollment --key-file <file> --certificate-file <file> --ca-sha256 <hex>
#   hostkeeper-coordinator check-ca ssh --key-file <file> --public-file <file>
#
# Exit status: 0 for `--help`, `--version` and a serve that stopped on SIGINT or SIGTERM or a verb that finished; 1 for a serve that
# did not start (`hostkeeper-coordinator: <why>` on standard error) and a verb that was refused (verbs.mojo); 2 for a command line that
# does not parse, a file of flags that holds none (`hostkeeper-coordinator: <why>`), a flag or a verb this build does not serve.
#
# Differences from the Rust, stated:
# - `backup`, `restore` and `export` are refused BY NAME before the command line is read (`hostkeeper-coordinator: <verb> is not
#   served by this build: the file store and its verbs stay with the Rust release`, exit 2): the file store stays with the Rust
#   release.
# - The program's arguments do not hold its own name: `main_with(args, ...)` takes what follows it.
# - The serve is a port (`ServeRun`), as `hostkeeper_pxe.cli` has it: `run_with` reads and checks the command line and hands the
#   flags to it; `ProgramServe` is the real one, `build` and `run` of start.mojo over the process's own ports. A test gives `run_with`
#   a serve of its own, so that the exits and the texts are held without a start.
# =============================================================================

from std.io import RawFileDescriptor

from cli_flags import CliError, Parsed

from hostkeeper_coordinator.flags import CheckCaCall, SshCaCall, program
from hostkeeper_coordinator.flags_file import RealFlagsFile, expand
from hostkeeper_coordinator.flags_serve import ServeFlags
from hostkeeper_coordinator.start import StartIo, build, run
from hostkeeper_coordinator.start_error import EXIT_START, StartError
from hostkeeper_coordinator.verbs import check_ca, ssh_ca
from hostkeeper_coordinator.version import PROGRAM

comptime EXIT_USAGE: Int = 2
"""The exit status of a command line that is refused, as `clap` exits."""


def file_store_verb(word: String) -> Bool:
    """Whether `word` names a verb of the file store: `backup`, `restore` or `export`."""
    return word == "backup" or word == "restore" or word == "export"


trait ServeRun(Movable):
    """How `serve` is run once its flags parse: `build` and `run` of the start. It returns the exit status of a serve that stopped,
    and raises the `StartError` of one that did not start."""

    def serve(mut self, flags: ServeFlags) raises StartError -> Int:
        ...


struct ProgramServe(Movable, ServeRun):
    """`serve` on the process's own ports: the start's `build` and `run` over `StartIo.program()` (the start line on standard output,
    the logs on standard error, SIGINT and SIGTERM as the stop, the monotonic clock, real sockets)."""

    def __init__(out self):
        pass

    def serve(mut self, flags: ServeFlags) raises StartError -> Int:
        var io = StartIo.program()
        var parts = build(flags, io)
        return run(parts^, io)


def _print(error: CliError, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """What the parser refused, where it is printed (the help and the version on `out`, a refusal on `err`); the exit status."""
    if error.to_stdout():
        out.write(error.text)
    else:
        err.write(error.text)
    return error.exit_status


def run_with[S: ServeRun](args: List[String], mut serve: S, mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """Reads `args` (the words after the program's name) and runs the verb: `serve` through `serve`, `ssh-ca` and `check-ca` through
    verbs.mojo. Returns the exit status."""
    if len(args) > 0 and file_store_verb(args[0]):
        err.write(
            PROGRAM,
            ": ",
            args[0],
            " is not served by this build: the file store and its verbs stay with the Rust release\n",
        )
        return EXIT_USAGE
    var expanded: List[String]
    try:
        expanded = expand(args, RealFlagsFile())
    except why:
        err.write(PROGRAM, ": ", why.text, "\n")
        return EXIT_USAGE
    var parsed: Parsed
    try:
        parsed = program().parse(expanded)
    except e:
        return _print(e, out, err)
    var verb = parsed.subcommand_name()
    if verb == "serve":
        var flags: ServeFlags
        try:
            flags = ServeFlags.from_parsed(parsed.subcommand())
        except e:
            return _print(e, out, err)
        var code = 0
        var refused = Optional[String]()
        try:
            code = serve.serve(flags)
        except why:
            refused = Optional[String](why.text.copy())
        if refused:
            err.write(PROGRAM, ": ", refused.value(), "\n")
            return EXIT_START
        return code
    if verb == "ssh-ca":
        var call: SshCaCall
        try:
            call = SshCaCall.from_parsed(parsed.subcommand())
        except e:
            return _print(e, out, err)
        return ssh_ca(call, out, err)
    var check: CheckCaCall
    try:
        check = CheckCaCall.from_parsed(parsed.subcommand())
    except e:
        return _print(e, out, err)
    return check_ca(check, out, err)


def main_with(args: List[String], mut out: Some[Writer], mut err: Some[Writer]) -> Int:
    """The program: `run_with` over the real serve. `args` are the words after the program's name."""
    var serve = ProgramServe()
    return run_with(args, serve, out, err)


def main_process(args: List[String]) -> Int:
    """`main_with` over this process's standard output and error: what the program's `main` forwards to."""
    var out = RawFileDescriptor(Int32(1))
    var err = RawFileDescriptor(Int32(2))
    return main_with(args, out, err)
