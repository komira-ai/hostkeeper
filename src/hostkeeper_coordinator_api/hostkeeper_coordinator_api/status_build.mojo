# =============================================================================
# status_build.mojo -- the status of the fleet: every service with its hosts, the counts, the holds, the agents.
# =============================================================================
#
# The port of the build half of crates/hostkeeper-coordinator/src/status.rs (`host_status`, `Coordinator::status_of`) and of
# `Coordinator::status_in` of service.rs. `status_of` reads the fleet once, under its lock: the lock is taken (with the operator's marks
# refreshed), the fleet's state is copied, the lock is let go, and everything is built from that copy and one reading of the
# operations state, so a status is one moment of the fleet.
#
# `StatusExtras` is what `Releases.Status` adds inside the same read: the update plan and the unheard nodes of each service
# (`service`) and the status of each pair of a host group (`whole`). The JSON route passes `NoExtras`.
#
# Differences from the Rust: the desired state of a service is held as the decision's `Desired` and as the text serde writes
# (status_types.mojo); `server_certificate` is not held; `service_hosts` has no fleet state to read the outstanding order from,
# so it leaves `order` none, and `service_hosts_in` (which has one) fills it.
# =============================================================================

from hostkeeper_coordinator_fleet.bridge import desired_of, on_bad_version
from hostkeeper_coordinator_fleet.converge import role_counts
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.group_converge import pair_convergence
from hostkeeper_coordinator_fleet.halt import decide
from hostkeeper_coordinator_fleet.membership import members
from hostkeeper_coordinator_fleet.retries import Outstanding
from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_wire import Agent, HostId

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.status_types import AgentStatus, HostStatus, ServiceHostStatus, ServiceStatus, Status


trait StatusExtras:
    """What a reader of the status adds inside the read, over the fleet it holds."""

    def service(mut self, def_: ServiceDef, fleet: Fleet, now: Int, mut status: ServiceStatus):
        """Adds to the status of the service `def_` of the rollout file."""
        ...

    def whole(mut self, fleet: Fleet, now: Int, mut status: Status):
        """Adds to the whole status, once every service is in it."""
        ...


struct NoExtras(StatusExtras):
    """Adds nothing: the JSON status, whose bytes are frozen."""

    def __init__(out self):
        pass

    def service(mut self, def_: ServiceDef, fleet: Fleet, now: Int, mut status: ServiceStatus):
        pass

    def whole(mut self, fleet: Fleet, now: Int, mut status: Status):
        pass


def seams_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C]) -> GroupSeams[E]:
    """The seams of a read of the fleet over the host groups, the operations state and the rollout file as they are now."""
    return GroupSeams[E](
        api.enrolled.copy(),
        api.coordinator.core.desired.held_copy(),
        api.coordinator.core.ops.state(),
        api.coordinator.core.services.copy(),
    )


def _agent_of(fleet: Fleet, id: HostId) -> AgentStatus:
    var node = fleet.node(id)
    if node and node.value().agent:
        ref agent = node.value().agent.value()
        return AgentStatus(agent.name.as_str(), Optional[String](agent.version.as_str()))
    return AgentStatus(String("kbf-updater"), Optional[String]())


def host_status(fleet: Fleet, service: String, id: HostId, host: Host, now: Int) -> HostStatus:
    """The host `id` as the status shows it for `service`: whether it is up and holds a slot counted for that service."""
    var beat = host.beat.copy()
    beat.agent = Optional[Agent]()
    var silent = now - host.seen
    return HostStatus(
        id.as_str(),
        _agent_of(fleet, id),
        host.role_name(),
        host.is_live(now),
        fleet.is_up(service, id, host, now),
        fleet.holds_slot(service, id, host, now),
        UInt64(silent) if silent > 0 else UInt64(0),
        beat^,
    )


def _in_group(def_: ServiceDef, host: Host) -> Bool:
    var group = def_.group()
    return not group or host.role_name() == group.value().as_str()


def service_hosts_in[
    B: Backend
](
    c: Core[B], services: Services, wants: SMap[Desired], state: FleetState, ops: OpsState, def_: ServiceDef, now: Int
) -> List[ServiceHostStatus]:
    """Every host that heartbeated the service `def_` (`Fleet.hosts_in`: those the service counts, of its group alone for a service
    made for one), by node id, each with the rule that holds an order back, the bad version it runs and its outstanding order."""
    var out = List[ServiceHostStatus]()
    var heard = state.fleet.hosts_of(def_.name)
    for i in range(len(heard)):
        if not _in_group(def_, heard[i].host):
            continue
        var why = decide(c.ops, services, wants, def_.name, state.fleet, heard[i].id, now).why()
        var hold = Optional[String]()
        if why:
            hold = Optional[String](String(why.value().as_str()))
        out.append(
            ServiceHostStatus(
                host_status(state.fleet, def_.name, heard[i].id, heard[i].host, now),
                hold^,
                on_bad_version(state.fleet, ops, def_.name, heard[i].id),
                state.outstanding(def_.name, heard[i].id, now),
            )
        )
    return out^


def service_hosts[B: Backend](c: Core[B], fleet: Fleet, def_: ServiceDef, now: Int) -> List[ServiceHostStatus]:
    """`service_hosts_in` over the coordinator's own services and desired states, for a reader that holds a fleet and no fleet state;
    no host carries its outstanding order."""
    var out = List[ServiceHostStatus]()
    var wants = c.desired_for(c.services)
    var ops = c.ops.state()
    var heard = fleet.hosts_of(def_.name)
    for i in range(len(heard)):
        if not _in_group(def_, heard[i].host):
            continue
        var why = decide(c.ops, c.services, wants, def_.name, fleet, heard[i].id, now).why()
        var hold = Optional[String]()
        if why:
            hold = Optional[String](String(why.value().as_str()))
        out.append(
            ServiceHostStatus(
                host_status(fleet, def_.name, heard[i].id, heard[i].host, now),
                hold^,
                on_bad_version(fleet, ops, def_.name, heard[i].id),
                Optional[Outstanding](),
            )
        )
    return out^


def service_status[
    B: Backend
](
    c: Core[B],
    services: Services,
    wants: SMap[Desired],
    state: FleetState,
    ops: OpsState,
    def_: ServiceDef,
    held: Optional[StoreDesired],
    now: Int,
    enrolled_empty: Optional[Bool],
) -> ServiceStatus:
    """The status of `def_`, a service of `services` whose own desired state is `held`: the rollout file's, or, for a service made
    for a host group, the group's (`Coordinator::status_of`). `enrolled_empty` is whether the enrollment holds no host in the group
    of a service made for one. No plan and no unheard node: they are the extras'."""
    var desired = Optional[Desired]()
    if held:
        desired = Optional[Desired](desired_of(held.value()))
    var hosts = service_hosts_in(c, services, wants, state, ops, def_, now)
    var up = 0
    var slots = 0
    for i in range(len(hosts)):
        if hosts[i].host.up:
            up += 1
        if hosts[i].host.holds_slot:
            slots += 1
    var out = ServiceStatus(pair_convergence(def_, desired, state.fleet, ops, now, c.commit, enrolled_empty))
    out.desired = desired^
    if held:
        out.desired_json = Optional[String](held.value().to_json().serialize())
    out.roles = role_counts(def_, out.desired, state.fleet, now)
    out.hosts = hosts^
    out.members = members(def_, state.fleet, ops, out.desired, now)
    out.up = up
    out.slots_held = slots
    return out^


def status_of[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, X: StatusExtras
](mut api: Api[B, E, K, S, C], mut extras: X) -> Status:
    """The status of the coordinator now (`Coordinator::status_in`): one read of the fleet and of the operations state."""
    var seams = seams_of(api)
    ref c = api.coordinator.core
    var now = c.now()
    c.lock_fleet(seams)
    var state = c._cell[].state.copy()
    c.unlock_fleet()
    var ops = c.ops.state()
    var all = c.desired.all()
    var wants = c.desired_for(c.services)
    var out = Status(c.commit.copy())
    if c.legacy:
        var heard = state.fleet.hosts_of(c.legacy.value())
        for i in range(len(heard)):
            out.hosts.append(host_status(state.fleet, c.legacy.value(), heard[i].id, heard[i].host, now))
    var defs = c.services.defs()
    for i in range(len(defs)):
        var one = service_status(c, c.services, wants, state, ops, defs[i], c.desired.get(defs[i].name), now, Optional[Bool]())
        extras.service(defs[i], state.fleet, now, one)
        out.per_service.put(defs[i].name, one^)
    if c.legacy:
        var held = c.desired.get(c.legacy.value())
        if held:
            out.desired = Optional[Desired](desired_of(held.value()))
            out.desired_json = Optional[String](held.value().to_json().serialize())
    for i in range(len(all)):
        out.services.put(all.key_at(i), desired_of(all.value_at(i)))
        out.services_json.put(all.key_at(i), all.value_at(i).to_json().serialize())
    out.quiet = state.fleet.is_quiet(now)
    out.services_dropped = c.services_dropped()
    out.extras_dropped = c.extras_counts()
    out.ops = ops.without_defaults()
    extras.whole(state.fleet, now, out)
    return out^
