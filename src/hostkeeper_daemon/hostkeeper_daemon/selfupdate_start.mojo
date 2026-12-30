# =============================================================================
# selfupdate_start.mojo -- the start's settlement of the update of hostkeeper itself.
# =============================================================================
#
# The port of `Daemon::settle_self_update` and `Daemon::activate_own_package` of crates/hostkeeper-daemon/src/selfupdate.rs
# (lines 511-562): at start, before the boot pass, the daemon settles the update of hostkeeper itself that waits for the restart,
# with its own version as the binary that runs (`hostkeeper_steps.selfupdate.settle_activating`); and runs the `activate` of its
# own package that the step record waits for, under the service's lock and the step lock (`own_package.activate_pending`).
#
# Deviations from the Rust:
#   * The two methods of `impl Daemon` are free functions over a `Ctx[P]` (a handle, so `daemon.ctx`), as `Daemon` is defined in
#     `executor`, above this module.
#   * The `clear` closure of `settle_self_update` is the struct `ClearUpdaterOld[P]`, a `BeforeConfirm`: for every service it
#     removes a `Deferred` record of an old updater (`updater_old`, `daemon_too_old`), and a record that cannot be cleared is an
#     alert (`self_update_unsettled`), never an error.
#   * The guard of the service and the step guard are released explicitly (`step^.release()`, `guard^.release()`) after the
#     `activate`, as Mojo ends a value at its last use, not at the end of the scope.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.selfupdate import BeforeConfirm, settle_activating

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.locks import Holder, ServiceGuard
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.own_package import activate_pending, needs_activate
from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.selfupdate_consts import ALERT_SELF_UPDATE, binary_dir


struct ClearUpdaterOld[P: DaemonPorts](BeforeConfirm, Movable):
    """The work the settlement does before it confirms the new binary: every service's `Deferred` record of an old updater is
    removed, so that the next order of it runs and `Status` no longer reports it. Safe to run again."""

    var ctx: Ctx[Self.P]
    var services: List[ServiceName]

    def __init__(out self, var ctx: Ctx[Self.P], var services: List[ServiceName]):
        self.ctx = ctx^
        self.services = services^

    def before_confirm(mut self) raises SelfUpdateError:
        """Clears every service's deferral; a record that cannot be cleared is an alert, not an error."""
        for i in range(len(self.services)):
            try:
                _ = self.ctx.store(self.services[i]).clear_updater_old()
            except error:
                self.ctx.alert(
                    String(ALERT_SELF_UPDATE),
                    "service=" + self.services[i].as_str() + ": a deferral was not cleared: " + String(error),
                )


def _own_service(services: List[ServiceName]) -> Optional[ServiceName]:
    """The service `hostkeeper` among `services`, when it is one."""
    for i in range(len(services)):
        if services[i].as_str() == SELF_SERVICE:
            return Optional[ServiceName](services[i].copy())
    return None


def settle_self_update[P: DaemonPorts](ctx: Ctx[P]) raises SelfUpdateError -> Settled:
    """At start, before the boot pass: settles the update of hostkeeper itself that waits for the restart, with this daemon's
    version as the binary that runs (`hostkeeper_steps.selfupdate.settle_activating`). On a confirmation, every service's
    `Deferred` record of an old updater (`updater_old`, `daemon_too_old`) is removed first, so that the next order of it runs and
    `Status` no longer reports it; a record that cannot be cleared is an alert. `Settled.NOT_PENDING` when the service
    `hostkeeper` has no state directory."""
    var services: List[ServiceName]
    try:
        services = service_dirs(ctx.dirs.state)
    except e:
        raise SelfUpdateError.from_io(e)
    var own = _own_service(services)
    if not own:
        return Settled.NOT_PENDING
    var service = own.take()
    var layout = Layout.new(binary_dir(ctx.dirs.state))
    var running = String(ctx.own_version)
    var activate: Bool
    try:
        activate = needs_activate(ctx, running)
    except e:
        raise SelfUpdateError.from_io(e)
    var clear = ClearUpdaterOld[P](ctx.copy(), services^)
    return settle_activating(layout, ctx.store(service), running, clear, activate)


def activate_own_package[P: DaemonPorts](ctx: Ctx[P]) -> Optional[OwnActivate]:
    """The `activate` of hostkeeper's own package the step record waits for, run under the service's lock and the step lock
    (`own_package.activate_pending`): at start, after the settlement, and again every `DEFER_SECS` while it defers. `None` when
    nothing waits; `Deferred` `busy`, with nothing run, while an order holds the service's lock (it runs the `activate` itself when
    it is for that version)."""
    var services: List[ServiceName]
    try:
        services = service_dirs(ctx.dirs.state)
    except:
        return None
    var own = _own_service(services)
    if not own:
        return None
    var service = own.take()
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take_for(service, Holder.own_activate())
    except held:
        return Optional[OwnActivate](
            OwnActivate.deferred(Refusal.BUSY.token(), service.as_str() + " is locked by " + String(held.holder))
        )
    var step = guard.step(ctx.step_lock)
    var out = activate_pending(ctx, service)
    step^.release()
    guard^.release()
    return out^
