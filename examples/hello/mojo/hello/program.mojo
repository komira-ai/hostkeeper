# =============================================================================
# hello/program.mojo -- the whole program, run from the command line.
# =============================================================================
#
# Port of examples/hello/src/main.rs: the program's `main` only forwards its
# arguments here and exits with what this returns. The update hook runs on the
# machine's ports: the real units, the real server, the machine's `stat` of
# the record directory, and no kill point (`NoKillPoints`). No setting is read from
# the environment.
# =============================================================================

from std.sys import stderr, stdout

from cli_flags import CliError
from cli_flags.error import output_fd
from hostkeeper_hook import FdStat

from hello.cli import CallKind, parse
from hello.hook import Hook, NoKillPoints
from hello.ports import HttpProbe, ProcessRunner
from hello.server import serve


def run_hook(args: List[String]) -> Int:
    """Runs one step of the update hook on the machine and returns its exit
    status, having printed its report line and its log."""
    var hook = Hook(ProcessRunner(), HttpProbe(), NoKillPoints())
    var stat = FdStat()
    var end = hook.run(args, stat)
    print(end.stderr, end="", file=stderr)
    print(end.stdout, end="")
    return end.code


def run(args: List[String]) -> Int:
    """Runs hello with the arguments after the program name and returns the
    exit status."""
    try:
        var call = parse(args)
        if call.kind == CallKind.HOOK:
            return run_hook(call.hook_args)
        return serve(call.port, call.fail_ready)
    except e:
        return report_cli(e)


def report_cli(error: CliError) -> Int:
    """Prints a refused command line (or the version) where `cli_flags` puts
    it and returns its exit status."""
    if output_fd(error) == 1:
        print(error.text, end="", file=stdout)
    else:
        print(error.text, end="", file=stderr)
    return error.exit_status
