# =============================================================================
# verbs_uninstall.mojo -- the `uninstall` verb: the uninstall of a service under its lock.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/uninstall.rs. The uninstall (`uninstall.uninstall`) stops the service's units,
# runs its `uninstall` hook step, unlinks and removes its package and its step records, in the order of design section 4.7. It
# runs under the service's lock, never waited for: another order of the service is `busy`, and a resend while the uninstall runs
# answers that it runs. How it ended is kept for `Status` while the daemon runs (`Ctx.record_uninstall`).
#
# Deviations from the Rust:
#   * `Result<ServiceGuard, Held>` is `raises Held`, and the guard's last use is `settle_guard`, which keeps the lock when a
#     step could not be stopped (`unstopped`) and lets it go otherwise (the Rust `guard.keep()` / `drop(guard)`).
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.locks import Holder, ServiceGuard
from hostkeeper_daemon.order_types import Unhooked
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.uninstall import uninstall
from hostkeeper_daemon.verbs_update import settle_guard, while_held


def run[P: DaemonPorts](ctx: Ctx[P], order: Unhooked) -> Reply:
    """The coordinator's `uninstall`: `service` uninstalled under its lock, for the order's try."""
    return locked(ctx, order.service, order.order_try)


def locked[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, order_try: UInt64) -> Reply:
    """The uninstall of `service` under its lock, for the order's try `order_try` (0 when the daemon's start resumes it). A step
    that could not be stopped keeps the service locked."""
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take_for(service, Holder.uninstall())
    except held:
        return while_held(service, held, Holder.uninstall())
    var reply = uninstall(ctx, service)
    ctx.record_uninstall(service, reply, order_try)
    return settle_guard(guard^, reply^)
