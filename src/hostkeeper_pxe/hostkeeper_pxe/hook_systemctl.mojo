# =============================================================================
# hook_systemctl.mojo -- the service manager, as the steps use it: the port of crates/hostkeeper-pxe/src/hook/systemctl.rs.
# =============================================================================
#
# `systemctl <args>`, run as `/usr/bin/systemctl` with an empty environment and no standard input, its exit code returned.
# `Systemctl` is the port (the Rust trait); `HostSystemctl` runs the program through komira's `supervisor`, and the test
# kit's `FakeSystemctl` (hook_kit.mojo) answers from a queue.
#
# Deviations from the Rust: komira's supervisor starts a child with its own environment inherited when none is given, so the
# one variable `SHLVL=0` is its "no variable at all" (as hostkeeper_package's `SystemRunner` does); the child's standard output
# is read to its end and dropped (the Rust gives it /dev/null), and its standard error is read to its end and written to this
# process's standard error when the child has ended (the Rust gives it the process's own); an error is an `IoError`, and a
# program that cannot be started raises the operating system's error of the failed spawn.
# =============================================================================

from libc.fd_write_all import write_all_fd
from supervisor import ChildSpec, Supervisor

from hostkeeper_steps._sys import IoError

comptime SYSTEMCTL = "/usr/bin/systemctl"
"""Where `systemctl` is on a host."""


trait Systemctl(Copyable, Deinitable, Movable):
    """Runs `systemctl`."""

    def run(self, args: List[String]) raises IoError -> Int:
        """Runs it with `args` and returns its exit code (`-1` when a signal ended it). Raises when the program could not be
        started."""
        ...


struct HostSystemctl(Systemctl, Copyable, Movable):
    """The host's `systemctl`."""

    var program: String

    def __init__(out self, program: String):
        self.program = program.copy()

    @staticmethod
    def host() -> Self:
        """`/usr/bin/systemctl`."""
        return Self(String(SYSTEMCTL))

    @staticmethod
    def at(program: String) -> Self:
        """The program at `program`, an absolute path."""
        return Self(program)

    def run(self, args: List[String]) raises IoError -> Int:
        var spec = ChildSpec(self.program)
        for i in range(len(args)):
            spec.with_arg(args[i])
        var env = List[String]()
        env.append("SHLVL=0")
        spec.set_env(env^)
        spec.set_stdin_pipe()
        var sup = Supervisor()
        var pid = sup.spawn(spec)
        if pid < Int32(0):
            raise IoError.os(Int(-pid))
        sup.close_stdin()
        var out_fd = sup.stdout_fd()
        var err_fd = sup.stderr_fd()
        _ = sup.drain_pipe(out_fd)
        var complaint = sup.drain_pipe(err_fd)
        var info = sup.wait_exit()
        sup.close()
        if complaint.byte_length() > 0:
            try:
                _ = write_all_fd(Int32(2), complaint.as_bytes(), "systemctl")
            except:
                pass
        if info.signal != Int32(-1):
            return -1
        return Int(info.exit_code)
