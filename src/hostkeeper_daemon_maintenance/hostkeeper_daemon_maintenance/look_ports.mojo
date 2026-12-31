# =============================================================================
# look_ports.mojo -- the ports of the maintenance look: the clock, the log, the dispatcher, the source of the report.
# =============================================================================
#
# The ports of the maintenance look that crates/hostkeeper-link defines in the Rust (`UnixClock`, `Log`, `Dispatch`,
# `MaintenanceSource`; step H18 ports that crate and may unify these). Traits only, no code: every port is a type parameter, no
# `dyn`; each is a handle (copies share state). `LookAgain` is the heartbeat's request for a look at once.
#
# Deviations from the Rust:
#   * Rust hands the dispatcher a boxed `FnOnce` whose `Drop` ends the look. Mojo destroys values at last use, so the job is a
#     struct, `LookJob`, with an explicit `abandon()` that every dispatcher calls for a job it will not run. `LookJob` is
#     `Copyable`, so a dispatcher that fails to start the thread (the body is moved into it) still holds a copy to abandon.
# =============================================================================

from async_rt.runtime.named_thread import ThreadBody

from hostkeeper_proto.agent_maintenance import MaintenanceReport


trait UnixClock(Copyable, Deinitable, Movable):
    """The wall clock, as unix seconds."""

    def unix_secs(self) -> UInt64:
        """Seconds since the Unix epoch."""
        ...


trait MaintenanceLog(Copyable, Deinitable, Movable):
    """Where the look writes its lines."""

    def line(self, text: String):
        """One log line."""
        ...


trait LookJob(Copyable, ThreadBody, Movable):
    """One look, run on a worker."""

    def abandon(mut self):
        """The job will not run: the facts are looked at again at the next report."""
        ...


trait Dispatch(Copyable, Deinitable, Movable):
    """Runs a look off the caller's thread."""

    def start[J: LookJob](self, var job: J):
        """Runs `job.run()` on a worker, or calls `abandon()` on a copy when it cannot."""
        ...


trait MaintenanceSource(Copyable, Deinitable, Movable):
    """What a heartbeat asks for the report."""

    def report(self) -> MaintenanceReport:
        """The current report; never waits for a look."""
        ...


trait LookAgain(Copyable, Deinitable, Movable):
    """What a maintenance run asks once its facts have changed."""

    def look_again(self):
        """Starts a look at once."""
        ...
