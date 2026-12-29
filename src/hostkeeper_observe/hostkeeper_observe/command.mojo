# =============================================================================
# command.mojo -- the real `CommandRunner`: a child process with its standard output read to a cap, ended at its deadline.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/command.rs, over komira's `supervisor.run_with_timeout`. The child's standard
# error is discarded (read, counted and not kept). If the child's output has not ended by the deadline, its process group is
# killed and reaped, and the run is `RunError.timed_out` naming the program (the first word of the argv). The deadline bounds
# the wait for the child's output to end, which for `systemctl show` is its exit.
#
# The child has the daemon's environment less `MANAGER_ONLY`, the variables systemd sets for the daemon's own process: its
# notify socket, its watchdog and the sockets passed to it. A child that kept `NOTIFY_SOCKET` would speak to systemd as the
# daemon; systemd's own tools, `systemctl` among them, send their exit status there when it is set, which systemd refuses from
# any process but the daemon's main one (the unit's `NotifyAccess=` is `main`, the default of `Type=notify`).
#
# Deviations from the Rust:
# - The child's standard input is at its end at once (komira closes the pipe after the spawn), where the Rust holds a pipe
#   open and unwritten until the output has ended; a program that reads its input sees an empty one in both.
# - The whole output is read and counted, and the first `max_stdout` bytes are kept, so a child that prints without end runs
#   to its deadline, where the Rust closes the pipe after the cap and stops it. `truncated` is whether more was printed than
#   kept.
# - The deadline kills the child's whole process group (the child leads its own), not the child alone.
# - A child that ends by a signal has no exit code (as Rust's `status.code()`).
# - `MANAGER_ONLY` is the function `manager_only()`: a list of strings cannot be a `comptime`.
# - The environment is given to the child whole (`child_env`), because komira reads an empty list of variables as "inherit":
#   an environment with nothing left in it is refused (`RunError.failed`), which the Rust, whose `env_remove` can leave an
#   empty environment, does not do.
# - A program that cannot start fails with the text of the operating-system error that komira reports (`<strerror text>
#   (os error N)`), as the Rust.
# =============================================================================

from supervisor import ChildSpec, run_with_timeout
from supervisor.supervisor import process_environ

from hostkeeper_observe.error import RunError
from hostkeeper_observe.ports import CommandOutput, CommandRunner
from hostkeeper_steps._sys import IoError

comptime MAX_STDOUT: Int = 64 * 1024
"""The standard output kept unless told otherwise: far above what `systemctl show` prints for the properties of one unit."""

comptime _MAX_LIMIT_MS: UInt64 = 1152921504606846976
"""The longest deadline passed to komira: a longer one is this long (a bound of 36 million years)."""


def manager_only() -> List[String]:
    """The variables of the daemon's environment no child is given: those of sd_notify(3) and of sd_listen_fds(3), which
    belong to the process systemd started."""
    var out = List[String]()
    out.append("NOTIFY_SOCKET")
    out.append("WATCHDOG_USEC")
    out.append("WATCHDOG_PID")
    out.append("LISTEN_FDS")
    out.append("LISTEN_PID")
    out.append("LISTEN_FDNAMES")
    return out^


def _name_of(entry: String) -> String:
    """The name of the variable `entry` (`NAME=value`): what comes before the first `=`, the whole entry when it has none."""
    var bytes = entry.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("=")):
            return String(entry[byte=:i])
    return entry.copy()


def child_env(program: String, environ: List[String]) raises RunError -> List[String]:
    """`environ` (entries `NAME=value`) less the variables of `manager_only()`, in their order. Nothing left is refused,
    for komira reads an empty environment as the parent's own, the service manager's variables with it."""
    var dropped = manager_only()
    var kept = List[String]()
    for i in range(len(environ)):
        var name = _name_of(environ[i])
        var drop = False
        for k in range(len(dropped)):
            if name == dropped[k]:
                drop = True
        if not drop:
            kept.append(environ[i].copy())
    if len(kept) == 0:
        raise RunError.failed(
            program,
            "nothing is left of the environment once the service manager's variables are dropped, and an empty one cannot be given",
        )
    return kept^


def _why(text: String) -> String:
    """What komira's error text says as the operating system's error: its text ends `errno N` when a program could not
    start; any other text stands as it is."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    var start = end
    while start > 0 and bytes[start - 1] >= UInt8(ord("0")) and bytes[start - 1] <= UInt8(ord("9")):
        start -= 1
    var marker = "errno ".as_bytes()
    if start == end or start < len(marker):
        return text.copy()
    for k in range(len(marker)):
        if bytes[start - len(marker) + k] != marker[k]:
            return text.copy()
    var code = 0
    for k in range(start, end):
        code = code * 10 + (Int(bytes[k]) - ord("0"))
    return String(IoError.os(code))


struct ProcessRunner(CommandRunner, Copyable, Movable):
    """Runs programs as child processes."""

    var max_stdout: Int
    """How many bytes of a child's standard output are kept."""

    def __init__(out self, max_stdout: Int):
        self.max_stdout = max_stdout

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        if len(argv) == 0:
            raise RunError.empty()
        var program = argv[0].copy()
        var spec = ChildSpec(program)
        for i in range(1, len(argv)):
            spec.with_arg(argv[i])
        spec.set_env(child_env(program, process_environ()))
        var limit = Int(min(deadline_ms, _MAX_LIMIT_MS))
        var out_text = String()
        var out_cut = False
        var code = Optional[Int32]()
        var timed_out = False
        var failed = False
        var failure = String()
        try:
            var done = run_with_timeout(spec^, limit, self.max_stdout)
            timed_out = done.timed_out
            out_text = done.stdout.copy()
            out_cut = done.stdout_cut()
            if done.exit.exit_code >= Int32(0):
                code = Optional[Int32](done.exit.exit_code)
        except e:
            failed = True
            failure = String(e)
        if failed:
            raise RunError.failed(program, _why(failure))
        if timed_out:
            raise RunError.timed_out(program)
        var stdout = List[UInt8]()
        for b in out_text.as_bytes():
            stdout.append(b)
        return CommandOutput(code^, stdout^, out_cut)
