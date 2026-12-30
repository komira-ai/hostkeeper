# =============================================================================
# maintenance_port.mojo -- what the sequencer of `hostkeeper_daemon_maintenance` needs of the daemon: its boot id, log, alerts and launch.
# =============================================================================
#
# New in the Mojo port (the Rust `drive` takes `&Ctx`): `DaemonRunPort[P]` implements the sequencer's `RunPort` over a `Ctx[P]` copy
# and the path of this binary: the boot id is the daemon clock's, the log and alerts are the context's (`hostkeeper daemon: ` prefix,
# `alert=` field), the launch is `maintenance_launch.run`. `run_port` makes the port of a context with `program.host_exe()`;
# `resume_maintenance` is the Rust `Daemon::resume_maintenance` (maintenance_run.rs lines 403-408) over a context.
#
# Deviations from the Rust: the port is four methods in place of the 8+ things `drive` read from `Ctx`, so the sequencer is tested
# below the daemon; a `Ctx` copy shares every handle (its `maintenance` hold included), so the port cannot hold the host twice.
# =============================================================================

from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.maintenance_machine import Launch, Outcome
from hostkeeper_steps.maintenance_record import MaintenanceRecord

from hostkeeper_daemon_maintenance.drive import RunParams, RunPort, resume_at_start
from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.maintenance_launch import run as launch_run
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.program import host_exe


struct DaemonRunPort[P: DaemonPorts](RunPort, Copyable, Movable):
    """The sequencer's port over the daemon's context."""

    var ctx: Ctx[Self.P]
    var exe: String
    """The path of this binary: the maintenance hook is launched as it."""

    def __init__(out self, var ctx: Ctx[Self.P], var exe: String):
        self.ctx = ctx^
        self.exe = exe^

    def boot_id(self) raises BootIdError -> BootId:
        """The daemon clock's boot id."""
        return self.ctx.ports.clock_port().boot_id()

    def log(self, line: String):
        """`ctx.log(line)`."""
        self.ctx.log(line)

    def alert(self, alert: String, detail: String):
        """`ctx.alert(alert, detail)`."""
        self.ctx.alert(alert, detail)

    def launch(self, dir: String, record: MaintenanceRecord, step: Launch, params: RunParams) -> Outcome:
        """`maintenance_launch.run(ctx, exe, dir, record, step, params)`."""
        return launch_run[Self.P](self.ctx, self.exe, dir, record, step, params)


def run_port[P: DaemonPorts](ctx: Ctx[P]) -> DaemonRunPort[P]:
    """The port of `ctx` with `host_exe()` as the binary."""
    return DaemonRunPort[P](ctx.copy(), host_exe())


def resume_maintenance[P: DaemonPorts](ctx: Ctx[P]) -> Optional[Driven]:
    """The maintenance turn the run record holds, resumed from where it stands on this thread (`resume_at_start` over `run_port`,
    `ctx.maintenance`, `ctx.dirs.state`); none when there is none to resume."""
    return resume_at_start[DaemonRunPort[P]](run_port(ctx), ctx.maintenance, ctx.dirs.state)
