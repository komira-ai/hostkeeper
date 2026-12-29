# =============================================================================
# halt_heal.mojo -- halts that heal: the repair update of a halted host, and the halt that clears itself.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/halt_heal.rs (docs/design/host-updates.md, section 3.9). A host can hold a
# halt of a service in two places: the coordinator's, raised by its report (halt.mojo; `halt` and `halt_seen` of the
# service's marks, in a group the group's), and its own (`ServiceBeat.local_halt`), which it lifts when the generation the
# coordinator tells it is past the one it holds. Two rules clear them, as an operator's `clear_halt` does (`past_held`),
# audited `clear_halt` by the coordinator, written before memory (a write that fails leaves the halt standing, logged),
# decided on the heartbeat of the host, under the fleet's lock, before the reply's decision:
#
# 1. Retried once. The host's halt is of a target older than the version desired for its group. A halt of the coordinator
#    is cleared when every report it holds (the one that raised it, and each kept with it) names an older target, and the
#    host is one of them; a host that holds only its own halt is sent a generation past it when its `last_update` is a halt
#    of an older target (none: no retry).
# 2. Served. The host reports, outside an update, the desired version running and healthy, and its `last_update` is a
#    success with the desired version as its target: a halt of the coordinator all the reports of which are the host's is
#    cleared, and a host that holds its own halt is sent a generation past it.
#
# Neither touches a halt an operator raised, the service of the agent itself, a host that is updating the service, or what
# `paused` says is paused; nothing is healed in the coordinator's quiet start. The services cleared are answered to the
# caller, which sets the host's failed report of each aside (`FleetState.set_aside_all`) so the host is ordered the
# desired version in the same reply.
#
# The repair is a force. When rule 1 fires for a host whose daemon announced the `forced-v1` feature on a transport that
# carries typed orders, no standing force of an operator orders the host and the pick finds an entry of the desired
# version, the heal is answered with a `RepairForce`: the force of the desired version to the host with the generation the
# clear issued and the order id `repair-<n>`, `n` the number of the `clear_halt` entry. The caller queues it (the
# forces the coordinator orders by itself, a later unit's `auto_force`).
#
# Differences from the Rust:
# - `heal_halts` takes the pieces of the Rust `Beating` (the services and desired states of the basis, the host, its
#   heartbeat and node, whether the transport carries typed orders, the time) as arguments, answers the repair forces
#   instead of queueing them in the fleet's `autos` (`Healing.repairs`), and reads the standing forces of operators through
#   the `OperatorForces` seam (`orders::force_orders` is a later unit's);
# - `paused` is `self_heal::paused` (its own module is a later unit's), here because the heal reads it;
# - an `OpsStore` change is the open and land pair; `Healed.lifted` is `halt_clear.Lifted`.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_wire import Health, Heartbeat, HostId, LocalHalt, Outcome, Phase, UpdateResult, Version

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks import Ordered, order_of
from hostkeeper_decide.services import ServiceDef, Services

from hostkeeper_coordinator_fleet.bridge import group_of
from hostkeeper_coordinator_fleet.consts import COORDINATOR, FORCED_FEATURE
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt_clear import Lifted, lifted_entry, past_held
from hostkeeper_coordinator_fleet.membership import Standing, standing


struct Seen(Copyable, Movable):
    """What the heartbeat of a host says of one service."""

    var version: Version
    """The version the host runs."""
    var health: Health
    """Its health."""
    var local_halt: Optional[LocalHalt]
    """The halt the host holds of its own."""
    var last_update: Optional[UpdateResult]
    """The last update the host ran."""

    def __init__(
        out self,
        var version: Version,
        health: Health,
        var local_halt: Optional[LocalHalt],
        var last_update: Optional[UpdateResult],
    ):
        self.version = version^
        self.health = health
        self.local_halt = local_halt^
        self.last_update = last_update^

    def local_target(self) -> Optional[Version]:
        """The target the host's own halt is of: the target of its last update when that is a failure in the `halt` phase.
        None when the host holds no halt of its own or reports no such update."""
        if not self.local_halt or not self.last_update:
            return Optional[Version]()
        var last = self.last_update.value().copy()
        if last.outcome == Outcome.FAILED and last.phase and last.phase.value() == Phase.HALT:
            return Optional[Version](last.target.copy())
        return Optional[Version]()


def held_in(state: FleetState, service: String) -> Optional[UInt64]:
    """The highest generation a host the fleet keeps reports holding a halt of `service` under (`ServiceBeat.local_halt`);
    none when no host does."""
    var highest = Optional[UInt64]()
    var hosts = state.fleet.occupants_of(service)
    for i in range(len(hosts)):
        var halt = hosts[i].host.beat.local_halt.copy()
        if not halt:
            continue
        if not highest or halt.value().generation > highest.value():
            highest = Optional[UInt64](halt.value().generation)
    return highest


struct _Report(Copyable, Movable):
    """A report the standing halt holds: the host that made it and the version it was for."""

    var node: String
    var target: Version

    def __init__(out self, var node: String, var target: Version):
        self.node = node^
        self.target = target^


def _reports(marks: ServiceOps) -> List[_Report]:
    """The standing halt in `marks` and the reports kept with it, as (host, target) pairs."""
    var out = List[_Report]()
    if marks.halt:
        out.append(_Report(marks.halt.value().node_id.copy(), marks.halt.value().target.copy()))
    for i in range(len(marks.halt_seen)):
        out.append(_Report(marks.halt_seen[i].node_id.copy(), marks.halt_seen[i].target.copy()))
    return out^


def _later(a: Optional[UInt64], b: Optional[UInt64]) -> Optional[UInt64]:
    """The greater of two optional numbers, none being the least."""
    if not a:
        return b
    if not b or a.value() >= b.value():
        return a
    return b


def lift_heal(
    mut marks: ServiceOps, stands: Bool, own: Optional[UInt64], held: Optional[UInt64]
) -> Optional[Lifted]:
    """Lifts the halt of the host as `past_held` does when `stands` (a halt of the coordinator that names it stands, and
    goes), else its own halt alone: the generation issued is one past the one the host holds, unless that is below the one
    issued already."""
    if stands:
        return past_held(marks, held)
    if not own or own.value() < marks.halt_generation:
        return Optional[Lifted]()
    if own.value() == UInt64.MAX:
        return Optional[Lifted]()
    marks.halt_generation = own.value() + 1
    return Optional[Lifted](Lifted(Optional[Halt]()))


struct Healed(Copyable, Movable):
    """What `mend` did."""

    var lifted: Lifted
    """What was lifted."""
    var why: String
    """Why, as the audit says it."""
    var retried: Bool
    """Whether rule 1 (retried once) did it."""
    var generation: UInt64
    """The halt generation issued by the clear."""

    def __init__(out self, var lifted: Lifted, var why: String, retried: Bool, generation: UInt64):
        self.lifted = lifted^
        self.why = why^
        self.retried = retried
        self.generation = generation


def mend(
    mut marks: ServiceOps,
    node: String,
    seen: Seen,
    wanted: Version,
    held: Optional[UInt64],
    forced: Bool,
) -> Optional[Healed]:
    """Heals the halt of the host `node` in `marks` if a rule applies. `held` is the highest generation any host of the
    fleet holds a halt of the service under; `forced` whether the retry is a force of the desired version. Nothing changes
    when it answers none."""
    if marks.halt and marks.halt.value().origin == HaltOrigin.OPERATOR:
        return Optional[Healed]()
    var own = Optional[UInt64]()
    if seen.local_halt:
        own = Optional[UInt64](seen.local_halt.value().generation)
    var highest = _later(held, own)
    var kept = _reports(marks)
    var theirs = Optional[Version]()
    for i in range(len(kept)):
        if kept[i].node == node:
            theirs = Optional[Version](kept[i].target.copy())
            break
    var stands = Bool(theirs)
    var retried = Optional[Version]()
    var local = seen.local_target()
    if stands:
        var every_older = True
        for i in range(len(kept)):
            if kept[i].target.at_least(wanted):
                every_older = False
        if every_older and (not local or not local.value().at_least(wanted)):
            retried = theirs.copy()
    elif local and not local.value().at_least(wanted):
        retried = local.copy()
    var reached = False
    if seen.last_update:
        reached = seen.last_update.value().outcome == Outcome.SUCCEEDED and seen.last_update.value().target == wanted
    var why = String()
    if retried:
        var by = String()
        if forced:
            by = String(" by a force")
        why = String("retried once", by, ": ", wanted, " is desired, newer than ", retried.value(), ", at which the host halted")
    elif seen.version == wanted and seen.health == Health.HEALTHY and reached:
        if stands:
            for i in range(len(kept)):
                if kept[i].node != node:
                    return Optional[Healed]()
        why = String("the host serves the desired version ", wanted)
    else:
        return Optional[Healed]()
    var did_retry = Bool(retried)
    var lifted = lift_heal(marks, stands, own, highest)
    if not lifted:
        return Optional[Healed]()
    return Optional[Healed](Healed(lifted.take(), why^, did_retry, marks.halt_generation))


struct Cleared(Copyable, Movable):
    """A halt `heal` cleared."""

    var retried: Bool
    """Whether rule 1 cleared it."""
    var generation: UInt64
    """The halt generation the clear issued."""
    var seq: UInt64
    """The number of the `clear_halt` audit entry."""

    def __init__(out self, retried: Bool, generation: UInt64, seq: UInt64):
        self.retried = retried
        self.generation = generation
        self.seq = seq


def _heal[
    B: Backend
](
    ops: OpsStore[B],
    group: Optional[GroupName],
    service: String,
    node: String,
    seen: Seen,
    wanted: Version,
    held: Optional[UInt64],
    forced: Bool,
) raises OpsError -> Optional[Cleared]:
    var open = ops.open_change(Write.BEFORE_MEMORY)
    var marks = open.state.marks_in(group, service)
    var healed = mend(marks, node, seen, wanted, held, forced)
    if not healed:
        ops.abandon(open^)
        return Optional[Cleared]()
    open.state.put_marks_in(group, service, marks^)
    var done = healed.take()
    var entry = lifted_entry(Named(String(COORDINATOR)), service, group, done.lifted, done.why)
    entry.node_id = Optional[String](node.copy())
    var landed = ops.land(open^, entry^)
    return Optional[Cleared](Cleared(done.retried, done.generation, landed.seq))


def heal[
    B: Backend
](
    ops: OpsStore[B],
    group: Optional[GroupName],
    service: String,
    id: HostId,
    seen: Seen,
    wanted: Version,
    held: Optional[UInt64],
    forced: Bool,
) -> Optional[Cleared]:
    """Heals the halt of `service` in `group` the host `id` holds (`mend`), on the marks as they stand under the writers'
    lock; written first, so a write that fails leaves the halt standing. Answers what was cleared, none when nothing was.
    `held` is the highest generation a host holds the service under, and `forced` whether the retry is a force."""
    var node = id.as_str()
    try:
        return _heal(ops, group, service, node, seen, wanted, held, forced)
    except why:
        error["a halt that should heal could not be cleared: it stands", "hostkeeper_coordinator_fleet.halt_heal"](
            Field("service", ArgStr(service.copy())),
            Field("node_id", ArgStr(node.copy())),
            Field("why", ArgStr(String(why))),
        )
        return Optional[Cleared]()


def paused(def_: ServiceDef, state: FleetState, id: HostId) -> Bool:
    """Whether self-healing is paused for the host `id` of the service `def_`: the group the definition was made for pauses
    it (a definition of no group, a coordinator without groups, is never paused by a policy), or an operator holds the
    service on the host (`self_heal::paused`)."""
    if def_.scope and def_.scope.value().self_heal_paused:
        return True
    return state.fleet.is_held(def_.name, id)


trait OperatorForces:
    """The standing forces of operators: what `orders::force_orders` reads of the fleet and the ops state."""

    def orders(self, service: String, id: HostId) -> Bool:
        """Whether a standing force of an operator orders the host `id` of `service`."""
        ...


struct NoForces(OperatorForces, Copyable, Movable):
    """No operator's force stands."""

    def __init__(out self):
        pass

    def orders(self, service: String, id: HostId) -> Bool:
        return False


struct RepairForce(Copyable, Movable):
    """The repair force a retried host is to be sent: the force of the desired version with the generation the clear issued
    and the order id `repair-<n>`."""

    var service: String
    """The service."""
    var id: HostId
    """The host."""
    var version: Version
    """The desired version forced."""
    var ordered: Ordered
    """What the pick found for the host at that version."""
    var halt_generation: UInt64
    """The halt generation the order carries."""
    var seq: UInt64
    """The number of the `clear_halt` entry the order id names."""

    def __init__(
        out self,
        var service: String,
        var id: HostId,
        var version: Version,
        var ordered: Ordered,
        halt_generation: UInt64,
        seq: UInt64,
    ):
        self.service = service^
        self.id = id^
        self.version = version^
        self.ordered = ordered^
        self.halt_generation = halt_generation
        self.seq = seq

    def order_id(self) -> String:
        """The order id of the force: `repair-<n>`."""
        return String("repair-", self.seq)


struct Healing(Copyable, Movable):
    """What `heal_halts` did for one heartbeat."""

    var cleared: List[String]
    """The services cleared, whose failed report the caller sets aside."""
    var repairs: List[RepairForce]
    """The forces to queue for the host."""

    def __init__(out self):
        self.cleared = List[String]()
        self.repairs = List[RepairForce]()


def repair_of[
    F: OperatorForces
](
    state: FleetState,
    forces: F,
    node: Node,
    orders: Bool,
    service: String,
    wanted: Version,
    id: HostId,
) -> Optional[Ordered]:
    """What a repair force of `service` at `wanted` to the host `id` would carry, when the host can be sent one: the
    heartbeat is on a transport that carries typed orders, its daemon announced the `forced-v1` feature, no standing force
    of an operator orders it, and the pick finds an entry of the version for it."""
    var can = orders and node.has_feature(String(FORCED_FEATURE))
    if not can or forces.orders(service, id):
        return Optional[Ordered]()
    return order_of(state.fleet, service, wanted, id)


def heal_halts[
    B: Backend, F: OperatorForces
](
    ops: OpsStore[B],
    state: FleetState,
    services: Services,
    wants: SMap[Desired],
    forces: F,
    legacy: Optional[String],
    id: HostId,
    beat: Heartbeat,
    node: Node,
    orders: Bool,
    now: Int,
) -> Healing:
    """Heals the halts the heartbeat `beat` of the host `id` shows the host holds, for the `legacy` service (its top-level
    facts, when one is set) and for each service it lists, that `services` count it in. Answers the services cleared, whose
    failed report the caller sets aside, and the repair forces to queue: a host retried once is to be sent a force of the
    desired version when `orders` and it can be sent one (the module's header). Under the fleet's lock, before the heartbeat
    is decided."""
    var out = Healing()
    if state.fleet.is_quiet(now):
        return out^
    var names = List[String]()
    var updating = List[Bool]()
    var heard = List[Seen]()
    if legacy:
        names.append(legacy.value().copy())
        updating.append(Bool(beat.updating))
        heard.append(Seen(beat.version.copy(), beat.health, Optional[LocalHalt](), beat.last_update.copy()))
    if beat.services:
        ref listed = beat.services.value()
        for i in range(len(listed)):
            names.append(listed[i].name.copy())
            updating.append(Bool(listed[i].updating))
            heard.append(Seen(listed[i].version.copy(), listed[i].health, listed[i].local_halt.copy(), listed[i].last_update.copy()))
    for i in range(len(names)):
        var service = names[i].copy()
        var own = False
        if beat.agent:
            own = beat.agent.value().name.as_str() == service
        var def_ = services.get(service)
        if not def_ or updating[i] or own:
            continue
        var group = group_of(def_.value())
        var snapshot = ops.state()
        var counted_here = standing(def_.value(), id, node, snapshot, now) == Standing.COUNTED
        var stands = Bool(snapshot.halt_in(group, service))
        if not counted_here or not (stands or Bool(heard[i].local_halt)) or paused(def_.value(), state, id):
            continue
        var want = wants.get(service)
        if not want:
            continue
        var wanted = want.value().version.copy()
        var held = held_in(state, service)
        var repair = repair_of(state, forces, node, orders, service, wanted, id)
        var healed = heal(ops, group, service, id, heard[i], wanted, held, Bool(repair))
        if not healed:
            continue
        out.cleared.append(service.copy())
        if healed.value().retried and repair:
            out.repairs.append(
                RepairForce(
                    service^, id.copy(), wanted^, repair.take(), healed.value().generation, healed.value().seq
                )
            )
    return out^
