# =============================================================================
# verbs_maintain_halt.mojo -- `maintain` with action RETRY or PUT_BACK: what an operator does with a halted turn.
# =============================================================================
#
# The port of `act_on_halt` and `holds_host` of crates/hostkeeper-daemon/src/verbs/maintain.rs (lines 120-220). The record of the
# order: none, or the record of another order or run, is `not_halted`. The try: lower than the record's is `stale_try`; the record's
# own is a resend (answered, or resumed, as for a `RUN`, so an action delivered twice acts once). The halt: a higher try on a turn
# that is not halted is `not_halted` and nothing is written; on a halted turn the record is written with the halt lifted and the
# order's try (`Event.retried`, `Event.put_back`), then the turn goes on. A `RETRY` of a repair turn under a higher try is
# `invalid_order`. Neither action runs a `rollback`. A write that fails is `store_failed`, nothing has run.
# Deviations from the Rust: split from `verbs_maintain` (the file budget); the caller holds the host's sequencer; the boot id of a
# retry is `ctx.ports.clock_port().boot_id()` (an error is none, as `.ok()`); the log line writes the Action's Display.
# =============================================================================

from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_machine import Action, Ending, Event, Turn, next_action, transition
from hostkeeper_steps.maintenance_record import MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceStore

from hostkeeper_daemon_maintenance.drive import drive, unfinished
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.maintenance_driven import driven_reply
from hostkeeper_daemon.maintenance_port import run_port
from hostkeeper_daemon.order_types import Maintained, TurnAction
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply


def stale_try(order_id: String, order_try: UInt64, record_try: UInt64) -> Reply:
    """The refusal `stale_try`: `order <id> try <n> is older than try <m>, which the maintenance record holds`."""
    return Reply.refused(
        Refusal.STALE_TRY,
        "order "
        + order_id
        + " try "
        + String(order_try)
        + " is older than try "
        + String(record_try)
        + ", which the maintenance record holds",
    )


def holds_host(record: MaintenanceRecord) -> Bool:
    """Whether the turn of `record` keeps another turn off the host: it launches a step, waits for a reboot, or is halted."""
    var action = next_action(record)
    if action.kind == Action.LAUNCH or action.kind == Action.WAIT:
        return True
    return action.ending.kind == Ending.HALTED


def resend_reply[P: DaemonPorts](ctx: Ctx[P], store: MaintenanceStore, var record: MaintenanceRecord) -> Reply:
    """The answer to the order whose record is `record` and whose try is not below it: `drive` from where it stands, `resent` when
    the turn had ended."""
    var resent = not unfinished(record)
    return driven_reply(drive(run_port(ctx), store, record^), resent)


def act_on_halt[
    P: DaemonPorts
](ctx: Ctx[P], store: MaintenanceStore, held: Optional[MaintenanceRecord], order: Maintained) -> Reply:
    """A RETRY or PUT_BACK of the halted turn `held` (the module's list); the caller holds the host's sequencer."""
    var run_id = order.params.run_id()
    if not held:
        return Reply.refused(Refusal.NOT_HALTED, "no maintenance turn is held on this host")
    var record = held.value().copy()
    if record.order_id != order.order_id or record.run_id != run_id:
        return Reply.refused(
            Refusal.NOT_HALTED,
            "the maintenance record holds order "
            + record.order_id
            + " of run "
            + record.run_id
            + ", not order "
            + order.order_id
            + " of run "
            + run_id,
        )
    var order_try = order.order_try
    if order_try < record.order_try:
        return stale_try(order.order_id, order_try, record.order_try)
    if order_try == record.order_try:
        return resend_reply(ctx, store, record^)
    if order.action == TurnAction.RETRY and record.repairs():
        return Reply.refused(
            Refusal.INVALID_ORDER,
            "the maintenance turn of order "
            + record.order_id
            + " (run "
            + record.run_id
            + ") is a repair turn, which is not retried: it is put back",
        )
    var event: Event
    if order.action == TurnAction.RETRY:
        var boot = Optional[BootId]()
        try:
            boot = Optional[BootId](ctx.ports.clock_port().boot_id())
        except:
            pass
        event = Event.retried(order_try, boot^)
    else:
        event = Event.put_back(order_try)
    var turn: Turn
    try:
        turn = transition(record, event^)
    except:
        return Reply.refused(
            Refusal.NOT_HALTED,
            "the maintenance turn of order "
            + record.order_id
            + " (run "
            + record.run_id
            + ") stands at "
            + String(next_action(record))
            + ", and is not halted",
        )
    var next = turn.record.copy()
    try:
        store.save(next)
    except error:
        return Reply.refused(Refusal.STORE_FAILED, String(error))
    var what = String("puts back")
    if order.action == TurnAction.RETRY:
        what = String("retries")
    # A Put back keeps the halt's reason as its note, a halt read from a repair turn's record included; a Retry lifts the halt the
    # record held.
    var halt = String()
    if next.put_back:
        halt = next.put_back.value().copy()
    elif record.halted:
        halt = record.halted.value().copy()
    ctx.log(
        "maintenance run "
        + next.run_id
        + ": order "
        + next.order_id
        + " try "
        + String(next.order_try)
        + " "
        + what
        + " the turn halted at "
        + halt
        + "; next: "
        + String(turn.action)
    )
    return driven_reply(drive(run_port(ctx), store, next^), False)
