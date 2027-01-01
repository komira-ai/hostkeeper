# =============================================================================
# xcode_programs.mojo -- where the `xcode` kind's programs run: by absolute path, in a directory, with a fixed environment, killed at a deadline.
# =============================================================================
#
# The port of the program runner of crates/hostkeeper-daemon/src/maintenance_hook/xcode/stage.rs (`Stage::run_program`, `PROGRAM_ENV`,
# `Runner`/`Spawn`/`Ran` of `hostkeeper_package::gh`). `xip --expand` expands into its working directory, so the stage's programs are
# run in a directory (the `ToolRunner` of the rest of the package runs in the daemon's own); each runs as root by absolute path, with
# no standard input and only `PROGRAM_ENV` as its environment, its output kept to `OUTPUT_MAX` bytes, killed at its deadline.
#
# Deviations from the Rust:
#   * the answer is a `ToolOutput`, and a program that did not start or did not end by its deadline is a `ToolFailure`, where the
#     Rust's `Ran` held `timed_out` and the spawn error was an `io::Error`;
#   * the deadline is seconds, not a boot-identified stamp: komira's `run_with_timeout` reads its own clock.
#
# Not ported: nothing of the file.
# =============================================================================

from supervisor import ChildSpec, run_with_timeout

from hostkeeper_observe.command import _why

from hostkeeper_daemon_maintenance.tool_runner import OUTPUT_MAX, ToolFailure, ToolOutput

comptime PROGRAM_PATH = "PATH=/usr/bin:/bin:/usr/sbin:/sbin"
"""The environment of each program: a fixed `PATH`, nothing inherited."""
comptime _MAX_DEADLINE_SECS: UInt64 = 31_536_000_000


trait Programs(Copyable, Deinitable, Movable):
    """The programs of the `xcode` kind: each run in a directory."""

    def run(
        self, program: String, args: List[String], cwd: String, deadline_secs: UInt64
    ) raises ToolFailure -> ToolOutput:
        """Runs `program` (an absolute path) with `args` in the directory `cwd`: how it ended, or why it did not run or finish."""
        ...


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


struct ProcessPrograms(Programs, Copyable, Movable):
    """The Mac's programs: child processes with `PROGRAM_PATH` alone as their environment."""

    def __init__(out self):
        pass

    def run(
        self, program: String, args: List[String], cwd: String, deadline_secs: UInt64
    ) raises ToolFailure -> ToolOutput:
        var spec = ChildSpec(program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        env.append(String(PROGRAM_PATH))
        spec.set_env(env^)
        spec.set_cwd(cwd)
        var limit = Int(min(deadline_secs, _MAX_DEADLINE_SECS) * 1000)
        var code = Optional[Int]()
        var stdout = List[UInt8]()
        var stderr = List[UInt8]()
        var timed_out = False
        var failed = False
        var failure = String()
        try:
            var done = run_with_timeout(spec^, limit, OUTPUT_MAX)
            timed_out = done.timed_out
            stdout = _bytes(done.stdout)
            stderr = _bytes(done.stderr)
            if done.exit.exit_code >= Int32(0):
                code = Optional[Int](Int(done.exit.exit_code))
        except e:
            failed = True
            failure = String(e)
        if failed:
            raise ToolFailure.spawn(_why(failure))
        if timed_out:
            raise ToolFailure.timed_out()
        return ToolOutput(code, stdout^, stderr^)
