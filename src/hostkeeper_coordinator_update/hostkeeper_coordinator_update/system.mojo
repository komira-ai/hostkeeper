# =============================================================================
# system.mojo -- the machine's conformers of the process and pause ports.
# =============================================================================
#
# Port of crates/xtask/src/release/real.rs (`SystemExec`, the real `Exec` and
# `ExecSealed`) and of `Sleep` of crates/xtask/src/coordinator_update.rs (the
# real `Pause`), over komira's `run_with_timeout` (`supervisor`). The Rust
# `Command::output` waits for the child with no bound; here a run is bounded
# (`RUN_LIMIT_MS`, `RUN_MAX_OUTPUT_BYTES`) because komira's runner takes both
# bounds: a program that outlives the limit is killed and answers as a failure
# whose stderr says so. The bounds are far above what `curl`, `gh` and the
# docker API calls of one update take or print (an image tarball is loaded from
# a file, not through a pipe).
# =============================================================================

from std.os import getuid

from supervisor import ChildSpec, run_with_timeout

from hostkeeper_coordinator_update._posix import usleep_micros
from hostkeeper_coordinator_update.ports import Exec, ExecSealed, Pause, Ran, Sealed

comptime RUN_LIMIT_MS: Int = 30 * 60 * 1000
"""How long one program may run: 30 minutes."""

comptime RUN_MAX_OUTPUT_BYTES: Int = 64 << 20
"""The most bytes of each of a program's two outputs that are kept: 64 MiB."""


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`, as they are, without any check."""
    var view = text.as_bytes()
    var out = List[UInt8](capacity=len(view))
    for i in range(len(view)):
        out.append(view[i])
    return out^


def _ran(var spec: ChildSpec) raises -> Ran:
    """Runs `spec` to its end (or to `RUN_LIMIT_MS`) and answers how it
    ended. Raises when the program could not be started."""
    var out = run_with_timeout(spec^, RUN_LIMIT_MS, RUN_MAX_OUTPUT_BYTES)
    if out.timed_out:
        return Ran(False, _bytes(out.stdout), _bytes("timed out after " + String(RUN_LIMIT_MS // 1000) + " s"))
    var success = out.exit.exit_code == 0 and out.exit.signal == -1
    return Ran(success, _bytes(out.stdout), _bytes(out.stderr))


struct SystemExec(Copyable, Exec, ExecSealed, Movable):
    """Starts processes: the real `Exec` and `ExecSealed`."""

    def __init__(out self):
        pass

    def spawn(mut self, program: String, args: List[String]) raises -> Ran:
        """Runs `program` (a name without `/` is looked up on `PATH`) with
        `args`, in this process's directory and with its environment. Raises
        when it could not be started, with the supervisor's text."""
        var spec = ChildSpec(program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        return _ran(spec^)

    def spawn_sealed(mut self, run: Sealed) raises -> Ran:
        """Runs `run.program` in `run.cwd` with exactly `run.env`: nothing of
        this process's own environment reaches it. Raises when it could not be
        started."""
        var spec = ChildSpec(run.program)
        for i in range(len(run.args)):
            spec.with_arg(run.args[i])
        spec.set_env(run.env.copy())
        spec.set_cwd(run.cwd)
        return _ran(spec^)


comptime USLEEP_MAX: UInt32 = 999_999
"""The longest one usleep(3) call is asked: POSIX lets usleep refuse a
million microseconds or more."""


trait Usleep(Movable, Deinitable):
    """Where the pause sleeps: one usleep(3) call of `micros` microseconds."""

    def usleep(mut self, micros: UInt32):
        """Sleeps `micros` microseconds."""
        ...


struct LibcUsleep(Copyable, Movable, Usleep):
    """The machine's usleep(3)."""

    def __init__(out self):
        pass

    def usleep(mut self, micros: UInt32):
        """Sleeps `micros` microseconds."""
        usleep_micros(micros)


struct SleepPause[U: Usleep](Movable, Pause):
    """The real pause: sleeps the seconds it is asked (`Sleep` of the Rust),
    one second as two usleep calls (`USLEEP_MAX` and the one microsecond
    left), so a signal that wakes a call ends at most that second."""

    var sleeper: Self.U
    """Where it sleeps: `LibcUsleep` on a host."""

    def __init__(out self, var sleeper: Self.U):
        self.sleeper = sleeper^

    def pause(mut self, secs: UInt64):
        """Sleeps `secs` seconds."""
        for _ in range(Int(secs)):
            self.sleeper.usleep(USLEEP_MAX)
            self.sleeper.usleep(1_000_000 - USLEEP_MAX)


def host_pause() -> SleepPause[LibcUsleep]:
    """The pause of a host: `SleepPause` over usleep(3)."""
    return SleepPause[LibcUsleep](LibcUsleep())


def effective_uid() -> Int:
    """The user id the offline `gh` and its trusted root may be owned by
    besides root. The Rust reads the effective uid (`geteuid`); this reads
    `os.getuid`, the real uid. The unit runs as root, where both are 0, and the
    program is not installed set-user-id, so they are the same."""
    return Int(getuid())
