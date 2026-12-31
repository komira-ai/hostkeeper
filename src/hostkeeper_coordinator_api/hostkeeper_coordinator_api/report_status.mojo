# =============================================================================
# report_status.mojo -- `Releases.Status`: the status of the fleet as `hostkeeper.operator.v1` says it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/report.rs (`status`, `convergence`, `service_status`, `desired_state`, `service_marks`,
# `force_command`, `shell_word`, `halt_record`, `halt_ack`, `failure_ack`, `hosts`, `unheard_host`, `service_host`, `host_service`,
# `stage_of`, `member_service`, `heard_unix`), `group_statuses` of group_converge.rs and the `Releases.Status` adapter of grpc/operator.rs.
# The plan and the unheard nodes are in report_plan.mojo; the mapping of one host's beat is in report_host.mojo; the mapping of an
# enum is in report_enums.mojo.
#
# `status` maps the `Status` of status_types (the build is status_build.mojo) and cannot fail. `releases_status_call` builds one status
# with the plan and the unheard nodes of each service filled inside the one read of the fleet, adds the pairs of a host group when the
# coordinator holds one, and maps it.
#
# Differences from the Rust: the pairs of a host group are built from a second read of the fleet taken right after the first (the first
# read is the one the `StatusExtras` hook of each service of the rollout file sees), because the pairs need the fleet's state (the orders
# outstanding) and not only its fleet; the plan of a group's pair is filled from that read. A request that is not a `StatusRequest` is
# `invalid_request` of `ReleasesRefusal` (tonic answers its own message for it).
# =============================================================================

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import UpdateResult as ProtoUpdateResult
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.hosts_orders import CurrentOrder
from hostkeeper_proto.operator import Convergence as ProtoConvergence
from hostkeeper_proto.operator import DesiredState, FailureAck as ProtoFailureAck, ForceRecord as ProtoForce
from hostkeeper_proto.operator import HaltRecord, HoldMark as ProtoHold
from hostkeeper_proto.operator import GateReason, HostService, ReleasesRefusal, ServiceHost as ProtoServiceHost
from hostkeeper_proto.operator import ServiceMarks, ServiceStatus as ProtoServiceStatus
from hostkeeper_proto.operator import StatusRequest, StatusResponse
from hostkeeper_proto.rollouts import RolloutPlan
from hostkeeper_wire import UpdateResult

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.force import ForceRecord
from hostkeeper_coordinator_store.halts import FailureAck, Halt, HaltAck
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.bridge import desired_of
from hostkeeper_coordinator_fleet.caller import Caller, entry_proto
from hostkeeper_coordinator_fleet.converge_types import Convergence
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.desired_groups import held_group_desired
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.membership import Member, Membership

from hostkeeper_coordinator_groups.convergence_proto import convergence_proto, count
from hostkeeper_coordinator_groups.group_decide import decide_name, services_of
from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_coordinator_groups.operator_holds import hold_proto

from hostkeeper_decide.desired import Desired, RoleLimits
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.group_scope import Leaving
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services

from hostkeeper_coordinator_api.answers import json_quote
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, judge_caller, read_message, refused, unimplemented
from hostkeeper_coordinator_api.refusals import SVC_RELEASES
from hostkeeper_coordinator_api.report_enums import gate_reason, membership, service_health, why_named
from hostkeeper_coordinator_api.report_host import installed_version, service_beat, update_result
from hostkeeper_coordinator_api.report_plan import plan_in, unheard_of
from hostkeeper_coordinator_api.status_build import StatusExtras, seams_of, service_status, status_of
from hostkeeper_coordinator_api.status_types import (
    GroupStatus,
    ServiceHostStatus,
    ServiceStatus,
    Status,
    UnheardHost,
)


def heard_unix(seen: Int, now: Int, unix_now: UInt64) -> UInt64:
    """The Unix time of `seen`, a time by the coordinator's clock, when that clock reads `now` and the wall clock `unix_now`: `unix_now` less
    the whole seconds since `seen`, not below 0."""
    var since = now - seen
    if since < 0:
        since = 0
    if UInt64(since) > unix_now:
        return 0
    return unix_now - UInt64(since)


def convergence(found: Convergence) -> ProtoConvergence:
    """The convergence as `Releases.Converge` answers it: no write record and no force."""
    return convergence_proto(found)


def shell_word(text: String) -> String:
    """`text` as one POSIX shell word: as it is when it has only letters, digits and `._-/:@%+=,`, else in single quotes, each single quote
    written as `'\\''`."""
    var plain = text.byte_length() > 0
    for c in text.codepoints():
        var n = Int(c)
        var letter = (n >= 48 and n <= 57) or (n >= 65 and n <= 90) or (n >= 97 and n <= 122)
        if not (letter or Bool(String("._-/:@%+=,").find(String(c)))):
            plain = False
            break
    if plain:
        return text.copy()
    return String("'", text.replace(String("'"), String("'\\''")), "'")


def force_command(
    name: String, group: Optional[GroupName], desired: String, node_id: String, check: String, target: String
) -> String:
    """The `hk releases force` command that forces the host `node_id` of a halt to `desired`, the version desired for `group` (the service
    `name` without groups); none for a halt that names no host. The request names the host and is read from stdin; the reason is
    `repair: <check> halt at <target>`. Each word and the JSON are quoted for a POSIX shell."""
    if node_id.byte_length() == 0:
        return String()
    var request = String('{"hosts":{"nodeIds":[', json_quote(node_id), "]}}")
    var named = check.copy()
    if named.byte_length() == 0:
        named = String("unspecified")
    var reason = String("repair: ", named, " halt at ", target)
    var command = String(
        "printf '%s\\n' ", shell_word(request), " | hk releases force --service ", shell_word(name), " --version ", shell_word(desired)
    )
    if group:
        command += String(" --host-group ", shell_word(group.value().as_str()))
    command += String(" --reason ", shell_word(reason), " --request -")
    return command^


def _force_of(
    name: String, group: Optional[GroupName], desired: Optional[Desired], node_id: String, check: String, target: String
) -> String:
    """The force command of a halt of the service `name`, none without a desired version."""
    if not desired:
        return String()
    return force_command(name, group, desired.value().version.as_str(), node_id, check, target)


def desired_state(desired: Desired) -> DesiredState:
    """A desired state with its limits per role and its package digest."""
    var max_updating = Dict[String, UInt32]()
    var roles = desired.max_updating.roles()
    for i in range(len(roles)):
        max_updating[roles[i]] = count(desired.max_updating.get(roles[i]).value())
    var min_up = Dict[String, UInt32]()
    roles = desired.min_up.roles()
    for i in range(len(roles)):
        min_up[roles[i]] = count(desired.min_up.get(roles[i]).value())
    var digest = Optional[String]()
    if desired.release_digest:
        digest = Optional[String](desired.release_digest.value().as_str())
    return DesiredState(
        desired.version.as_str(), max_updating^, min_up^, digest^, desired.release_index.copy()
    )


def _report(report: Optional[UpdateResult]) -> Optional[ProtoUpdateResult]:
    if report:
        return Optional[ProtoUpdateResult](update_result(report.value()))
    return Optional[ProtoUpdateResult]()


def _halt_record(halt: Halt, command: String) -> HaltRecord:
    """A standing halt with the report that raised it."""
    return HaltRecord(halt.node_id.copy(), halt.check.copy(), halt.target.as_str(), _report(halt.report), command.copy())


def _halt_ack(ack: HaltAck) -> HaltRecord:
    """A halt report an operator cleared, or one received while the halt stood: it keeps the report, not the check, so the report's reason
    is the check."""
    var check = String()
    if ack.report and ack.report.value().reason:
        check = ack.report.value().reason.value().as_str()
    return HaltRecord(ack.node_id.copy(), check^, ack.target.as_str(), _report(ack.report), String())


def _failure_ack(ack: FailureAck) -> ProtoFailureAck:
    return ProtoFailureAck(ack.node_id.copy(), Optional[ProtoUpdateResult](update_result(ack.report)))


def _force_record(force: ForceRecord) -> ProtoForce:
    return ProtoForce(force.version.as_str(), force.generation, force.reason.copy())


def service_marks(
    marks: ServiceOps, name: String, group: Optional[GroupName], desired: Optional[Desired]
) -> ServiceMarks:
    """What the operations state marks on one service."""
    var halt = Optional[HaltRecord]()
    if marks.halt:
        ref standing = marks.halt.value()
        halt = Optional[HaltRecord](
            _halt_record(
                standing,
                _force_of(name, group, desired, standing.node_id, standing.check, standing.target.as_str()),
            )
        )
    var acked = List[HaltRecord]()
    for i in range(len(marks.halt_acked)):
        acked.append(_halt_ack(marks.halt_acked[i]))
    var seen = List[HaltRecord]()
    for i in range(len(marks.halt_seen)):
        seen.append(_halt_ack(marks.halt_seen[i]))
    var last_good = Optional[String]()
    if marks.last_good:
        last_good = Optional[String](marks.last_good.value().as_str())
    var bad = List[String]()
    for i in range(len(marks.bad)):
        bad.append(marks.bad[i].as_str())
    var forced = List[String]()
    for i in range(len(marks.bad_by_force)):
        forced.append(marks.bad_by_force[i].as_str())
    var failures = List[ProtoFailureAck]()
    for i in range(len(marks.failure_acked)):
        failures.append(_failure_ack(marks.failure_acked[i]))
    return ServiceMarks(
        halt^,
        acked^,
        seen^,
        marks.halt_generation,
        last_good^,
        bad^,
        forced^,
        failures^,
        marks.force_generation,
    )


def _stage_of(plan: Optional[RolloutPlan], node_id: String) -> Optional[UInt32]:
    """The stage of `plan` that takes the host `node_id`, if the plan counts it."""
    if not plan:
        return Optional[UInt32]()
    ref stages = plan.value().stages
    for i in range(len(stages)):
        for j in range(len(stages[i].members)):
            if stages[i].members[j].node_id == node_id:
                return Optional[UInt32](stages[i].number)
    return Optional[UInt32]()


def _holds_on(ops: OpsState, service: String, node_id: String, role: String) -> List[ProtoHold]:
    """The holds of `ops` on `service` that cover the host `node_id`, whose role is `role`."""
    var out = List[ProtoHold]()
    for i in range(len(ops.holds)):
        if ops.holds[i].service == service and ops.holds[i].scope.covers(node_id, role):
            out.append(hold_proto(ops.holds[i]))
    return out^


def _member_of(members: List[Member], node_id: String) -> Optional[Member]:
    for i in range(len(members)):
        if members[i].node_id == node_id:
            return Optional[Member](members[i].copy())
    return Optional[Member]()




def member_service(service: String, member: Member, ops: OpsState) -> HostService:
    """How `service` sees a host it has no heartbeat of, but does not count for a reason (`member`): excluded, absent, missing or
    unmanaged. Nothing it did not hear is said: no health, version or update, and the gate's reason is unspecified."""
    return HostService(
        service.copy(),
        False,
        False,
        GateReason(GateReason.GATE_REASON_UNSPECIFIED),
        membership(Optional[Membership](member.membership)),
        _holds_on(ops, service, member.node_id, member.role),
        Optional[String](),
        ProtoHealth(ProtoHealth.HEALTH_UNSPECIFIED),
        Optional[ProtoUpdateResult](),
        member.reason.copy(),
        Optional[UInt32](),
        Optional[CurrentOrder](),
    )


def host_service(service: String, host: ServiceHostStatus, one: ServiceStatus, ops: OpsState) -> HostService:
    """How `service`, whose status is `one`, sees a host it heard: the members of `one` are the nodes the service does not count, and a host
    not among them is present; the stage is the one of the service's plan that takes the host."""
    var node_id = host.host.node_id.copy()
    var member = _member_of(one.members, node_id)
    ref beat = host.host.beat
    var shown = Optional[Membership]()
    var excluded = Optional[String]()
    if member:
        shown = Optional[Membership](member.value().membership)
        excluded = member.value().reason.copy()
    var last = Optional[ProtoUpdateResult]()
    if beat.last_update:
        last = Optional[ProtoUpdateResult](update_result(beat.last_update.value()))
    var order = Optional[CurrentOrder]()
    if host.order:
        ref outstanding = host.order.value()
        order = Optional[CurrentOrder](
            CurrentOrder(
                outstanding.order_id.copy(), outstanding.order_try, outstanding.target.as_str(), outstanding.uninstall
            )
        )
    return HostService(
        service.copy(),
        host.host.up,
        host.host.holds_slot,
        gate_reason(why_named(host.hold)),
        membership(shown),
        _holds_on(ops, service, node_id, host.host.role),
        installed_version(beat),
        service_health(host.host.live, beat.health),
        last^,
        excluded^,
        _stage_of(one.plan, node_id),
        order^,
    )


def service_host(service: String, host: ServiceHostStatus, one: ServiceStatus, ops: OpsState) -> ProtoServiceHost:
    """One host as `service` sees it."""
    var view = host_service(service, host, one, ops)
    var excluded = view.excluded_reason.copy()
    return ProtoServiceHost(
        host.host.node_id.copy(),
        host.host.role.copy(),
        host.host.live,
        Optional[HostService](view^),
        Optional[ProtoServiceBeat](service_beat(service, host.host.beat)),
        excluded^,
    )


def unheard_host(service: String, host: UnheardHost, one: ServiceStatus, ops: OpsState) -> ProtoServiceHost:
    """A node `service` places and has no heartbeat of, as the service sees it: where it stands and the gate's reason. Nothing the host
    did not say of the service is said: no beat, version, health or update, it is not up and holds no slot, and it has a stage only when
    the plan counts it."""
    var view = HostService(
        service.copy(),
        False,
        False,
        gate_reason(why_named(host.hold)),
        membership(Optional[Membership](host.membership)),
        _holds_on(ops, service, host.node_id, host.role),
        Optional[String](),
        ProtoHealth(ProtoHealth.HEALTH_UNSPECIFIED),
        Optional[ProtoUpdateResult](),
        host.excluded_reason.copy(),
        _stage_of(one.plan, host.node_id),
        Optional[CurrentOrder](),
    )
    return ProtoServiceHost(
        host.node_id.copy(),
        host.role.copy(),
        host.live,
        Optional[HostService](view^),
        Optional[ProtoServiceBeat](),
        host.excluded_reason.copy(),
    )


def hosts(service: String, one: ServiceStatus, ops: OpsState) -> List[ProtoServiceHost]:
    """The hosts of `service`, whose status is `one`, by node id: each host it heard, and each node it places and has no heartbeat of."""
    var out = List[ProtoServiceHost]()
    for i in range(len(one.hosts)):
        out.append(service_host(service, one.hosts[i], one, ops))
    for i in range(len(one.unheard)):
        out.append(unheard_host(service, one.unheard[i], one, ops))
    for i in range(1, len(out)):
        var j = i
        while j > 0 and out[j].node_id < out[j - 1].node_id:
            var moved = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = moved^
            j -= 1
    return out^


def _service(name: String, group: Optional[GroupName], one: ServiceStatus, ops: OpsState) -> ProtoServiceStatus:
    """One service of the status, with the operations state's marks and the force that stands: those of the package in `group`, for a
    service made for one."""
    var marks = Optional[ServiceOps]()
    if group:
        marks = Optional[ServiceOps](ops.marks_in(group, name))
    else:
        marks = ops.services.get(name)
    var converged = convergence(one.convergence)
    if converged.halt:
        var halt = converged.halt.take()
        halt.force_command = _force_of(name, group, one.desired, halt.node_id, halt.check, halt.target)
        converged.halt = Optional[HaltRecord](halt^)
    if marks and marks.value().force:
        converged.force = Optional[ProtoForce](_force_record(marks.value().force.value()))
    var desired = Optional[DesiredState]()
    if one.desired:
        desired = Optional[DesiredState](desired_state(one.desired.value()))
    var shown = Optional[ServiceMarks]()
    if marks:
        shown = Optional[ServiceMarks](service_marks(marks.value(), name, group, one.desired))
    var host_group = String()
    if group:
        host_group = group.value().as_str()
    return ProtoServiceStatus(
        name.copy(),
        desired^,
        Optional[ProtoConvergence](converged^),
        hosts(name, one, ops),
        count(one.up),
        count(one.slots_held),
        shown^,
        one.plan.copy(),
        host_group^,
    )


def status(s: Status, only: String) -> StatusResponse:
    """The status as `Releases.Status` answers it: every service in name order, or only `only` when it is not empty (none when the
    coordinator manages no such service). A coordinator that holds host groups answers one service for each package of each group, in
    the order of the group's name and then the package's, `host_group` naming the group; `only` names a package then."""
    var services = List[ProtoServiceStatus]()
    if s.groups:
        ref groups = s.groups.value()
        for i in range(len(groups)):
            if only.byte_length() == 0 or groups[i].package == only:
                services.append(_service(groups[i].package, Optional[GroupName](groups[i].group.copy()), groups[i].status, s.ops))
    else:
        for i in range(len(s.per_service)):
            var name = s.per_service.key_at(i)
            if only.byte_length() == 0 or name == only:
                services.append(_service(name, Optional[GroupName](), s.per_service.value_at(i), s.ops))
    var dropped = Dict[String, UInt64]()
    for i in range(len(s.extras_dropped)):
        dropped[s.extras_dropped.key_at(i)] = s.extras_dropped.value_at(i)
    var audit = List[ProtoEntry]()
    for i in range(len(s.ops.audit)):
        audit.append(entry_proto(s.ops.audit[i]))
    return StatusResponse(services^, s.quiet, s.services_dropped, dropped^, audit^)


struct PlanExtras(StatusExtras):
    """The plan and the unheard nodes of each service of the rollout file, filled inside the one read of the fleet."""

    var services: Services
    var wants: SMap[Desired]
    var ops: OpsState

    def __init__(out self, var services: Services, var wants: SMap[Desired], var ops: OpsState):
        self.services = services^
        self.wants = wants^
        self.ops = ops^

    def service(mut self, def_: ServiceDef, fleet: Fleet, now: Int, mut status: ServiceStatus):
        status.plan = plan_in(def_, self.services, self.wants.get(def_.name), self.wants, self.ops, fleet, now)
        status.unheard = unheard_of(def_, self.services, self.wants, self.ops, fleet, now)

    def whole(mut self, fleet: Fleet, now: Int, mut status: Status):
        pass


def group_statuses[
    B: Backend, E: Enrolling
](
    c: Core[B], seams: GroupSeams[E], state: FleetState, ops: OpsState, now: Int
) -> List[GroupStatus]:
    """The status of every pair of a group and a package it lists, by group and package, at `now`: the status of the service made for
    the group, with its plan and the nodes it places and has not heard."""
    var out = List[GroupStatus]()
    var held = seams.held.copy()
    var groups = held.host_groups.groups.copy()
    for i in range(len(groups)):
        var name = GroupName(_checked=groups.key_at(i))
        var listed = groups.value_at(i)
        var services = services_of(name, listed, c.services, ops, List[Leaving]())
        var wants = SMap[Desired]()
        var packages = listed.packages.copy()
        for j in range(len(packages)):
            var wanted = held_group_desired(held, name, packages[j])
            if wanted:
                wants.put(packages[j], desired_of(wanted.value()))
        for j in range(len(packages)):
            var def_ = services.get(packages[j])
            if not def_:
                continue
            var one = service_status(
                c,
                services,
                wants,
                state,
                ops,
                def_.value(),
                held_group_desired(held, name, packages[j]),
                now,
                seams.group_empty(decide_name(name)),
            )
            one.plan = plan_in(def_.value(), services, wants.get(def_.value().name), wants, ops, state.fleet, now)
            one.unheard = unheard_of(def_.value(), services, wants, ops, state.fleet, now)
            out.append(GroupStatus(name.copy(), packages[j].copy(), one^))
    for i in range(1, len(out)):
        var j = i
        while j > 0 and _after(out[j - 1], out[j]):
            var moved = out[j].copy()
            out[j] = out[j - 1].copy()
            out[j - 1] = moved^
            j -= 1
    return out^


def _after(a: GroupStatus, b: GroupStatus) -> Bool:
    """Whether the pair `a` sorts after the pair `b`: by group, then by package."""
    if a.group.as_str() != b.group.as_str():
        return a.group.as_str() > b.group.as_str()
    return a.package > b.package


def status_now[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C]) -> Status:
    """The status of the coordinator now, with the plan and the unheard nodes of each service and, with host groups, each pair of a group."""
    var extras = PlanExtras(
        api.coordinator.core.services.copy(),
        api.coordinator.core.desired_for(api.coordinator.core.services),
        api.coordinator.core.ops.state(),
    )
    var built = status_of(api, extras)
    if api.coordinator.core.in_group_mode():
        var seams = seams_of(api)
        ref c = api.coordinator.core
        c.lock_fleet(seams)
        var state = c._cell[].state.copy()
        c.unlock_fleet()
        built.groups = Optional[List[GroupStatus]](group_statuses(c, seams, state, c.ops.state(), c.now()))
    return built^


def releases_status_call[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], method: String, caller: Caller, message: Span[UInt8, _]) -> GrpcAnswer:
    """`Releases.Status` as `caller`: the encoded status, or the status of a refusal. A method this adapter lacks is UNIMPLEMENTED with no
    message; the caller is judged before the bytes are read."""
    if method != "Status":
        return unimplemented()
    var denied = judge_caller(SVC_RELEASES, caller)
    if denied:
        return denied.take()
    var request = read_message[StatusRequest](message)
    if not request:
        return refused(SVC_RELEASES, ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    return answered(status(status_now(api), request.value().service))
