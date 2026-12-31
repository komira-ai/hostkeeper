# =============================================================================
# systemd_spawn.mojo -- the real `Spawner` of the systemd step launcher: it runs `systemd-run` and `systemctl` with no input and
# reads both of their output streams to their end into a `Ring` each. It is the only code of the daemon that starts these two
# programs.
# =============================================================================
#
# The port of `SystemdRunProcess` of crates/hostkeeper-steps/src/systemd.rs.
#
# Deviations from the Rust:
#   * The environment of the child is the one entry `LC_ALL=C`, where Rust's is empty: komira's `ChildSpec.set_env` reads an empty
#     list as "inherit the daemon's own environment", so an empty environment cannot be asked for. `systemd-run` and `systemctl`
#     are given absolute paths and need no `PATH`; `LC_ALL=C` keeps the text of what they print the same on every host. No
#     environment variable is read here.
#   * The two pipes are read by one loop on non-blocking descriptors (komira's `Supervisor`, as `hostkeeper_openrc.launcher_parts`
#     `Capture` does), not by a thread for each stream; the loop ends when the child has been reaped and both pipes have
#     reached their end, so a descendant that holds a pipe open is waited for, as Rust's `io::copy` threads wait for it.
#   * No input: the child's standard input is a pipe that is closed at once, which reads as the end, as `Stdio::null()` does.
#   * A program that cannot be started is the `IoError` of the errno komira reports.
# =============================================================================

from supervisor import ChildSpec, Supervisor

from hostkeeper_openrc.launcher_parts import Capture
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.step_log import Captured

from hostkeeper_daemon.systemd_command import Program, Spawner, SYSTEMCTL_PATH, SYSTEMD_RUN

comptime POLL_MS: Int = 50
"""How long the reading loop waits for output on a pipe at most, in real time, before it looks at the child again."""
comptime CHILD_ENVIRONMENT = "LC_ALL=C"
"""The one entry of the environment of a child (the module's header says why it is not empty)."""


struct SystemdRunProcess(Spawner, Copyable, Movable):
    """The real spawner: runs `systemd-run` and `systemctl` with no input, and reads standard output and standard error at once,
    so that a hook that writes much to one of them is never blocked on a full pipe while the other is read."""

    var systemd_run: String
    """The file that is run for `Program.SYSTEMD_RUN`."""
    var systemctl: String
    """The file that is run for `Program.SYSTEMCTL`."""

    def __init__(out self, systemd_run: String, systemctl: String):
        """Other programs in their place: the tests' stand-in."""
        self.systemd_run = systemd_run.copy()
        self.systemctl = systemctl.copy()

    @staticmethod
    def system() -> Self:
        """The host's programs: `SYSTEMD_RUN` and `SYSTEMCTL_PATH`."""
        return Self(String(SYSTEMD_RUN), String(SYSTEMCTL_PATH))

    def program(self, program: Program) -> String:
        """The file that is run for `program`."""
        if program == Program.SYSTEMD_RUN:
            return self.systemd_run.copy()
        return self.systemctl.copy()

    def spawn(self, program: Program, args: List[String]) raises IoError -> Captured:
        var spec = ChildSpec(self.program(program))
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        env.append(String(CHILD_ENVIRONMENT))
        spec.set_env(env^)
        spec.set_stdin_pipe()
        var sup = Supervisor()
        var pid = sup.spawn(spec)
        if pid <= Int32(0):
            raise IoError.os(Int(-pid))
        # The input is at its end, as Rust's `Stdio::null()` reads.
        sup.close_stdin()
        _ = sup.set_nonblocking(sup.stdout_fd())
        _ = sup.set_nonblocking(sup.stderr_fd())
        var cap = Capture()
        while True:
            var got = cap.pump(sup)
            # The reap is cached: asking again after the child has ended answers the same.
            var ended = sup.try_wait().collected
            if ended and cap.finished():
                break
            if got:
                continue
            cap.wait(sup, POLL_MS)
        var info = sup.wait_exit()
        sup.close()
        var code = Optional[Int]()
        if info.signal == Int32(-1) and info.exit_code >= Int32(0):
            code = Optional[Int](Int(info.exit_code))
        return Captured(code^, cap.out.copy(), cap.err.copy())
