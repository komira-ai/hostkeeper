# =============================================================================
# heartbeat.mojo -- a heartbeat noted and answered: the coordinator's spine.
# =============================================================================
#
# The port of `heartbeat`, `heartbeat_from`, `heartbeat_with_orders`, `answer`, `reply_to` and `serves` of
# crates/hostkeeper-coordinator/src/service.rs and service_enrollment.rs.
#
# A heartbeat from a host is noted and answered. With no desired state set, nothing. The top-level fields are the legacy
# service's, when one is set; without one they belong to no service and only the entries of `services` count. For an agent that
# announced `ORDER_FEATURE` no legacy service is set, whatever the coordinator's: its top level is the agent itself and every
# update names its service. An update is ordered over a transport that carries typed orders alone, with the entry picked for the
# host and the order terms; a heartbeat over the JSON route is never ordered one. Each entry of `services` is noted as that
# service's heartbeat of the host, if the coordinator manages the service and runs it on the host's role (any other entry is
# ignored). The services are decided by priority, the highest first (0 unless a definition sets it); services of one priority go
# the legacy service first, then in the order the host listed them. The first order is the reply: one update per reply. A host
# that sent no `services` is answered about the legacy service alone, in the shape it has always read.
#
# `reply_to` is what is decided under the fleet's lock, in the Rust's order: the node the beat makes; the verdicts of orders that
# say nothing of a release taken out of the beat; the standing verdicts read in the place of those an agent that is
# acknowledged them does not resend; the halts the beat reports raised and healed; the readiness restarts; what the host runs; the
# beat noted in each service that counts the host; the intents settled; the rollbacks the hosts' words make (`reconcile`); the
# verdicts stored and acknowledged; then the order: the operator's, the maintenance turn's, and the gate's.
#
# Differences from the Rust:
# - the CI token, the tokens of the operator, the status and the transport are later steps': this is the heartbeat of a host
#   that is already identified;
# - what the heartbeat asks of enrollment, of the placement by host group, of the move into a group and of the maintenance turns
#   is the `Seams` it is given (seams.mojo); the Rust's `trusted_root` is a `TrustedRootSaid` kept by `FleetState.note_cert`;
# - the standing forces `heal_halts` and `readiness_restarts` read are a `CoreForces` over copies of the fleet and the ops state;
# - the repair forces `heal_halts` makes are queued here, where the Rust's `heal_halts` queues them itself.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_wire import (
    Answer,
    Heartbeat,
    Health,
    HostId,
    Identity,
    OrderId,
    PackageDigest,
    ServiceBeat,
    ServiceReply,
    UpdateResult,
    VerdictAck,
)
from hostkeeper_wire.answer import HaltGenerations

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdict_store import Heard

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node, runs_itself
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.agent_service import own_beat
from hostkeeper_coordinator_fleet.auto_force import take_order_verdicts
from hostkeeper_coordinator_fleet.auto_queue import Queued
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.features import sends
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.gate_order import Asked, gate_order, sort_by_priority
from hostkeeper_coordinator_fleet.halt import generations
from hostkeeper_coordinator_fleet.halt import note as note_halts
from hostkeeper_coordinator_fleet.halt_heal import OperatorForces, heal_halts
from hostkeeper_coordinator_fleet.heartbeat_decision import Mode, end_decision, open_decision
from hostkeeper_coordinator_fleet.heartbeat_fold import Hearing, fold, node_of
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.intents import settle
from hostkeeper_coordinator_fleet.membership import Membership, Standing, membership, standing
from hostkeeper_coordinator_fleet.order_terms import Terms
from hostkeeper_coordinator_fleet.orders import Order, force_orders
from hostkeeper_coordinator_fleet.orders import next as next_order
from hostkeeper_coordinator_fleet.readiness_restart import Beating, readiness_restarts
from hostkeeper_coordinator_fleet.reconcile import reconcile
from hostkeeper_coordinator_fleet.running import note_running
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, Noted, Seams, Turn
from hostkeeper_coordinator_fleet.verdict_acks import (
    FEATURE as VERDICT_ACKS,
    Wanted,
    acknowledge,
    asks,
    fill,
    stands_for_nothing_of,
)

comptime REFUSED: StaticString = "it lists no services and no legacy service is set"


struct HeartbeatRefused(Copyable, Equatable, Movable, Writable):
    """Why a heartbeat was refused: it lists no services and no legacy service is set, so it says nothing the coordinator can
    attribute to a service."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write(REFUSED)


struct Answered(Movable):
    """The answer to a heartbeat, and the typed order for a transport that carries them."""

    var answer: Answer
    var order: Optional[Order]

    def __init__(out self, var answer: Answer, var order: Optional[Order]):
        self.answer = answer^
        self.order = order^


struct Replied(Movable):
    """What a heartbeat's decision made: the reply, the order, the terms of an update and the acks."""

    var reply: ServiceReply
    var order: Optional[Order]
    var terms: Optional[Terms]
    var acks: List[VerdictAck]

    def __init__(out self):
        """Nothing."""
        self.reply = ServiceReply.nothing()
        self.order = Optional[Order]()
        self.terms = Optional[Terms]()
        self.acks = List[VerdictAck]()


struct CoreForces(OperatorForces, Copyable, Movable):
    """Whether a standing force of an operator orders a host of a service now: what `orders.force_orders` reads of the fleet and
    the ops state, as they were when it was made."""

    var fleet: Fleet
    var ops: OpsState
    var services: Services

    def __init__(out self, var fleet: Fleet, var ops: OpsState, var services: Services):
        self.fleet = fleet^
        self.ops = ops^
        self.services = services^

    def orders(self, service: String, id: HostId) -> Bool:
        return force_orders(self.fleet, self.ops, self.services, service, id)


def serves[
    S: Seams
](seams: S, services: Services, host: HostId, node: Node, beat: Heartbeat, ops: OpsState, now: Int) -> Bool:
    """Whether, with enrollment, the heartbeat `beat` of `host`, heard as `node` at `now`, reported a service serving: a
    service of `services` (those the heartbeat is decided over) that counts the host as present, other than the agent itself,
    healthy, with no update of it under way."""
    if not seams.enrolled() or not beat.services:
        return False
    for i in range(len(beat.services.value())):
        ref one = beat.services.value()[i]
        if one.health != Health.HEALTHY or one.updating or runs_itself(node, one.name):
            continue
        var def_ = services.get(one.name)
        if def_ and membership(def_.value(), host, node, ops, now) == Membership.PRESENT:
            return True
    return False


def _names_of(legacy: Optional[String], announced: List[ServiceBeat]) -> List[String]:
    var names = List[String]()
    if legacy:
        names.append(legacy.value().copy())
    for i in range(len(announced)):
        names.append(announced[i].name.copy())
    return names^


def reply_to[
    B: Backend, S: Seams
](
    c: Core[B],
    mut seams: S,
    mut state: FleetState,
    who: Identity,
    var beat: Heartbeat,
    orders: Bool,
    turn: Turn,
    root: TrustedRootSaid,
    basis: Basis,
    now: Int,
    mut kept: Noted,
) -> Replied:
    """What the heartbeat `beat` of `who` is answered, decided with `state` locked."""
    var own = own_beat(basis.services, beat)
    var role = basis.role_of(who)
    var legacy = c.legacy_for(beat)
    var node = node_of(role, legacy, beat, now)
    var host = who.host_id.copy()
    # An agent acknowledged its verdicts is read as still reporting the last one, so every rule below reads what it read while
    # the agent resent it.
    var acking = asks(beat)
    if acking:
        acking = False
        for i in range(len(c.features)):
            if c.features[i] == String(VERDICT_ACKS):
                acking = True
    # The verdict of a `clear_record` is no word on a release: no rule below reads it.
    var cleared = take_order_verdicts(c.ops, state, basis.services, host, legacy, beat)
    var heard = List[Heard]()
    if acking:
        var wanted = List[Wanted]()
        var asked_names = _names_of(legacy, beat.services.copy().or_else(List[ServiceBeat]()))
        for i in range(len(asked_names)):
            var want = c.desired_in(basis, asked_names[i])
            if want:
                wanted.append(Wanted(asked_names[i].copy(), want.value().version.copy()))
        var filled = fill(c.verdicts, legacy, host, beat, wanted)
        for i in range(len(filled.superseded)):
            try:
                c.verdicts.supersede(filled.superseded[i], host)
            except why:
                warn[
                    "a superseded verdict is not forgotten; it is not read, and is forgotten at a later heartbeat",
                    "hostkeeper_coordinator_fleet.heartbeat",
                ](
                    Field("service", ArgStr(filled.superseded[i].copy())),
                    Field("node_id", ArgStr(host.as_str())),
                    Field("error", ArgStr(String(why))),
                )
        heard = filled.heard.copy()
        for i in range(len(cleared)):
            heard.append(stands_for_nothing_of(cleared[i].service.copy(), Optional[UpdateResult](cleared[i].report.copy())))
    var announced = beat.services.copy().or_else(List[ServiceBeat]())
    var noted = note_halts(c.ops, basis.services, legacy, host, beat, node, now)
    var wants = c.desired_for(basis.services)
    var forces = CoreForces(state.fleet.copy(), c.ops.state(), basis.services.copy())
    var beating = Beating(basis.services.copy(), host.copy(), beat.copy(), node.copy(), orders, now)
    var healing = heal_halts(c.ops, state, basis.services, wants, forces, legacy, host, beat, node, orders, now)
    for i in range(len(healing.cleared)):
        noted.cleared.append(healing.cleared[i].copy())
    for i in range(len(healing.repairs)):
        ref repair = healing.repairs[i]
        state.autos.push(
            repair.id,
            repair.service,
            Queued(repair.version.copy(), repair.ordered.copy(), repair.halt_generation, repair.order_id()),
        )
    readiness_restarts(c.ops, state, forces, beating)
    var ops = c.ops.state()
    kept.serving = serves(seams, basis.services, host, node, beat, ops, now)
    var ordered = turn == Turn(Turn.ORDER)
    kept.running = note_running(state.fleet, c.running, host, beat, announced, legacy, ordered, seams.enrolled(), now)
    # Only a verdict the fleet takes in is stored and acknowledged.
    var retained = List[Heard]()
    for i in range(len(heard)):
        var def_ = basis.services.get(heard[i].service)
        var takes = False
        if def_:
            var how = standing(def_.value(), host, node, ops, now)
            takes = how == Standing.COUNTED or how == Standing.DROPPED
        else:
            takes = Bool(legacy) and legacy.value() == heard[i].service
        if takes:
            retained.append(heard[i].copy())
    heard = retained^
    var seen_beat = beat.copy()
    fold(state, basis, ops, Hearing(host.copy(), role.copy(), legacy.copy(), node.copy(), beat^, announced.copy(), own^), now)
    state.set_aside_all(noted.cleared, host)
    state.fleet.note_node(host.copy(), node.copy())
    state.note_cert(host, seen_beat, root.copy(), c.ops.unix_now())
    if turn == Turn(Turn.HOLD):
        return Replied()
    settle(c.ops, basis.services, state, host)
    # The bake counts the heartbeats after the one that reports a turn done.
    seams.settle_maintenance(state, host)
    var names = _names_of(legacy, announced)
    # Stable: services of one priority keep the order above.
    sort_by_priority(basis.services, names)
    # The hosts' words are in: record the last good versions and roll back what failed, before the orders below read the
    # desired states.
    for i in range(len(names)):
        var def_ = basis.services.get(names[i])
        if not def_:
            continue
        # Only the verdicts about the desired version count, and not those an override acknowledged; the others are
        # forgotten.
        var want = c.desired_in(basis, def_.value().name)
        if want:
            var acked = c.ops.marks(def_.value().name).failure_acked.copy()
            state.keep_verdicts_of(def_.value().name, want.value().version.copy(), acked)
        reconcile(def_.value(), c.ops, c.desired, state, now)
    # Only a move reads the desired states, so only a host that is moving is given them.
    var wanted = SMap[Desired]()
    if basis.moving:
        c.keep_releases(state)
        wanted = c.desired_for(basis.services)
    seams.step_move(state, basis, host, now, wanted^, c.ops.facts_generation(host.as_str()))
    # The verdicts are durable before the answer acknowledges them, and before any order.
    var out = Replied()
    out.acks = acknowledge(c.verdicts, state, host, heard, names)
    # The operator's orders go first, past the gate, to a transport that carries them.
    if orders and not state.fleet.store_lost:
        var order = next_order(state, c.ops.state(), host, basis.services, names)
        if order:
            out.order = order^
            return out^
    # One thing at a time on a host: a maintenance turn goes before the packages, and a host in its turn is given no package
    # order.
    var next = seams.maintenance_next(state, host, orders, now)
    if next.kind == MaintainNext.ORDER:
        out.order = next.order.copy()
        return out^
    if next.kind == MaintainNext.BUSY:
        return out^
    var gated = gate_order(c, state, Asked(who.copy(), legacy.copy(), noted.held.copy(), basis.copy(), orders, now), names^)
    if gated:
        var made = gated.take()
        out.reply = made.reply.copy()
        out.order = made.order.copy()
        out.terms = made.terms.copy()
    return out^


def answer[
    B: Backend, S: Seams
](
    c: Core[B],
    mut seams: S,
    who: Identity,
    var beat: Heartbeat,
    orders: Bool,
    machine_id: Optional[String],
    root: TrustedRootSaid,
) raises HeartbeatRefused -> Answered:
    """Notes a heartbeat from `who` and answers it. Raises `HeartbeatRefused`: the heartbeat lists no services (none, or a list
    that was bad and dropped) and no legacy service is set."""
    var legacy = c.legacy_for(beat)
    if not legacy and not beat.services:
        raise HeartbeatRefused()
    # Kept in the fleet's rows before the fleet's lock is taken: the decision reads them.
    c.ops.keep_beat(HostBeat.of(who, beat, legacy))
    var turn = seams.turn_of(who.host_id, machine_id)
    var asked = beat.agent_features.copy()
    # The fleet's lock is taken before the host's group is read: a move of the host runs under that lock, so the group this
    # heartbeat is decided over is never one the host has been moved out of since it was read.
    c.lock_fleet(seams)
    var now = c.now()
    c.tend_store(now)
    var state = c.take_state()
    # Over a shared store, the decision's transaction holds the gate from here, and the group is read from the state it read
    # afresh under it.
    var mode = open_decision(c, seams, state, now)
    var basis = seams.basis_of(who.host_id, c.services.copy(), c.in_group_mode())
    var kept = Noted()
    var replied = Replied()
    if mode.kind == Mode[B.Deciding].ALONE:
        replied = reply_to(c, seams, state, who, beat^, orders, turn, root, basis, now, kept)
    elif mode.kind == Mode[B.Deciding].DECIDING:
        var deciding = mode.deciding.take()
        replied = reply_to(c, seams, state, who, beat^, orders, turn, root, basis, now, kept)
        if not end_decision(c, state, deciding^, now):
            replied = Replied()
    var halts = HaltGenerations()
    var features = Optional[List[String]]()
    if len(asked) > 0:
        var mine = List[String]()
        for i in range(len(c.features)):
            for j in range(len(asked)):
                if asked[j] == c.features[i]:
                    mine.append(c.features[i].copy())
                    break
        features = Optional[List[String]](mine^)
    # The generations only to an agent that announced `halt-v1` and a coordinator that advertises it: an older agent's strict
    # reader refuses the field.
    if sends(String("halts"), features):
        var made = generations(c.ops, basis.services)
        for i in range(len(made)):
            halts.insert(made.key_at(i), made.value_at(i))
    c.put_state(state^)
    c.unlock_fleet()
    # Only now, its decision over (`Noted`).
    seams.keep_noted(who.host_id, kept^)
    # The terms only to an agent that announced `order-v1` and a coordinator that advertises it.
    var terms = replied.terms.copy()
    if not sends(String("order_id"), features):
        terms = Optional[Terms]()
    var acks = replied.acks.copy()
    if not sends(String("acks"), features):
        acks = List[VerdictAck]()
    var order_id = Optional[OrderId]()
    var order_try = Optional[UInt64]()
    var digest = Optional[PackageDigest]()
    if terms:
        order_id = Optional[OrderId](terms.value().order_id.copy())
        order_try = Optional[UInt64](terms.value().order_try)
        digest = Optional[PackageDigest](terms.value().package_digest.copy())
    return Answered(Answer(replied.reply.copy(), order_id^, order_try^, digest^, features^, halts^, acks^), replied.order.copy())


def heartbeat[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, who: Identity, var beat: Heartbeat) raises HeartbeatRefused -> Answer:
    """Notes a heartbeat from `who` and answers it, over the JSON route: no typed order is carried."""
    var made = answer(c, seams, who, beat^, False, Optional[String](), TrustedRootSaid())
    return made.answer.copy()


def heartbeat_from[
    B: Backend, S: Seams
](
    c: Core[B], mut seams: S, who: Identity, var beat: Heartbeat, machine_id: Optional[String]
) raises HeartbeatRefused -> Answer:
    """`heartbeat` from the daemon on the machine `machine_id`, when the transport carries one: with enrollment it is reported
    live, so two machines speaking for one host id mark it duplicate."""
    var made = answer(c, seams, who, beat^, False, machine_id, TrustedRootSaid())
    return made.answer.copy()


def heartbeat_with_orders[
    B: Backend, S: Seams
](
    c: Core[B], mut seams: S, who: Identity, var beat: Heartbeat, var root: TrustedRootSaid
) raises HeartbeatRefused -> Answered:
    """`heartbeat` for a transport that carries typed orders: with the answer, the operator's order for the host when one is
    due, which is sent instead of an update, and the answer's reply is then `nothing`. When the rollout gate orders an update
    with its terms, the update is the typed order, with the order id, try and package digest of the answer's terms, which the
    answer carries too, and `root` is kept."""
    return answer(c, seams, who, beat^, True, Optional[String](), root^)
