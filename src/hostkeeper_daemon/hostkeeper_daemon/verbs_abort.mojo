# =============================================================================
# verbs_abort.mojo -- `abort` (design sections 6.3 and 8.5): stop the service's running step and end its update `Finished{Halt}`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/abort.rs. A coordinator's order comes to `run`, and so does `Daemon.abort`
# (`abort`). It takes neither the service's lock (the order it stops holds it) nor the step lock, and it never waits for a step to
# end by itself.
#
#   * An order holds the service's lock and its update is unfinished: the update's runner is asked to end it (`StepRunner.abort`,
#     under the record lock, as a `force` flags a record), so it launches nothing more, and when the record says a step is `running`
#     that step's unit is stopped by name: tried `ABORT_STOP_ATTEMPTS` times, with `ABORT_RETRY_SECS` on the daemon's clock between
#     tries. The runner then closes the update `Finished{Halt, aborted_by_operator}`, which is the verdict the order's own caller
#     gets; the abort waits for the order to let go of the lock and answers with the record. With no step running (the runner is
#     between two steps) the ask alone ends the update at the runner's next look. A unit that every try fails to stop closes the
#     record `Finished{Halt, unstoppable}` at once, with an alert; the order keeps the lock until its step ends.
#   * A step that could not be stopped holds the lock for good (the runner stopped `Unstopped`, and the record still says
#     `running`): the unit the record names is stopped with the same tries, the record is closed `Finished{Halt,
#     aborted_by_operator}`, or `unstoppable` with an alert when every try failed, the lock is let go and the params file removed.
#   * Otherwise nothing runs: `nothing_running`, and nothing is written.
#
# Either way the record then says Halt, so the service's later orders are `halted` until `clear_halt`. The farm's slot is the
# coordinator's, which lets go of it when it sees the verdict.
#
# A stop that reaches the service manager in the instant between the runner's write of `running` and the start of the unit finds
# no unit: the abort then waits for a step that runs on. Another abort stops it, and ends both.
#
# Deviations from the Rust:
#   * `Result<X, Refused>` is `raises Refused -> X`; `Result<(), LaunchError>` is `raises LaunchError`.
#   * `ctx.launcher` and `ctx.clock` are `ctx.ports.launcher_port()` and `ctx.ports.clock_port()`.
#   * The runner is an `ArcPointer` handle (`Ctx.made_runner`), reached with `[]`.
#   * `reply_of` is the end of `run`, apart so that a test gives it a record the abort cannot leave in one call.
#   * `Aborted.__eq__` is written out: an `Optional[String]` and a `Record` are compared field by field.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_steps.launcher import LaunchError
from hostkeeper_steps.order import REASON_ABORTED, REASON_UNSTOPPABLE
from hostkeeper_steps.record import Loaded, Record, State

from hostkeeper_daemon.alerts import ALERT_UNSTOPPABLE
from hostkeeper_daemon.checks import finished_of
from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply

comptime ABORT_STOP_ATTEMPTS: Int = 3
"""How many times an abort tries to stop a unit before it gives up."""

comptime ABORT_RETRY_SECS: UInt64 = 2
"""The wait between two tries to stop a unit, on the daemon's clock."""


struct Aborted(Copyable, Equatable, Movable):
    """How an abort ended."""

    var unit: Optional[String]
    """The unit the abort stopped, or tried to; `None` when no step was running."""
    var record: Record
    """The step record once the abort was over."""

    def __init__(out self, var unit: Optional[String], var record: Record):
        self.unit = unit^
        self.record = record^

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.unit) != Bool(other.unit):
            return False
        if Bool(self.unit) and self.unit.value() != other.unit.value():
            return False
        return self.record == other.record

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def run[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) -> Reply:
    """The coordinator's `abort`: the update's verdict, from the record the abort left. A record still unfinished (the runner
    stopped for another reason before it looked again) is `Running`: a second abort ends it."""
    try:
        return reply_of(abort(ctx, service))
    except refused:
        return Reply.of_refused(refused)


def reply_of(aborted: Aborted) -> Reply:
    """The answer of the order for an abort that ended as `aborted`: the verdict of its record, or `Running` for a record that is
    not finished."""
    var finished = finished_of(aborted.record)
    if not finished:
        return Reply.running()
    ref ended = finished.value()
    return Reply.finished(ended.verdict.copy(), ended.reason.copy(), False)


def abort[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Aborted:
    """Aborts the update of `service` that an order runs, or whose step could not be stopped."""
    var held = ctx.locks.holder(service)
    if held:
        if held.value().stuck:
            return unstopped(ctx, service)
        return running(ctx, service)
    raise nothing_running(service)


def running[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Aborted:
    """An order holds the lock: ask its runner to end the update, stop the step that runs, wait for the order to end."""
    # An order that has not reached its runner yet has no step to stop.
    var made = ctx.made_runner(service)
    if not made:
        raise nothing_running(service)
    var runner = made.take()
    var asked: Optional[Record]
    try:
        asked = runner[].abort()
    except e:
        raise store_failed(String(e))
    if not asked:
        raise nothing_running(service)
    var rec = asked.take()
    var unit = Optional[String]()
    if rec.state.kind == State.RUNNING:
        unit = Optional[String](rec.unit(rec.step))
    if unit:
        try:
            stop(ctx, unit.value())
        except error:
            # The runner stays in the step until its unit ends; the record says why now.
            var record = close(ctx, service, String(REASON_UNSTOPPABLE))
            alert(ctx, service, unit.value(), error)
            return Aborted(unit^, record^)
    # The order ends, or keeps the lock for good when its runner stopped `Unstopped` before it looked at the ask again (the
    # record then still says `running`, and a second abort ends it).
    ctx.locks.wait_let_go(service)
    var record = current(ctx, service)
    return Aborted(unit^, record^)


def unstopped[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Aborted:
    """A step that could not be stopped holds the lock: stop the unit its record names, close the record, let go of the lock."""
    var rec = current(ctx, service)
    # The lock is held for something the record does not name (the boot step): not this verb's.
    if rec.state.kind != State.RUNNING:
        raise nothing_running(service)
    var unit = rec.unit(rec.step)
    var reason = String(REASON_ABORTED)
    var failed = Optional[LaunchError]()
    try:
        stop(ctx, unit)
    except error:
        reason = String(REASON_UNSTOPPABLE)
        failed = Optional[LaunchError](error^)
    var record = close(ctx, service, reason)
    if failed:
        alert(ctx, service, unit, failed.value())
    # The record is closed: the lock goes whatever becomes of the params file.
    ctx.locks.release_stuck(service)
    try:
        ctx.store(service).remove_params()
    except e:
        raise store_failed(String(e))
    return Aborted(Optional[String](unit^), record^)


def stop[P: DaemonPorts](ctx: Ctx[P], unit: String) raises LaunchError:
    """Stops `unit`, trying `ABORT_STOP_ATTEMPTS` times; the error of the last try."""
    var launcher = ctx.ports.launcher_port()
    var clock = ctx.ports.clock_port()
    var tried = 1
    while True:
        try:
            launcher.stop(unit)
            return
        except error:
            if tried >= ABORT_STOP_ATTEMPTS:
                raise error^
            clock.sleep_secs(ABORT_RETRY_SECS)
            tried += 1


def alert[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, unit: String, error: LaunchError):
    """The alert of a unit an abort could not stop: one line at error level."""
    var detail = "service=" + service.as_str() + " unit=" + unit + ": an abort could not stop it: " + String(error)
    ctx.alert(String(ALERT_UNSTOPPABLE), detail)


def close[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, reason: String) raises Refused -> Record:
    """Closes the record `Finished{Halt, reason}`."""
    var closed: Optional[Record]
    try:
        closed = ctx.store(service).close_halted(reason)
    except e:
        raise store_failed(String(e))
    if not closed:
        raise no_record()
    return closed.take()


def current[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Record:
    """The service's step record, which a running or unstopped update has."""
    var loaded: Loaded
    try:
        loaded = ctx.store(service).load()
    except e:
        raise store_failed(String(e))
    if loaded.kind == Loaded.CURRENT and loaded.record:
        return loaded.record.take()
    raise no_record()


def nothing_running(service: ServiceName) -> Refused:
    """No step of `service` is running."""
    return Refused(Refusal.NOTHING_RUNNING, "no step of " + service.as_str() + " is running")


def no_record() -> Refused:
    """The record of the aborted update is gone."""
    return Refused(Refusal.STORE_FAILED, "the step record of the aborted update is gone")


def store_failed(error: String) -> Refused:
    """The step record could not be read or written."""
    return Refused(Refusal.STORE_FAILED, error)
