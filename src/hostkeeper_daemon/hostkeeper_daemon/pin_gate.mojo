# =============================================================================
# pin_gate.mojo -- the gate a pin puts before the orders of its service.
# =============================================================================
#
# The port of `gate`, `cleared` and `deferred` of crates/hostkeeper-daemon/src/pin.rs (lines 177-243); the pin file itself
# (`look`, `write`, `remove`, `is_operator_force`) is `pin`.
#
# `gate` holds every order that is not a `force` naming the pinned version: an update, a rollback, an install or an uninstall
# of a service other than the daemon itself, and a `force` of another version, is deferred with the reason `pinned` (or
# `pin_unreadable` while the pin cannot be read) and runs nothing. A `force` of exactly the pinned version runs, and when its
# order id is an operator's (`force-<generation>`) it clears the pin once it has run to a verdict of its own, so the operator
# who forces the version the host holds hands the service back to the coordinator. A `force` of the pinned version with any
# other order id runs and leaves the pin, so the coordinator's own forces never remove a pin it cannot see. A file that is not a
# pin holds nothing and is said in the alert `not_a_pin`. `cleared` removes the pin after that force; a pin that cannot be
# removed stays and is the alert `pin_not_cleared`: the service stays held until `hostkeeper unpin`.
#
# Deviations from the Rust: Rust's `Result<Option<&ServiceName>, Reply>` is the struct `PinGate` (`held` is the `Err` arm,
# `clears` the `Ok(Some(service))` arm).
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Verdict

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.pin import (
    ALERT_NOT_A_PIN,
    ALERT_PIN_NOT_CLEARED,
    PINNED_RETRY_SECS,
    Look,
    is_operator_force,
    look,
    path,
    remove,
)
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.verb import Verb


struct PinGate(Copyable, Movable):
    """What the gate says of an order."""

    var held: Optional[Reply]
    """The order is held: answer this, and run nothing."""
    var clears: Optional[ServiceName]
    """An operator's force of the pinned version runs: remove the pin of this service after it ran."""

    def __init__(out self, var held: Optional[Reply], var clears: Optional[ServiceName]):
        self.held = held^
        self.clears = clears^


def _deferred(why: Refusal) -> Reply:
    """An order deferred by the pin, for the reason `why`."""
    return Reply.finished(
        Verdict.deferred(Optional[UInt64](PINNED_RETRY_SECS)), Optional[String](why.token()), False
    )


def gate[P: DaemonPorts](ctx: Ctx[P], verb: Verb) -> PinGate:
    """Whether the pin of the service lets `verb` run: only an update, a rollback, an install, an uninstall or a `force` of a
    service other than the daemon itself is looked at."""
    var service: ServiceName
    var forced = False
    var forced_version = String()
    var forced_id = Optional[String]()
    if verb.kind == Verb.UPDATE or verb.kind == Verb.FORCE_ROLLBACK or verb.kind == Verb.INSTALL:
        service = verb.hooked.value().service.copy()
    elif verb.kind == Verb.UNINSTALL:
        service = verb.unhooked.value().service.copy()
    elif verb.kind == Verb.FORCE:
        ref package = verb.forced.value().package
        service = package.service.copy()
        forced = True
        forced_version = package.version.as_str()
        forced_id = package.order_id.copy()
    else:
        return PinGate(Optional[Reply](), Optional[ServiceName]())
    if service.as_str() == SELF_SERVICE:
        return PinGate(Optional[Reply](), Optional[ServiceName]())
    var seen = look(path(ctx.dirs.state, service))
    if seen.kind == Look.ABSENT:
        return PinGate(Optional[Reply](), Optional[ServiceName]())
    if seen.kind == Look.NOT_A_PIN:
        ctx.alert(String(ALERT_NOT_A_PIN), "service=" + service.as_str() + ": " + seen.text)
        return PinGate(Optional[Reply](), Optional[ServiceName]())
    if seen.kind == Look.UNREADABLE:
        return PinGate(Optional[Reply](_deferred(Refusal.PIN_UNREADABLE)), Optional[ServiceName]())
    if forced and forced_version == seen.version.value().as_str():
        if is_operator_force(forced_id):
            return PinGate(Optional[Reply](), Optional[ServiceName](service^))
        return PinGate(Optional[Reply](), Optional[ServiceName]())
    return PinGate(Optional[Reply](_deferred(Refusal.PINNED)), Optional[ServiceName]())


def cleared[P: DaemonPorts](ctx: Ctx[P], service: Optional[ServiceName], reply: Reply):
    """After the `force` that `gate` let through for `service`, the version it pins: the pin removed when the force ran to a
    verdict of its own, not when it was refused, stopped without a verdict, or answered from the record as a resend. A pin that
    cannot be removed stays, and is the alert `pin_not_cleared`."""
    if not service:
        return
    if not (reply.kind == Reply.FINISHED and not reply.resent):
        return
    try:
        _ = remove(ctx.dirs.state, service.value())
    except e:
        ctx.alert(
            String(ALERT_PIN_NOT_CLEARED),
            "service=" + service.value().as_str() + ": the force to its pinned version ran: " + String(e),
        )
