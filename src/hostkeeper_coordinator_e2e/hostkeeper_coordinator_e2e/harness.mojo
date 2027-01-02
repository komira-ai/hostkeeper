# =============================================================================
# hostkeeper_coordinator_e2e/harness.mojo -- `hostkeeper-coordinator` as a child process
# =============================================================================
#
# Starts the `hostkeeper-coordinator` program the test was given (staged at `hostkeeper-coordinator/`, its runnable
# directory: the binary and the runtime libraries beside it) as a child
# process through komira's `supervisor`, its input an empty pipe that is
# closed at once, and waits for it to exit, reading its output and error
# streams to their ends.
"""`hostkeeper-coordinator` run as a child process, its output and exit status read by the
test."""

from runtime_paths import data_path
from supervisor import ChildSpec, ExitInfo, Supervisor


def coordinator_path() raises -> String:
    """The staged program."""
    return data_path("hostkeeper-coordinator/hostkeeper-coordinator")


struct Ran(Movable):
    """How a run of the program ended: its exit status (-1 when a signal ended it)
    and its output and error text (the bytes as written)."""

    var status: Int
    var out: String
    var err: String

    def __init__(out self, info: ExitInfo, var out: String, var err: String):
        self.status = Int(info.exit_code)
        self.out = out^
        self.err = err^


def run_coordinator(args: List[String]) raises -> Ran:
    """Runs `hostkeeper-coordinator` with `args`, its input closed,
    until it exits. Raises when the program does not start."""
    var spec = ChildSpec(coordinator_path())
    for a in args:
        spec.with_arg(a)
    spec.set_stdin_pipe()
    var sup = Supervisor()
    if sup.spawn(spec) <= 0:
        raise Error("hostkeeper-coordinator did not start: " + coordinator_path())
    sup.close_stdin()
    var both = sup.drain_both(sup.stdout_fd(), sup.stderr_fd())
    var info = sup.wait_exit()
    sup.close()
    return Ran(info, both[0], both[1])
