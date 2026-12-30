# =============================================================================
# collect_listing.mojo -- a package manager's listing, and the wait for its lock.
# =============================================================================
#
# Ports crates/hostkeeper-daemon/src/maintenance_collect.rs lines 207 to 331: `listing` (a program's exit code and standard output
# when it exited with an accepted code), `checked`, `LockHeld`, `LockWaiter`, `SleepWaiter` and `LockWait` (a listing run again
# while the package manager's lock is held, at most `bound_secs`, `LOCK_POLL_SECS` between tries).
#
# Deviations from the Rust:
#   * The program and the deadline are arguments of `listing` (the Rust `Launchctl` holds them).
#   * `LockHeld` is a trait with a static method used only as a type parameter (the Rust passes a `fn` pointer; no pointer types in
#     Mojo APIs here): `LockWait.listing[T, H]`.
#   * `SleepWaiter.new()` (a closure) is dropped; tests implement `LockWaiter` directly (`testing_tool.RecordedWaits`).
#   * `LockWait.host()` is the function `host_lock_wait`; `LockWait` is generic over its waiter, not an `Arc<dyn LockWaiter>`.
#   * Texts: `<what> wrote 65536 bytes or more, which may have been cut`, and `the package manager's lock was held for <waited>s of
#     <bound>s: <exit_failure>`.
# =============================================================================

from hostkeeper_install.repository_wait import LOCK_POLL_SECS
from hostkeeper_steps._sys import sleep_secs

from hostkeeper_daemon_maintenance.texts import sat_sub_u64
from hostkeeper_daemon_maintenance.tool_runner import OUTPUT_MAX, ToolOutput, ToolRunner, exit_failure, run_tool


def _checked(output: ToolOutput, what: String, codes: List[Int]) raises String -> Tuple[Int, String]:
    """The exit code and standard output of `output` when it exited with one of `codes`; else why not."""
    if output.code:
        var code = output.code.value()
        var accepted = False
        for i in range(len(codes)):
            if codes[i] == code:
                accepted = True
        if accepted:
            if len(output.stdout) >= OUTPUT_MAX:
                raise what + " wrote " + String(OUTPUT_MAX) + " bytes or more, which may have been cut"
            return (code, output.stdout_text())
    raise exit_failure(what, output, True)


def listing[
    T: ToolRunner
](
    tool: T, what: String, program: String, args: List[String], codes: List[Int], deadline_secs: UInt64
) raises String -> Tuple[Int, String]:
    """Runs `program` with `args` (`what` names the step) and gives its exit code and standard output when it exited with one of
    `codes`; else why not: it did not run, did not end by its deadline, exited with another code (with the first line of its
    standard error), or wrote `OUTPUT_MAX` bytes or more to its standard output, which may have been cut. The reason names `what`
    and never the arguments."""
    return _checked(run_tool(tool, what, program, args, deadline_secs), what, codes)


trait LockHeld:
    """Whether a run of a package manager's program found its lock held: each package manager's own."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        """From the exit code and the standard output and standard error joined (`out`, a newline, `err`)."""
        ...


trait LockWaiter(Copyable, Deinitable, Movable):
    """The wait between two tries of a program whose lock is held."""

    def wait(self, secs: UInt64):
        """Waits `secs` seconds."""
        ...


struct SleepWaiter(LockWaiter, Copyable, Movable):
    """A wait made by a sleep: the host's is the thread's."""

    def __init__(out self):
        pass

    @staticmethod
    def host() -> Self:
        """The host's wait: the thread sleeps."""
        return Self()

    def wait(self, secs: UInt64):
        """Sleeps `secs` seconds."""
        sleep_secs(secs)


struct LockWait[W: LockWaiter](Copyable, Movable):
    """How a look waits for a package manager's lock that another process holds (an `apt-get` of the repository installer,
    unattended-upgrades, an operator's `dnf`): a program that finds it held is run again every `LOCK_POLL_SECS` seconds, the wait
    made by its `LockWaiter`, for at most `bound_secs` per run of a program (the daemon's `--package-lock-wait-secs`, which is the
    maintenance hook's bound too). The package managers' own timeouts are not used: apt's `DPkg::Lock::Timeout` does not reach the
    lock of the lists directory, which `apt-get update` takes, and dnf waits with no bound of its own."""

    var waiter: Self.W
    var bound_secs: UInt64

    def __init__(out self, var waiter: Self.W, bound_secs: UInt64):
        self.waiter = waiter^
        self.bound_secs = bound_secs

    @staticmethod
    def new(var waiter: Self.W, bound_secs: UInt64) -> Self:
        """The wait of at most `bound_secs`, made by `waiter`."""
        return Self(waiter^, bound_secs)

    def listing[
        T: ToolRunner, H: LockHeld
    ](
        self,
        tool: T,
        what: String,
        program: String,
        args: List[String],
        codes: List[Int],
        deadline_secs: UInt64,
    ) raises String -> Tuple[Int, String]:
        """`listing`, run again while `H.held` says the lock is held, waiting `LOCK_POLL_SECS` between two tries (less before the
        last, so the wait is the bound and never more). A lock still held once the bound is waited is `the package manager's lock
        was held for <waited>s of <bound>s: ` and then the run's failure."""
        var waited: UInt64 = 0
        while True:
            var output = run_tool(tool, what, program, args, deadline_secs)
            var text = output.stdout_text() + "\n" + output.stderr_text()
            if not H.held(output.code, text):
                return _checked(output, what, codes)
            var left = sat_sub_u64(self.bound_secs, waited)
            if left == 0:
                raise "the package manager's lock was held for " + String(waited) + "s of " + String(
                    self.bound_secs
                ) + "s: " + exit_failure(what, output, True)
            var pause = min(left, LOCK_POLL_SECS)
            self.waiter.wait(pause)
            waited += pause


def host_lock_wait(bound_secs: UInt64) -> LockWait[SleepWaiter]:
    """The host's wait of at most `bound_secs`: the thread sleeps."""
    return LockWait[SleepWaiter](SleepWaiter.host(), bound_secs)
