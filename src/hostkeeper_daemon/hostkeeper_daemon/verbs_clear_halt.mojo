# =============================================================================
# verbs_clear_halt.mojo -- `clear_halt` (design sections 5.4 and 6.2): lift the halt of a service for a halt generation above
# the one it is held under, and what each heartbeat reply's halt generation of a service does to it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/clear_halt.rs. The held generation is the service's `held-halt` file
# (`halt`), which exists only while its step record holds a halt. Every change here is under the service's lock, never waited
# for.
#
# The `clear_halt` order: a service with an order under way is `busy`, and nothing changes. The held generation is read (a
# missing file is 0; one that is not a number is `halt_unreadable` and lifts nothing). A generation not above it is
# `stale_halt_generation`, and nothing is written. A greater one lifts the halt (`lift`): a `Finished{Halt}` step record is
# turned into the `halt_cleared` deferral (`StepRunner.clear_halt`; a service with no halt record is fine), then the file is
# removed. Nothing is written for a service that holds no halt.
#
# A reply's generation `g` of a service (`heard`), with `before`, the generation the reply before it named (0 when it named
# none; unknown for the first reply since the daemon started), judged from the step record and the file:
#   * no halt and no file: nothing; the generation is not written;
#   * no halt and a file: the file is left from a lift that did not finish, or from a daemon that wrote every generation it
#     heard, and is removed;
#   * a halt and no file: the halt came after the reply before, so it is held under `before`, the last generation heard before
#     it: a `g` above `before` (a clear since) lifts it, and any other writes `before` as the generation it is held under. With
#     `before` unknown it is held under `g`: a clear it missed is not taken for one of this halt, and the next clear lifts it;
#   * a halt held under `h`: a `g` above `h` lifts it; any other leaves it.
#
# A record or file that cannot be read changes nothing (the executor refuses the service's orders under `record_unreadable` or
# `halt_unreadable`), and a service whose lock is held (an order under way) is judged again at the next reply.
#
# Deviations from the Rust:
#   * `Result<X, Refused>` is `raises Refused -> X`; `map_or_else(Reply::from, ok)` is a `try/except` (`Reply.of_refused`).
#   * `Heard` is a struct with a `kind` and comptime constants; it writes Rust's `Debug` name (`Unchanged`, `Held`, ...).
#   * Rust's `clear_record` of this module is `clear_halt_record` here: `verbs_clear_record` has a `clear_record` of its own.
#   * Mojo ends a value after its last use: the lock guards are ended explicitly (`guard^.release()`) on the success paths; an
#     error leaves through a raise, which ends the guard through its destructor.
# =============================================================================

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Verdict, VerdictKind
from hostkeeper_steps.order import RunError, REASON_HALT_CLEARED
from hostkeeper_steps.record import Loaded, State
from hostkeeper_steps.record_store import RecordError
from hostkeeper_steps.runner import step_runner

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.locks import Holder, ServiceGuard
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused, Reply


@fieldwise_init
struct Lifted(Copyable, Equatable, Movable):
    """A halt lifted by a `clear_halt`."""

    var generation: UInt64
    """The generation that lifted it."""
    var cleared: Bool
    """A halt record was cleared; `False` when the service had none, and nothing was held."""

    def __eq__(self, other: Self) -> Bool:
        return self.generation == other.generation and self.cleared == other.cleared

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Heard(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a heartbeat reply's halt generation did to a service (`heard`)."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    comptime UNCHANGED = Heard(0)
    """Nothing: the service holds no halt and has no file, its halt is held under this generation or a greater one, or its
    record or file cannot be read."""
    comptime HELD = Heard(1)
    """The service's halt, held under no generation, is held under the one the reply before named from now on (under this one
    when no reply came before since the daemon started)."""
    comptime LIFTED = Heard(2)
    """The service's halt was lifted, and its file removed."""
    comptime REMOVED = Heard(3)
    """The service holds no halt: the file left of one was removed."""
    comptime BUSY = Heard(4)
    """The service's lock is held (an order under way): the next reply judges it again."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """Rust's `Debug` name."""
        if self.kind == 0:
            writer.write("Unchanged")
        elif self.kind == 1:
            writer.write("Held")
        elif self.kind == 2:
            writer.write("Lifted")
        elif self.kind == 3:
            writer.write("Removed")
        else:
            writer.write("Busy")


def run[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, halt_generation: UInt64) -> Reply:
    """The coordinator's `clear_halt` order: `Finished{Deferred, halt_cleared}` once the halt is lifted, the record's own word for
    it; the refusal otherwise."""
    try:
        _ = clear_halt(ctx, service, halt_generation)
    except refused:
        return Reply.of_refused(refused)
    return Reply.finished(Verdict.deferred(Optional[UInt64]()), Optional[String](String(REASON_HALT_CLEARED)), False)


def _busy(service: ServiceName, held: Holder) -> Refused:
    """The refusal of a service whose lock is held for `held`."""
    return Refused(Refusal.BUSY, service.as_str() + " is locked by " + String(held))


def clear_halt[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, generation: UInt64) raises Refused -> Lifted:
    """Lifts the halt of `service` for `generation`."""
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take_for(service, Holder.clear_halt())
    except held:
        raise _busy(service, held.holder)
    var held_generation: UInt64
    try:
        held_generation = ctx.halts.get(service)
    except e:
        raise Refused(Refusal.HALT_UNREADABLE, String(e))
    if generation <= held_generation:
        raise Refused(
            Refusal.STALE_HALT_GENERATION,
            service.as_str()
            + " is held under halt generation "
            + String(held_generation)
            + "; "
            + String(generation)
            + " does not lift it",
        )
    var cleared = lift(ctx, service)
    guard^.release()
    return Lifted(generation, cleared)


def heard[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, before: Optional[UInt64], generation: UInt64) raises Refused -> Heard:
    """A heartbeat reply named `generation` as the halt generation of `service`, and the reply before it `before` (`None` for the
    first reply since the daemon started): the halt it holds is held, or lifted, and a file of no halt is removed (the module's
    list)."""
    var guard: ServiceGuard
    try:
        guard = ctx.locks.take_for(service, Holder.clear_halt())
    except busy:
        return Heard.BUSY
    var judged = judge(ctx, service, before, generation)
    if judged == Heard.HELD:
        var under = generation
        if before:
            under = before.value()
        try:
            ctx.halts.hold(service, under)
        except e:
            raise Refused(Refusal.STORE_FAILED, String(e))
    elif judged == Heard.LIFTED:
        _ = lift(ctx, service)
    elif judged == Heard.REMOVED:
        try:
            ctx.halts.remove(service)
        except e:
            raise Refused(Refusal.STORE_FAILED, String(e))
    guard^.release()
    return judged


def judge[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, before: Optional[UInt64], generation: UInt64) -> Heard:
    """What `generation` asks of `service`, after `before`, from its step record and its file as they are now: never
    `Heard.BUSY`."""
    var halted = False
    try:
        var loaded = ctx.store(service).load()
        if loaded.kind == Loaded.CURRENT:
            ref rec = loaded.record.value()
            halted = rec.state.kind == State.FINISHED and rec.state.verdict.kind == VerdictKind.HALT
        elif loaded.kind != Loaded.ABSENT:
            return Heard.UNCHANGED
    except e:
        return Heard.UNCHANGED
    var held: Optional[UInt64]
    try:
        held = ctx.halts.read(service)
    except e:
        return Heard.UNCHANGED
    if not halted:
        if held:
            return Heard.REMOVED
        return Heard.UNCHANGED
    var bar = before.copy()
    if held:
        bar = held.copy()
    if bar and generation > bar.value():
        return Heard.LIFTED
    if not held:
        return Heard.HELD
    return Heard.UNCHANGED


def lift[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Bool:
    """Lifts the halt of `service`, under its lock, which the caller holds: a `Finished{Halt}` step record is turned into the
    `halt_cleared` deferral (`clear_halt_record`), then the held-halt file is removed. In that order: a daemon that dies between
    the two is left with a file of no halt, which the next reply removes (`heard`); the other order would leave a halt held under
    no generation, which the next reply could hold under a clear meant for it. `False` when the record held no halt."""
    var cleared = clear_halt_record(ctx, service)
    try:
        ctx.halts.remove(service)
    except e:
        raise Refused(Refusal.STORE_FAILED, String(e))
    return cleared


def clear_halt_record[P: DaemonPorts](ctx: Ctx[P], service: ServiceName) raises Refused -> Bool:
    """Turns the service's `Finished{Halt}` step record into the `halt_cleared` deferral; `False` when the record holds no halt.
    Written with a runner of its own: the service's runner would stop a post-success watcher first."""
    var runner = step_runner(ctx.ports.launcher_port(), ctx.ports.clock_port(), ctx.store(service))
    try:
        return runner.clear_halt()
    except error:
        raise Refused(record_refusal(error), String(error))


def record_refusal(error: RunError) -> Refusal:
    """The token of a step record that could not be cleared."""
    if error.kind == RunError.RECORD_NEWER:
        return Refusal.RECORD_NEWER
    if error.kind == RunError.RECORD and error.record.kind == RecordError.CORRUPT:
        return Refusal.RECORD_UNREADABLE
    return Refusal.STORE_FAILED
