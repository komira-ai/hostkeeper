# =============================================================================
# readiness_restart.mojo -- the readiness restart: a force of the version a host runs, for a service that does not answer.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/readiness_restart.rs (docs/design/host-updates.md, section 3.9): a service whose
# manifest asks for it (`Manifest.readiness`) is restarted, by a force of the version it runs, on a host where it runs and does
# not answer its health URL.
#
# The coordinator reads the heartbeats of the host, under the fleet's lock, before the decision of the reply. A service is
# *unready* in a heartbeat when it is `unhealthy` for the reason `status_non_2xx` or `unreachable`, the host is not updating it,
# holds no halt of it of its own, and no halt of the coordinator names the host (or an operator's halt stands), the host is
# counted for the service, nothing of the host or its group pauses self-healing (`paused`), no standing force of an operator
# orders the host, the service is not the agent's own, the coordinator is past its quiet start, the heartbeat is on a transport
# that carries typed orders from a daemon that announced `forced-v1`, no order of the service is outstanding or queued, the pick
# finds an entry of the version the host reports running, and the manifest of that entry has a `readiness`. Any heartbeat that
# is not so ends the window the service has been unready for (restart_tracker.mojo: it starts again at the next that is, and so
# it does after a silence of the host of `DOWN_AFTER` or more between two heartbeats). The platform the entry is picked by is the
# one the fleet noted of the host's last heartbeat, so the first heartbeat the coordinator hears of a host starts no window.
#
# Once a service has been unready in every heartbeat for `restart_after_secs`, and fewer than `max_restarts_per_hour` restarts of
# it were ordered on the host in the last hour, the coordinator writes the audit line `readiness_restart` (by `coordinator`, the
# host, the service, the group and why), and only then queues a `force` of the version the host runs, with the entry picked for
# it, the halt generation this coordinator has issued for the service (a restart never raises it, so a hold the daemon has is left
# as it is), and the order id `readiness-restart-<n>`, `n` the number of the audit entry. The window starts again at the restart.
# With the restarts of the hour used up, it writes `readiness_restart_capped` once, and orders none until an hour after the
# oldest. A write that fails queues nothing and is tried again at the next heartbeat.
#
# Differences from the Rust:
# - a free function over the fleet state and the ops store; `Beating` holds the services of the basis the heartbeat is decided over
#   and the heartbeat's host id in place of the identity; the standing forces of operators are read through the `OperatorForces`
#   seam (`force_orders` of orders.mojo is what the seam is implemented with);
# - the policy is read off `PickEntry.readiness` (picks_release.mojo reads it off the manifest) where the Rust reads the manifest
#   of the entry; times are whole seconds; an `OpsStore` change is the open and land pair.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_wire import Health, Heartbeat, HostId, ServiceBeat, Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.halts import HaltOrigin
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_decide.host import Node
from hostkeeper_decide.picks import Ordered, order_of
from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.auto_queue import Kind, Queued
from hostkeeper_coordinator_fleet.bridge import group_of
from hostkeeper_coordinator_fleet.consts import COORDINATOR, FORCED_FEATURE
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt_heal import OperatorForces
from hostkeeper_coordinator_fleet.membership import Standing, standing
from hostkeeper_coordinator_fleet.restart_tracker import ACTION, ACTION_CAPPED, Due
from hostkeeper_coordinator_fleet.self_heal import paused


struct Beating(Copyable, Movable):
    """The heartbeat of a host as the rules that order a force by themselves read it: the services it is decided over, the
    host, what it said, how it is counted, whether its transport carries typed orders, and the time."""

    var services: Services
    var id: HostId
    var beat: Heartbeat
    var node: Node
    var orders: Bool
    """Whether the heartbeat is on a transport that carries typed orders."""
    var now: Int

    def __init__(
        out self, var services: Services, var id: HostId, var beat: Heartbeat, var node: Node, orders: Bool, now: Int
    ):
        self.services = services^
        self.id = id^
        self.beat = beat^
        self.node = node^
        self.orders = orders
        self.now = now


struct _Plan(Copyable, Movable):
    """What a restart of a service of a host is, as `_plan_of` finds it."""

    var group: Optional[String]
    """The group the service is of, for the audit."""
    var after: Int
    """Seconds unready before a restart."""
    var max: Int
    """Restarts in an hour at most."""
    var running: Version
    """The version the host runs: the one forced."""
    var ordered: Ordered
    """What the pick found for the host at that version."""
    var generation: UInt64
    """The halt generation this coordinator has issued for the service."""

    def __init__(
        out self,
        var group: Optional[String],
        after: Int,
        max: Int,
        var running: Version,
        var ordered: Ordered,
        generation: UInt64,
    ):
        self.group = group^
        self.after = after
        self.max = max
        self.running = running^
        self.ordered = ordered^
        self.generation = generation


def why(secs: Int, reason: String, rest: String) -> String:
    """The reason a restart is audited with."""
    return String("not ready for ", secs, " s (", reason, "): ", rest)


def unready(one: ServiceBeat) -> Optional[String]:
    """What a heartbeat's entry of a service says that a restart reads: the reason it is unready, when it is: unhealthy for
    `status_non_2xx` or `unreachable`, not updating, and holding no halt of its own."""
    if not one.health_reason:
        return Optional[String]()
    var reason = one.health_reason.value()
    var restartable = reason == "status_non_2xx" or reason == "unreachable"
    if one.health == Health.UNHEALTHY and not one.updating and not one.local_halt and restartable:
        return Optional[String](reason^)
    return Optional[String]()


def _plan_of[
    B: Backend, F: OperatorForces
](ops: OpsStore[B], state: FleetState, forces: F, beating: Beating, one: ServiceBeat) -> Optional[_Plan]:
    """What applies to the service of `one` on the host, when nothing keeps it from being restarted: it is not the agent's
    own, the host is counted for it and no halt names it, nothing pauses it, no operator's force orders the host, no order of it
    is outstanding or waits, and the entry picked of the version the host runs asks for a readiness policy."""
    var service = one.name.copy()
    var own = False
    if beating.beat.agent:
        own = beating.beat.agent.value().name.as_str() == service
    var found = beating.services.get(service)
    if own or not found:
        return Optional[_Plan]()
    var def_ = found.take()
    var group = group_of(def_)
    var snapshot = ops.state()
    var counted = standing(def_, beating.id, beating.node, snapshot, beating.now) == Standing.COUNTED
    var named = False
    var halt = snapshot.halt_in(group, service)
    if halt:
        named = halt.value().origin == HaltOrigin.OPERATOR or halt.value().node_id == beating.id.as_str()
    var seen = snapshot.halt_seen_in(group, service)
    for i in range(len(seen)):
        if seen[i].node_id == beating.id.as_str():
            named = True
    var forced = forces.orders(service, beating.id)
    if not counted or named or forced:
        return Optional[_Plan]()
    if paused(def_, state, beating.id) or state.fleet.is_ordered(service, beating.id, beating.now):
        return Optional[_Plan]()
    if state.autos.is_queued(beating.id, service):
        return Optional[_Plan]()
    var ordered = order_of(state.fleet, service, one.version, beating.id)
    if not ordered or not ordered.value().entry.readiness:
        return Optional[_Plan]()
    var policy = ordered.value().entry.readiness.value().copy()
    var label = Optional[String]()
    if group:
        label = Optional[String](group.value().as_str())
    return Optional[_Plan](
        _Plan(
            label^,
            Int(policy.restart_after_secs),
            Int(policy.max_per_hour),
            one.version.copy(),
            ordered.take(),
            snapshot.halt_generation_in(group, service),
        )
    )


def _act[
    B: Backend
](ops: OpsStore[B], mut state: FleetState, beating: Beating, one: ServiceBeat, plan: _Plan, reason: String, due: Due):
    """Acts on what is due for the service of `one`: audits, and only then queues the force; or audits the cap once."""
    if due.kind == Due.WAIT:
        return
    var id = beating.id.copy()
    var restart = due.kind == Due.RESTART
    var action = String(ACTION_CAPPED)
    var rest = String(plan.max, " restarts in the last hour already; no more until an hour after the oldest")
    if restart:
        action = String(ACTION)
        rest = String("restart ", due.nth, " of at most ", plan.max, " in an hour")
    var entry = AuditEntry.new(String(COORDINATOR), action)
    entry.service = Optional[String](one.name.copy())
    entry.node_id = Optional[String](id.as_str())
    entry.host_group = plan.group.copy()
    entry.reason = Optional[String](why(due.secs, reason, rest))
    try:
        var open = ops.open_change(Write.BEFORE_MEMORY)
        var landed = ops.land(open^, entry^)
        if restart:
            state.restarts.restarted(id, one.name, beating.now)
            state.autos.push(
                id,
                one.name,
                Queued(
                    plan.running.copy(), plan.ordered.copy(), plan.generation, Kind(Kind.RESTART).order_id(landed.seq)
                ),
            )
        else:
            state.restarts.said_capped(id, one.name)
    except why:
        error[
            "a readiness restart could not be audited: nothing is ordered, and it is tried again at the next heartbeat",
            "hostkeeper_coordinator_fleet.readiness_restart",
        ](
            Field("service", ArgStr(one.name.copy())),
            Field("node_id", ArgStr(id.as_str())),
            Field("action", ArgStr(action.copy())),
            Field("why", ArgStr(String(why))),
        )


def readiness_restarts[
    B: Backend, F: OperatorForces
](ops: OpsStore[B], mut state: FleetState, forces: F, beating: Beating):
    """Decides the readiness restarts of the host from its heartbeat: for each service it lists, notes whether it is unready,
    and orders a restart when the window and the cap allow. Under the fleet's lock, before the heartbeat is decided."""
    var listed = List[ServiceBeat]()
    if beating.beat.services:
        listed = beating.beat.services.value().copy()
    var names = List[String]()
    for i in range(len(listed)):
        names.append(listed[i].name.copy())
    state.restarts.reset_unlisted(beating.id, names, beating.now)
    var carries = beating.orders and beating.node.has_feature(String(FORCED_FEATURE))
    if not carries:
        # A force queued for the host is not kept for a heartbeat that could carry it later.
        state.autos.drop_queued(beating.id)
    for i in range(len(listed)):
        var reason = unready(listed[i])
        var plan = Optional[_Plan]()
        if reason and carries and not state.fleet.is_quiet(beating.now):
            plan = _plan_of(ops, state, forces, beating, listed[i])
        if not plan:
            state.restarts.reset(beating.id, listed[i].name, beating.now)
            continue
        var due = state.restarts.observe(beating.id, listed[i].name, beating.now, plan.value().after, plan.value().max)
        _act(ops, state, beating, listed[i], plan.value(), reason.value(), due)
