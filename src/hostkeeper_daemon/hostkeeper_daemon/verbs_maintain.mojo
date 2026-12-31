# =============================================================================
# verbs_maintain.mojo -- `maintain`: a host's turn of a maintenance run, run by the sequencer over the run record.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/maintain.rs (docs/design/maintenance-updates.md, sections 4.2, 5.1 to 5.4 and 5.7).
# The order is checked as it is decoded (`order_types.Maintained`, `verb.Verb.decode`). A `RUN` starts the host's turn. Then, in this
# order: 1 one sequencer (a resend of the turn that runs is `Running`; any other `maintain` is refused `busy`); 2 the order the
# record holds (a record that does not read is refused `record_unreadable`/`record_newer`; the order's own record is never started
# twice: a lower try is `stale_try`, the same or a higher one resumes the turn where its record stands, or answers its end again
# `resent`); 3 one turn at a time (another order while the record's turn is unfinished or halted is `busy`); 4 no package step at
# once (a lock held, a step record not finished, an uninstall under way: `busy`); 5 the plan (`planned_services`; a release that
# cannot be read is `release_unreadable`), then the run's parameters and the record of the new turn are written (a failure is
# `store_failed`, nothing has run). A `RETRY` or `PUT_BACK` is `verbs_maintain_halt`. The turn then runs on the caller's thread to its
# end, or to a reboot it waits for: `Finished`, `Running`, or `Interrupted` (`store_failed`).
#
# Deviations from the Rust:
#   * the hold is a `RunHold` ended by hand: `run` takes it, calls `_held`, and releases it as its LAST statement on every path
#     (Mojo destroys a value after its last use, which would let the host go at once);
#   * the sequencer is `drive` over a `DaemonRunPort[P]` (`maintenance_port`); `Driven.reply` is `maintenance_driven.driven_reply`;
#   * `installed::service_dirs(..).unwrap_or_default()` is a `try`/`except` giving an empty list; the Rust `BTreeMap` of names is
#     `merge_names` (sorted, no repeat); a step record is read as `RecordState.read()` (absent and finished: not unfinished);
#   * the seam constant `MAINTAIN_NOT_IMPLEMENTED` and its refusal are gone with the tests that pinned them (replaced by the
#     tests of the real behaviour, listed in the PR).
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_steps.maintenance_machine import next_action
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceRecordError, MaintenanceStore

from hostkeeper_daemon_maintenance.drive import drive, load as load_record
from hostkeeper_daemon_maintenance.hook_store import record_kind
from hostkeeper_daemon_maintenance.runs import RunHold
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.installed import merge_names, service_dirs
from hostkeeper_daemon.maintenance_driven import driven_reply
from hostkeeper_daemon.maintenance_launch import planned_services, write_params
from hostkeeper_daemon.maintenance_port import run_port
from hostkeeper_daemon.order_types import Maintained, TurnAction
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import RecordState, Reply
from hostkeeper_daemon.verbs_maintain_halt import act_on_halt, holds_host, resend_reply, stale_try


def _busy_text(holder: String) -> String:
    """The detail of the refusal of an order while another order's turn runs."""
    return "the maintenance turn of order " + holder + " runs on this host"


def record_refusal(error: MaintenanceRecordError) -> Refusal:
    """The refusal of a record that could not be read: newer -> `RECORD_NEWER`, corrupt -> `RECORD_UNREADABLE`, anything else ->
    `STORE_FAILED`."""
    if error.kind == MaintenanceRecordError.NEWER:
        return Refusal.RECORD_NEWER
    if error.kind == MaintenanceRecordError.CORRUPT:
        return Refusal.RECORD_UNREADABLE
    return Refusal.STORE_FAILED


def run[P: DaemonPorts](ctx: Ctx[P], order: Maintained) -> Reply:
    """Answers `maintained`: takes the host's one sequencer for the order, runs the turn (or acts on its halt) and releases the
    sequencer."""
    var hold: RunHold
    try:
        hold = ctx.maintenance.hold(order.order_id)
    except busy:
        if busy.holder == order.order_id:
            return Reply.running()
        return Reply.refused(Refusal.BUSY, _busy_text(busy.holder))
    var reply = _held[P](ctx, order)
    hold^.release()
    return reply^


def _held[P: DaemonPorts](ctx: Ctx[P], order: Maintained) -> Reply:
    """Everything of `run` after the host's sequencer is taken."""
    var store = ctx.maintenance.store(ctx.dirs.state)
    var held = Optional[MaintenanceRecord]()
    try:
        held = load_record(store)
    except error:
        return Reply.refused(record_refusal(error), String(error))
    if order.action != TurnAction.RUN:
        return act_on_halt[P](ctx, store, held, order)
    if held:
        ref record = held.value()
        if record.order_id == order.order_id:
            if order.order_try < record.order_try:
                return stale_try(order.order_id, order.order_try, record.order_try)
            return resend_reply[P](ctx, store, record.copy())
        if holds_host(record):
            return Reply.refused(
                Refusal.BUSY,
                "the maintenance turn of order "
                + record.order_id
                + " (run "
                + record.run_id
                + ") stands at "
                + String(next_action(record)),
            )
    return _new_turn[P](ctx, store, order)


def _new_turn[P: DaemonPorts](ctx: Ctx[P], store: MaintenanceStore, order: Maintained) -> Reply:
    """Starts the turn of `order` (steps 4 and 5 of the module's list) and runs it."""
    var why = package_step_unfinished[P](ctx)
    if why:
        return Reply.refused(Refusal.BUSY, why.value())
    var services = List[ServiceName]()
    try:
        services = planned_services[P](ctx)
    except text:
        return Reply.refused(Refusal.RELEASE_UNREADABLE, text)
    var kinds = List[RecordKind]()
    var wanted = order.params.kinds()
    for i in range(len(wanted)):
        kinds.append(record_kind(wanted[i]))
    # The record of a new turn cannot break its rules: the order's ids and kinds are checked as it is decoded, and the services come
    # from a list of names.
    var record: MaintenanceRecord
    try:
        record = MaintenanceRecord.new(
            order.params.run_id(), order.order_id, order.order_try, kinds, services^
        )
    except invalid:
        return Reply.refused(Refusal.INVALID_ORDER, String(invalid))
    try:
        make_private(store.dir())
    except private:
        return Reply.refused(Refusal.STORE_FAILED, String(private))
    try:
        write_params(store.dir(), order.params.maintain())
    except unwritten:
        return Reply.refused(Refusal.STORE_FAILED, unwritten)
    try:
        store.save(record)
    except unsaved:
        return Reply.refused(Refusal.STORE_FAILED, String(unsaved))
    ctx.log(
        "maintenance run "
        + record.run_id
        + ": order "
        + record.order_id
        + " try "
        + String(record.order_try)
        + " starts the host's turn"
    )
    return driven_reply(drive(run_port(ctx), store, record^), False)


def package_step_unfinished[P: DaemonPorts](ctx: Ctx[P]) -> Optional[String]:
    """Why a package step is unfinished on the host, if one is: `<service> is locked by <holder>`, `a package step of <service> is
    unfinished`, `the uninstall of <name> is unfinished`."""
    var in_state = List[ServiceName]()
    try:
        in_state = service_dirs(ctx.dirs.state)
    except:
        pass
    var in_packages = List[ServiceName]()
    try:
        in_packages = service_dirs(ctx.dirs.packages)
    except:
        pass
    var names = merge_names(in_state, in_packages)
    for i in range(len(names)):
        var held = ctx.locks.holder(names[i])
        if held:
            return Optional[String](names[i].as_str() + " is locked by " + String(held.value().holder))
        var state = RecordState.read(ctx.store(names[i]))
        if state.kind != RecordState.ABSENT and state.kind != RecordState.FINISHED:
            return Optional[String]("a package step of " + names[i].as_str() + " is unfinished")
    try:
        var uninstalling = ctx.placer().store().load().tombstone_services()
        if len(uninstalling) > 0:
            return Optional[String]("the uninstall of " + uninstalling[0] + " is unfinished")
    except:
        pass
    return Optional[String]()
