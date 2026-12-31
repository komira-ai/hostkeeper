# =============================================================================
# heartbeater_take.mojo -- what a reply asks for, and what an order's end
# leaves: the loop's state and the functions that move it.
# =============================================================================
#
# The second half of crates/hostkeeper-link/src/heartbeater.rs (the first is
# `heartbeater`, which owns the state below next to the ports). In Rust these
# are methods of `Heartbeater`, which holds the ports and its state in one
# struct; Mojo's borrow rules want the two apart, so the state is `LoopState`
# and every function takes it with the ports (`mut state`, `mut ports`).
#
# Deviations from the Rust:
#
#   * the worker's channel is a `ResultSlot` (order_job): a `Dispatch` runs an
#     `OrderJob`, which puts the verdict in the slot, and a job dropped without
#     running abandons it (`Disconnected` in Rust);
#   * the closures `Box<dyn FnOnce()>` of `dispatch` and `abort` are data
#     (`OrderJob`), run through `run_job`;
#   * the optional sinks and reports not ported (operator keys, ssh, prerequisites,
#     maintenance, host health) are not here;
#   * `BTreeMap` is `SortedMap`.
# =============================================================================

from hostkeeper_config import ServiceName, Version

from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_link.beat import LocalHalt, Observed, ServiceFacts, VerifyDeferrals
from hostkeeper_link.book import Book, SortedMap, deferral_of
from hostkeeper_link.host_facts import PushedFacts
from hostkeeper_link.order import (
    Acknowledged,
    DeferredReport,
    Order,
    OrderRef,
    OrderResult,
    Outcome,
    Reply,
    Verb,
    answered,
)
from hostkeeper_link.order_job import OrderJob, ResultSlot, SlotRead
from hostkeeper_link.port_traits import LoopPorts
from hostkeeper_link.ports import Drift
from hostkeeper_link.words import Feature, Features, Health, Liveness

comptime ACKED_KEPT: Int = 8
"""How many acknowledged verdicts the loop remembers per service. The step record keeps one verdict, the last order's; a
service holds at most a few verdicts not yet acknowledged (design 8.1: the coordinator orders a host that has no outstanding
order), so the record's verdict is among these whatever order the acknowledgements came in."""


struct Running(Copyable, Movable):
    """The order on the worker."""

    var order: Order
    var service: ServiceName
    """The service the order is about."""
    var target: Version
    """The version its verdict names."""
    var slot: ResultSlot
    """Where its verdict arrives."""

    def __init__(out self, var order: Order, var service: ServiceName, var target: Version, var slot: ResultSlot):
        self.order = order^
        self.service = service^
        self.target = target^
        self.slot = slot^


struct LoopState(Movable):
    """What the loop knows between two heartbeats."""

    var book: Book
    """The deferrals."""
    var advertised: Features
    """The features of the last reply."""
    var halts_before: Optional[SortedMap[UInt64]]
    """The halt generations of the last `halt-v1` reply, by service (one it did not name was 0); none before the first since the
    loop started."""
    var pending: SortedMap[List[OrderResult]]
    """The verdicts not yet acknowledged, by service, oldest first, one per order id and try."""
    var acked: SortedMap[List[OrderRef]]
    """The verdicts acknowledged, by service, the last `ACKED_KEPT` of them: a step record that still holds one is not sent
    again."""
    var started: SortedMap[Order]
    """The last order started, by service, in every field."""
    var seen: SortedMap[Bool]
    """The services of the last step records whose kept verdict was read."""
    var installed: SortedMap[Version]
    """The services of the last step records, each at the version they listed."""
    var absent: SortedMap[Version]
    """The services the step records do not list whose last order ended, each at that order's target: each is listed absent
    there, its verdict while one is to be sent, until the records list it or an uninstall of it succeeds."""
    var running: Optional[Running]
    """The order on the worker, if any."""
    var waiting_for: Optional[String]
    """The path the loop said it waits for, so that it says so once."""

    def __init__(out self, state_dir: String):
        self.book = Book(state_dir)
        self.advertised = Features()
        self.halts_before = Optional[SortedMap[UInt64]]()
        self.pending = SortedMap[List[OrderResult]]()
        self.acked = SortedMap[List[OrderRef]]()
        self.started = SortedMap[Order]()
        self.seen = SortedMap[Bool]()
        self.installed = SortedMap[Version]()
        self.absent = SortedMap[Version]()
        self.running = Optional[Running]()
        self.waiting_for = Optional[String]()


def _text(order: Order) -> String:
    """`order <id> try <n>`."""
    return "order " + String(order.id.as_str()) + " try " + String(order.order_try)


def _text_of(order: OrderRef) -> String:
    """`order <id> try <n>`, of a reference."""
    return "order " + String(order.id.as_str()) + " try " + String(order.order_try)


def _is_abort(order: Order) -> Bool:
    return order.verb.kind == Verb.ABORT


def _is_clear(order: Order) -> Bool:
    return order.verb.kind == Verb.CLEAR_RECORD


def reported(state: LoopState, name: ServiceName) -> Optional[OrderResult]:
    """The verdict of `name` the heartbeat carries: of those not yet acknowledged, the oldest to a coordinator that advertised
    `verdict-acks-v1`, else the newest; shaped to the features advertised."""
    var at = state.pending.find(name.as_str())
    if at < 0:
        return Optional[OrderResult]()
    ref queue = state.pending.values[at]
    if len(queue) == 0:
        return Optional[OrderResult]()
    var pick = len(queue) - 1
    if state.advertised.has(Feature.VERDICT_ACKS_V1):
        pick = 0
    return Optional[OrderResult](queue[pick].shaped(state.advertised))


def drop_unacknowledged(mut state: LoopState):
    """While the last reply advertised `deferred-v1`, ends every deferred verdict that has a newer verdict of its service behind
    it. Such a coordinator receives a deferred verdict as no verdict (its deferral says it), so it never acknowledges one: to
    one that advertises `verdict-acks-v1` too, it would stay the oldest and hide every verdict after it. Run when a verdict
    joins a queue and when a reply's features are read, so a queue built while the coordinator did not read deferrals is ended
    the same way."""
    if not state.advertised.has(Feature.DEFERRED_V1):
        return
    for q in range(state.pending.size()):
        var last = len(state.pending.values[q])
        var kept = List[OrderResult]()
        for i in range(last):
            ref result = state.pending.values[q][i]
            if result.outcome.kind == Outcome.DEFERRED and i + 1 < last:
                continue
            kept.append(result.copy())
        state.pending.values[q] = kept^


def push[P: LoopPorts](mut state: LoopState, mut ports: P, service: ServiceName, var result: OrderResult):
    """Adds `result` to the verdicts to send for `service`, in place of one of the same order id and try; a service the step
    records do not list is listed absent at its target from now on."""
    var key = String(service.as_str())
    if not state.installed.contains(key):
        state.absent.put(key, result.target.copy())
    var at = state.pending.find(key)
    if at < 0:
        state.pending.put(key, List[OrderResult]())
        at = state.pending.find(key)
    var queue = List[OrderResult]()
    for i in range(len(state.pending.values[at])):
        ref kept = state.pending.values[at][i]
        if kept.order != result.order:
            queue.append(kept.copy())
    queue.append(result^)
    state.pending.values[at] = queue^
    drop_unacknowledged(state)


def finish[
    P: LoopPorts
](mut state: LoopState, mut ports: P, order: Order, service: ServiceName, var result: OrderResult):
    """The verdict of an order that ran: sent until acknowledged. A deferral is the service's deferral from now on; any other
    hooked verdict ends a deferral of the same target only, and a forced one ends none. An uninstall that succeeded is not sent:
    the service is gone, and so are its verdicts not yet acknowledged."""
    var key = String(service.as_str())
    if order.verb.kind == Verb.UNINSTALL and result.outcome.kind == Outcome.SUCCEEDED:
        _ = state.pending.remove(key)
        _ = state.absent.remove(key)
        ports.line(_text_of(result.order) + " uninstalled " + key)
        return
    var now = ports.unix_secs()
    if result.outcome.kind == Outcome.DEFERRED:
        var deferral = deferral_of(result, now, result.outcome.retry_after)
        state.book.set(service, deferral^, ports)
    elif not result.forced and not _is_clear(order):
        state.book.end(service, result.target, now, ports)
    if not state.installed.contains(key):
        ports.line(
            "order "
            + String(result.order.id.as_str())
            + " try "
            + String(result.order.order_try)
            + " of "
            + key
            + ", which is not installed, ended "
            + answered(result)
            + ": it is sent with "
            + key
            + " listed absent"
        )
    push(state, ports, service, result^)


def recover[P: LoopPorts](mut state: LoopState, mut ports: P, service: ServiceName, var result: OrderResult, now: UInt64):
    """The verdict a step record kept, for a service listed again: sent unless it was acknowledged. A deferred verdict with no
    deferral of its target on record starts one from now, so a daemon that died between the step and the write of its deferral
    does not run the target early; one on record, ended or not, is kept as it is."""
    var key = String(service.as_str())
    var counted = state.acked.get(key)
    if counted:
        for r in counted.value():
            if r == result.order:
                return
    if result.outcome.kind == Outcome.DEFERRED:
        var on_record = state.book.get(service, now, ports)
        # A deferral of the same target on record, ended or not, is this verdict's: its retry time stands, and one that has
        # passed is not started again.
        if not (on_record and on_record.value().target == result.target):
            state.book.set(service, deferral_of(result, now, result.outcome.retry_after), ports)
    elif not result.forced:
        # As when the order ran in this process: a hooked verdict ends a deferral of its target, such as one the binary before
        # a restart wrote for it.
        state.book.end(service, result.target, now, ports)
    push(state, ports, service, result^)


def collect[P: LoopPorts](mut state: LoopState, mut ports: P):
    """Takes the verdict of the running order, if it ended. A worker that ended with no verdict leaves the order unstarted, so
    the same order sent again runs."""
    if not state.running:
        return
    var running = state.running.value().copy()
    var read = running.slot.take()
    if read.kind == SlotRead.EMPTY:
        return
    state.running = Optional[Running]()
    if read.kind == SlotRead.DONE and read.result:
        finish(state, ports, running.order, running.service, read.result.value().copy())
        return
    _ = state.started.remove(running.service.as_str())
    ports.line(
        "error: "
        + _text(running.order)
        + " of "
        + String(running.service.as_str())
        + " ended with no verdict"
    )


def _ack_of(acknowledged: List[Acknowledged], service: String, result: OrderResult) -> Optional[Acknowledged]:
    for i in range(len(acknowledged)):
        if acknowledged[i].service.as_str() == service and acknowledged[i].order == result.order:
            return Optional[Acknowledged](acknowledged[i].copy())
    return Optional[Acknowledged]()


def heard_halt[P: LoopPorts](mut ports: P, service: ServiceName, before: Optional[UInt64], generation: UInt64):
    """Hands the halt generation `generation` of `service`, and the one the reply before named (`before`), to the store, which
    alone judges what they do to a halt the host holds."""
    try:
        ports.heard(service, before, generation)
    except e:
        ports.line(
            "error: halt generation "
            + String(generation)
            + " of "
            + String(service.as_str())
            + " is not taken: "
            + String(e)
        )


def write_facts[P: LoopPorts](mut state: LoopState, mut ports: P, facts: Optional[PushedFacts]) -> Bool:
    """Gives the host's `facts` of a reply to the facts sink, when the reply advertises `facts-v1` and the host has a sink:
    whether the facts file holds them, or true when there was nothing to write. Facts from a coordinator that did not advertise
    the feature are dropped."""
    if facts and ports.facts_present() and state.advertised.has(Feature.FACTS_V1):
        return ports.apply_facts(facts.value())
    return True


def take[P: LoopPorts](mut state: LoopState, mut ports: P, var reply: Reply):
    """What the reply asks for."""
    state.advertised = Features.of(reply.features)
    drop_unacknowledged(state)
    var facts_held = write_facts(state, ports, reply.facts)
    if reply.repositories and state.advertised.has(Feature.REPOSITORIES_V1) and ports.repositories_present():
        ports.apply_repositories(reply.repositories.value())
    var in_order = state.advertised.has(Feature.VERDICT_ACKS_V1)
    var counted_now = List[Acknowledged]()
    for q in range(state.pending.size()):
        var service = state.pending.keys[q].copy()
        var queue = state.pending.values[q].copy()
        # Oldest first: what is older than an acknowledged verdict is ended with it.
        var ended = 0
        if in_order:
            for i in range(len(queue)):
                if _ack_of(reply.acknowledged, service, queue[i]):
                    ended = i + 1
        var kept = List[OrderResult]()
        for i in range(len(queue)):
            var counted = _ack_of(reply.acknowledged, service, queue[i])
            if counted:
                counted_now.append(counted.value().copy())
                var at = state.acked.find(service)
                if at < 0:
                    state.acked.put(service, List[OrderRef]())
                    at = state.acked.find(service)
                state.acked.values[at].append(queue[i].order.copy())
                if len(state.acked.values[at]) > ACKED_KEPT:
                    _ = state.acked.values[at].pop(0)
            elif i + 1 > ended:
                kept.append(queue[i].copy())
        state.pending.values[q] = kept^
    var left = state.pending.size()
    while left > 0:
        left -= 1
        if len(state.pending.values[left]) == 0:
            _ = state.pending.remove(state.pending.keys[left].copy())
    for i in range(len(counted_now)):
        try:
            ports.acknowledged(counted_now[i].service, counted_now[i].order)
        except e:
            ports.line(
                "error: the acknowledgement of "
                + _text_of(counted_now[i].order)
                + " of "
                + String(counted_now[i].service.as_str())
                + " is not kept: "
                + String(e)
            )
    if state.advertised.has(Feature.HALT_V1):
        var before = state.halts_before.copy()
        state.halts_before = Optional[SortedMap[UInt64]]()
        for i in range(len(reply.halt_generations)):
            var service = reply.halt_generations[i][0].copy()
            var generation = reply.halt_generations[i][1]
            var named = Optional[UInt64]()
            if before:
                var got = before.value().get(service.as_str())
                named = Optional[UInt64](got.value() if got else UInt64(0))
            heard_halt(ports, service, named, generation)
        var now_named = SortedMap[UInt64]()
        for i in range(len(reply.halt_generations)):
            now_named.put(String(reply.halt_generations[i][0].as_str()), reply.halt_generations[i][1])
        state.halts_before = Optional[SortedMap[UInt64]](now_named^)
    if reply.order:
        var order = reply.order.value().copy()
        if facts_held or _is_abort(order):
            dispatch(state, ports, order^)
        else:
            ports.line(
                _text(order)
                + " of "
                + String(order.service().as_str())
                + " waits: the facts file does not hold the facts of its reply"
            )


def dispatch[P: LoopPorts](mut state: LoopState, mut ports: P, var order: Order):
    """Hands `order` to the executor, on a worker, unless it must not run now."""
    var service = order.service()
    var key = String(service.as_str())
    var named = _text(order) + " of " + key
    if _is_abort(order):
        _abort(state, ports, order^, named)
        return
    var listed = state.installed.get(key)
    var target: Version
    var given = order.target()
    if given:
        target = given.value().version.copy()
    elif listed:
        target = listed.value().copy()
    else:
        ports.line(named + " is not run: " + key + " is not installed on this host")
        return
    if state.running:
        if state.running.value().order != order:
            ports.line(
                named
                + " is not started: busy with "
                + _text(state.running.value().order)
                + " of "
                + String(state.running.value().service.as_str())
            )
            push(state, ports, service, OrderResult.busy(order, target.copy()))
        return
    var before = state.started.get(key)
    if before and before.value() == order:
        return
    if not listed and order.verb.kind != Verb.INSTALL:
        ports.line(named + " is not run: " + key + " is not installed on this host")
        return
    if order.is_forced() and not state.advertised.has(Feature.FORCED_V1):
        ports.line(named + " is not run: it is forced and the coordinator does not advertise forced-v1")
        return
    var now = ports.unix_secs()
    var clears = _is_clear(order)
    if not order.is_forced() and not clears and state.advertised.has(Feature.DEFERRED_V1):
        var held = state.book.get(service, now, ports)
        if held and held.value().declines(target, now):
            ports.line(
                named + " is not run: deferred until unix second " + String(held.value().retry_after_unix)
            )
            return
    var slot = ResultSlot()
    ports.start(OrderJob(order=order.copy(), target=target.copy(), named=named, abort=False, slot=slot.copy()))
    state.started.put(key, order.copy())
    state.running = Optional[Running](Running(order^, service^, target^, slot^))


def _abort[P: LoopPorts](mut state: LoopState, mut ports: P, var order: Order, named: String):
    """Hands the abort `order` to the executor on a worker of its own, beside the order it stops, and logs its answer when it
    ends. Its answer names the target of the order of the service that runs, else the version listed; an abort of a service
    with neither is not run."""
    var service = order.service()
    var target = Optional[Version]()
    if state.running and state.running.value().service == service:
        target = Optional[Version](state.running.value().target.copy())
    else:
        target = state.installed.get(service.as_str())
    if not target:
        ports.line(
            named
            + " is not run: no order of "
            + String(service.as_str())
            + " runs and it is not installed on this host"
        )
        return
    ports.start(
        OrderJob(order=order^, target=target.value().copy(), named=named, abort=True, slot=ResultSlot())
    )


def absent_facts[
    P: LoopPorts
](mut state: LoopState, mut ports: P, var name: ServiceName, var target: Version, now: UInt64) -> ServiceFacts:
    """The entry of `name`, a service the step records do not list whose last order ended at `target`: at the target of the
    verdict it carries (`target` when it carries none), absent (installed and never run, as far as the coordinator is told: it
    orders such a service an install), its units absent, with its deferral when the coordinator advertised `deferred-v1`."""
    var last_update = reported(state, name)
    var deferred = Optional[DeferredReport]()
    if state.advertised.has(Feature.DEFERRED_V1):
        var held = state.book.get(name, now, ports)
        if held:
            deferred = held.value().report(now)
    var version = target^
    if last_update:
        version = last_update.value().target.copy()
    return ServiceFacts(
        name=name^,
        version=version^,
        health=Health.ABSENT,
        updating=Optional[Version](),
        last_update=last_update^,
        deferred=deferred^,
        health_detail=Optional[String](),
        observed=Optional[Observed](Observed(liveness=Liveness.ABSENT, version=Optional[Version]())),
        record_try=Optional[UInt64](),
        installer=Optional[String](),
        drift=Optional[Drift](),
        local_halt=Optional[LocalHalt](),
        health_reason=Optional[String](),
        health_body=Optional[String](),
        restarts=Optional[ServiceRestarts](),
        deferring=Optional[VerifyDeferrals](),
    )
