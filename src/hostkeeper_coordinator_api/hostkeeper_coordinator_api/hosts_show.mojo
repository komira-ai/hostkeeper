# =============================================================================
# hosts_show.mojo -- `Hosts.List` and `Hosts.Get`: each host as the operator API shows it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/hosts.rs (`list_hosts`, `get_host`, `show_groups`), `report::host` of grpc/report.rs, and of
# running.rs `show_running`, `services_of`, `unheard`, `page_hosts` and `enrolled_ids`; of picks.rs `show`; and of operator_keys.rs
# `show_operator_keys`. `list_hosts` and `get_host` read the request, build one status and one copy of the fleet's state, and answer
# the page or the host; the caller is judged by `hosts_call` (operator_hosts.mojo) before they run.
#
# A page is over the hosts the fleet heard and the hosts enrolled and not denied, by node id, after the node id the page token names, at
# most `limit` (`MAX_HOSTS_PAGE` for 0 or above it). A host heard is built from the status; a host enrolled and not heard is the one its
# enrollment names (`unheard`); a host neither heard nor enrolled any more (denied after the ids were read) is left out.
#
# Differences from the Rust: `unheard` also names the host group the enrollment records; the shows of the facilities the Mojo coordinator does not hold yet are left out and listed here: the remote
# login probe, full disk access, the serial console report, maintenance, the counted-due and xcode-due counts (step H12), and the drift of an installer (the picks hold no
# drift). The enrollment's own record of what a host ran (`EnrolledHost.running`) is not in the Mojo `EnrolledHost`, so an unheard host lists
# no running service and a heard host takes its running services from the record the fleet kept alone.
# =============================================================================

from hostkeeper_proto.agent import AgentInfo, FullDiskAccess, HeartbeatRequest
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import TrustedRootReason
from hostkeeper_proto.agent import UpdateResult as ProtoUpdateResult
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.hosts_orders import CurrentOrder
from hostkeeper_proto.operator import Exclusion, GateReason, GetHostRequest, GetHostResponse, HostsRefusal
from hostkeeper_proto.operator import HoldMark as ProtoHold, Host, HostService, ListHostsRequest, ListHostsResponse, RunningService
from hostkeeper_proto.operator import Membership as ProtoMembership
from hostkeeper_proto.repositories import HostRepositories
from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.consts import OPERATOR_KEYS_FEATURE, PREREQUISITES_FEATURE, SSH_FEATURE
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.running import HostRunning
from hostkeeper_coordinator_groups.hosts import MAX_HOSTS_PAGE
from hostkeeper_coordinator_groups.inventory_calls import show_inventory
from hostkeeper_coordinator_groups.inventory_match import RecordIndex
from hostkeeper_coordinator_groups.repository_push import show_repositories
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.picks import skip
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.services import Services
from hostkeeper_decide.decide_types import Skip

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.grpc_status import GrpcAnswer
from hostkeeper_coordinator_api.operator_support import answered, read_message, refused, seams_of
from hostkeeper_coordinator_api.refusals import SVC_HOSTS
from hostkeeper_coordinator_api.report_host import platform_of, service_beat, update_result
from hostkeeper_coordinator_api.report_status import heard_unix, host_service, member_service, status_now
from hostkeeper_coordinator_api.status_types import ServiceStatus, Status

comptime UNGROUPED_ROLE: StaticString = "ungrouped"
"""The placeholder role of a host approved in no group."""


def _blank_host(var node_id: String, var role: String) -> Host:
    """A host with only its node id and role: every other fact is empty."""
    return Host(
        node_id^,
        role^,
        False,
        0,
        Optional[HeartbeatRequest](),
        Dict[String, String](),
        List[Exclusion](),
        List[HostService](),
        String(),
        List[String](),
        String(),
        String(),
        0,
        Optional[UInt64](),
        Optional[String](),
        0,
        Optional[UInt64](),
        Optional[UInt64](),
        Optional[UInt64](),
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED),
        List[String](),
        List[RunningService](),
        Optional[UInt64](),
        Optional[HostRepositories](),
        String(),
        None,
        Optional[UInt64](),
        False,
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED),
    )


def _heartbeat_of(var platform: ProtoPlatform, var agent: Optional[AgentInfo], var features: List[String], var beats: List[ProtoServiceBeat]) -> HeartbeatRequest:
    """The heartbeat of a host put back together: its platform, daemon, features and one entry per service."""
    return HeartbeatRequest(
        platform^,
        agent^,
        features^,
        beats^,
        Optional[UInt64](),
        Optional[UInt64](),
        Optional[String](),
        Optional[UInt64](),
        TrustedRootReason(TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED),
        List[String](),
        None,
        Optional[UInt64](),
        None,
        None,
        None,
        None,
        None,
        None,
        FullDiskAccess(FullDiskAccess.FULL_DISK_ACCESS_UNSPECIFIED),
        None,
        None,
    )


def unheard(enrolled: EnrolledHost) -> Host:
    """The host `enrolled` is, as `Hosts.List` shows a host the coordinator has not heard from since it started: not live, with its role as
    its role and its host group as its enrollment records them."""
    var out = _blank_host(enrolled.node_id.copy(), enrolled.role.copy())
    out.host_group = enrolled.host_group.copy()
    return out^


def services_of(running: HostRunning, kept: Optional[HostRunning]) -> List[RunningService]:
    """`running` as the message, a service whose installer is empty taking the one `kept` holds for it, when it holds one."""
    var out = List[RunningService]()
    for i in range(len(running.services)):
        ref one = running.services[i]
        var installer = one.installer.copy()
        if kept and installer.byte_length() == 0:
            for j in range(len(kept.value().services)):
                if kept.value().services[j].service == one.service:
                    installer = kept.value().services[j].installer.copy()
        out.append(RunningService(one.service.copy(), one.version.copy(), installer^))
    return out^


def _sorted_names(names: List[String]) -> List[Int]:
    """The indices of `names` in name order, equal names in their order."""
    var order = List[Int]()
    for i in range(len(names)):
        order.append(i)
    for i in range(1, len(order)):
        var j = i
        while j > 0 and names[order[j]] < names[order[j - 1]]:
            var moved = order[j]
            order[j] = order[j - 1]
            order[j - 1] = moved
            j -= 1
    return order^


def host_of(id: HostId, node: Node, status: Status, state: FleetState, now: Int, unix_now: UInt64) -> Host:
    """The host `id` of the node `node` as `Hosts.List` and `Hosts.Get` answer it, from `status` at `now`, when the ops store's wall clock
    reads `unix_now`. Its services are every service of the status that heard it or does not count it (in name order); its last heartbeat
    is put back together from what the coordinator keeps: the platform of the first service that heard it, its agent and features, and one
    entry per service that heard it."""
    var node_id = id.as_str()
    var services = List[HostService]()
    var service_names = List[String]()
    var beats = List[ProtoServiceBeat]()
    var beat_names = List[String]()
    var platform = Optional[ProtoPlatform]()
    var shown = SSet()
    var names = List[String]()
    var ones = List[ServiceStatus]()
    if status.groups:
        ref groups = status.groups.value()
        for i in range(len(groups)):
            names.append(groups[i].package.copy())
            ones.append(groups[i].status.copy())
    for i in range(len(status.per_service)):
        names.append(status.per_service.key_at(i))
        ones.append(status.per_service.value_at(i))
    for i in range(len(names)):
        if shown.contains(names[i]):
            continue
        ref one = ones[i]
        var found = False
        for j in range(len(one.hosts)):
            if one.hosts[j].host.node_id == node_id:
                services.append(host_service(names[i], one.hosts[j], one, status.ops))
                service_names.append(names[i].copy())
                beats.append(service_beat(names[i], one.hosts[j].host.beat))
                beat_names.append(names[i].copy())
                if not platform:
                    platform = Optional[ProtoPlatform](platform_of(one.hosts[j].host.beat.platform))
                _ = shown.add(names[i])
                found = True
                break
        if found:
            continue
        for j in range(len(one.members)):
            if one.members[j].node_id == node_id:
                services.append(member_service(names[i], one.members[j], status.ops))
                service_names.append(names[i].copy())
                _ = shown.add(names[i])
                break
    var sorted_services = List[HostService]()
    var order = _sorted_names(service_names)
    for i in range(len(order)):
        sorted_services.append(services[order[i]].copy())
    var sorted_beats = List[ProtoServiceBeat]()
    order = _sorted_names(beat_names)
    for i in range(len(order)):
        sorted_beats.append(beats[order[i]].copy())
    var agent = Optional[AgentInfo]()
    if node.agent:
        agent = Optional[AgentInfo](AgentInfo(node.agent.value().name.as_str(), node.agent.value().version.as_str()))
    var labels = Dict[String, String]()
    var marked = status.ops.hosts.get(node_id)
    if marked:
        var keys = marked.value().labels.keys()
        for i in range(len(keys)):
            labels[keys[i]] = marked.value().labels.get(keys[i]).value()
    var exclusions = List[Exclusion]()
    for i in range(len(status.ops.excluded)):
        if status.ops.excluded[i].node_id == node_id:
            exclusions.append(Exclusion(status.ops.excluded[i].service.copy(), status.ops.excluded[i].reason.copy()))
    var out = _blank_host(node_id.copy(), node.role.copy())
    out.live = node.is_live(now)
    out.last_heartbeat_unix = heard_unix(node.seen, now, unix_now)
    var said = ProtoPlatform(ProtoPlatform.PLATFORM_UNSPECIFIED)
    if platform:
        said = platform.value()
    out.heartbeat = Optional[HeartbeatRequest](_heartbeat_of(said^, agent^, node.features.copy(), sorted_beats^))
    out.labels = labels^
    out.exclusions = exclusions^
    out.services = sorted_services^
    var cert = state.certs.get(node_id)
    if cert:
        out.cert_not_after_unix = cert.value().cert_not_after_unix
        out.last_renew_error = cert.value().last_renew_error.copy()
        out.clock_skew_beats = cert.value().skewed_beats
        out.trusted_root_age_secs = cert.value().trusted_root.age_secs
        out.trusted_root_reason = cert.value().trusted_root.reason.copy()
    return out^


def _blank_view(service: String, gate: GateReason) -> HostService:
    """A view of `service` that says only the gate's reason."""
    return HostService(
        service.copy(),
        False,
        False,
        gate,
        ProtoMembership(ProtoMembership.MEMBERSHIP_UNSPECIFIED),
        List[ProtoHold](),
        Optional[String](),
        ProtoHealth(ProtoHealth.HEALTH_UNSPECIFIED),
        Optional[ProtoUpdateResult](),
        Optional[String](),
        Optional[UInt32](),
        Optional[CurrentOrder](),
    )


def show_picks(fleet: Fleet, id: HostId, mut host: Host, services: Services, desired: SMap[Desired]):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` made it for the host `id`, with what the fleet keeps of its installers: the list its
    daemon last said over gRPC, in `installers` and in the heartbeat put back together, and the installer of each service it named one for. A
    service the host does not list, whose desired version was set with targets that pick the host no entry, is added with that gate reason
    (`no_target`, `no_build_for_host`), so the host shows why it is not ordered beside the installers it lists."""
    var listed = fleet.picks.listed(id.as_str())
    var found = List[String]()
    if listed:
        found = listed.value().copy()
    if host.heartbeat:
        var beat = host.heartbeat.take()
        beat.installers = found.copy()
        for i in range(len(beat.services)):
            beat.services[i].installer = fleet.picks.running(id.as_str(), beat.services[i].name)
        host.heartbeat = Optional[HeartbeatRequest](beat^)
    host.installers = found^
    var defs = services.defs()
    for i in range(len(defs)):
        ref name = defs[i].name
        var want = desired.get(name)
        if not want or not fleet.is_assigned(defs[i], id) or fleet.is_excluded(name, id):
            continue
        var present = False
        for j in range(len(host.services)):
            if host.services[j].service == name:
                present = True
        if present:
            continue
        var why = skip(fleet, name, want.value().version, id)
        if not why:
            continue
        if why.value() == Skip.NO_TARGET:
            host.services.append(_blank_view(name, GateReason(GateReason.GATE_REASON_NO_TARGET)))
        elif why.value() == Skip.NO_BUILD_FOR_HOST:
            host.services.append(_blank_view(name, GateReason(GateReason.GATE_REASON_NO_BUILD_FOR_HOST)))
    var names = List[String]()
    for i in range(len(host.services)):
        names.append(host.services[i].service.copy())
    var order = _sorted_names(names)
    var sorted_services = List[HostService]()
    for i in range(len(order)):
        sorted_services.append(host.services[order[i]].copy())
    host.services = sorted_services^


def _show_operator_keys[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], fleet: Fleet, id: HostId, mut host: Host):
    """Fills in the report of the operator keys the host's daemon last gave, when it announced the feature."""
    if not fleet.announced(id, String(OPERATOR_KEYS_FEATURE)):
        return
    var report = api.keys.report_of(id)
    if not report or not host.heartbeat:
        return
    var beat = host.heartbeat.take()
    beat.operator_keys = report^
    host.heartbeat = Optional[HeartbeatRequest](beat^)


def _show_ssh_report[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], fleet: Fleet, id: HostId, mut host: Host):
    """Fills in the last SSH report of the host's daemon, in its heartbeat, when the daemon announced the feature."""
    if not fleet.announced(id, String(SSH_FEATURE)):
        return
    var report = api.ssh_reports.report_of(id)
    if not report or not host.heartbeat:
        return
    var beat = host.heartbeat.take()
    beat.ssh = report^
    host.heartbeat = Optional[HeartbeatRequest](beat^)


def _show_prerequisites[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], fleet: Fleet, id: HostId, mut host: Host):
    """Fills in the last host prerequisites report of the host's daemon, when it announced the feature."""
    if not fleet.announced(id, String(PREREQUISITES_FEATURE)):
        return
    var report = api.prerequisites.report_of(id)
    if not report or not host.heartbeat:
        return
    var beat = host.heartbeat.take()
    beat.prerequisites = report^
    host.heartbeat = Optional[HeartbeatRequest](beat^)


def show_running(mut host: Host, id: HostId, running: Optional[HostRunning], at: Int, now: Int, unix_now: UInt64):
    """Fills in `host`, a host heard since the coordinator started, with what it runs: the record kept from its heartbeats, at the time of the
    heartbeat it was taken from (in Unix seconds when the coordinator's clock reads `now` and the wall clock `unix_now`)."""
    if running:
        host.running = services_of(running.value(), Optional[HostRunning]())
        host.running_unix = Optional[UInt64](heard_unix(at, now, unix_now))


def show_groups(in_group_mode: Bool, mut host: Host, enrolled: Optional[EnrolledHost]):
    """Names the host group of `host` as the enrollment records it, in `host_group` and, for readers that predate groups, in `role`; a
    host in none is left as it is, but for the placeholder role of one approved in none, which is shown as none. Nothing, in a coordinator
    that holds no group."""
    if not in_group_mode:
        return
    if enrolled and enrolled.value().host_group.byte_length() > 0:
        host.role = enrolled.value().host_group.copy()
        host.host_group = enrolled.value().host_group.copy()
    elif host.role == String(UNGROUPED_ROLE):
        host.role = String()


def _parse_id(text: String) -> Optional[HostId]:
    try:
        return Optional[HostId](HostId.parse(text))
    except:
        return Optional[HostId]()


def _enrolled_ids[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C]) raises EnrolledError -> List[String]:
    """The host ids of the hosts enrolled and not denied, by id; none without enrollment."""
    var out = List[String]()
    var hosts = api.enrolled.enrolled_hosts()
    for i in range(len(hosts)):
        if _parse_id(hosts[i].node_id):
            out.append(hosts[i].node_id.copy())
    return out^


def _insert_sorted(mut ids: List[String], id: String):
    """Puts `id` into the sorted `ids`, once."""
    var at = len(ids)
    for i in range(len(ids)):
        if ids[i] == id:
            return
        if ids[i] > id:
            at = i
            break
    ids.insert(at, id.copy())


def _hosts_refusal(number: Int) -> GrpcAnswer:
    return refused(SVC_HOSTS, number)


def _heard_host[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](
    mut api: Api[B, E, K, S, C],
    id: HostId,
    status: Status,
    state: FleetState,
    now: Int,
    unix_now: UInt64,
) -> Optional[Host]:
    """The host `id` as the fleet heard it, with the shows of its installers, repositories and operator keys; none when it was not heard."""
    var node = state.fleet.node(id)
    if not node:
        return Optional[Host]()
    var host = host_of(id, node.value(), status, state, now, unix_now)
    show_picks(state.fleet, id, host, api.coordinator.core.services, status.services)
    var seams = seams_of(api)
    show_repositories(api.coordinator, seams, state.fleet, id, host)
    _show_operator_keys(api, state.fleet, id, host)
    _show_ssh_report(api, state.fleet, id, host)
    _show_prerequisites(api, state.fleet, id, host)
    return Optional[Host](host^)


def list_hosts[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.List`: the hosts heard from since the coordinator started and the hosts enrolled and not denied that were not, by node id, after
    the node id the page token names, at most `limit` (`MAX_HOSTS_PAGE` for 0 or above it), and the token of the next page (the last node id of
    this one; empty on the last page). Changes nothing."""
    var request = read_message[ListHostsRequest](message)
    if not request:
        return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    var after = Optional[String]()
    if request.value().page_token.byte_length() > 0:
        if not _parse_id(request.value().page_token):
            return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
        after = Optional[String](request.value().page_token.copy())
    var size = MAX_HOSTS_PAGE
    if request.value().limit > 0 and Int(request.value().limit) < MAX_HOSTS_PAGE:
        size = Int(request.value().limit)
    var enrolled_ids = List[String]()
    try:
        enrolled_ids = _enrolled_ids(api)
    except:
        return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    var now = api.coordinator.core.now()
    var unix_now = api.coordinator.core.ops.unix_now()
    var state = api.coordinator.core.fleet_state()
    var status = status_now(api)
    var ids = List[String]()
    var nodes = state.fleet.nodes()
    for i in range(len(nodes)):
        var text = nodes[i].id.as_str()
        if not after or text > after.value():
            _insert_sorted(ids, text)
    for i in range(len(enrolled_ids)):
        if not after or enrolled_ids[i] > after.value():
            _insert_sorted(ids, enrolled_ids[i])
    var more = len(ids) > size
    var page = List[String]()
    for i in range(min(size, len(ids))):
        page.append(ids[i].copy())
    var next_page_token = String()
    if more and len(page) > 0:
        next_page_token = page[len(page) - 1].copy()
    var hosts = List[Host]()
    var kept = List[Optional[EnrolledHost]]()
    for i in range(len(page)):
        var id = _parse_id(page[i])
        if not id:
            continue
        var heard = _heard_host(api, id.value(), status, state, now, unix_now)
        var enrolled = Optional[EnrolledHost]()
        try:
            enrolled = api.enrolled.enrolled_host(page[i])
        except:
            return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
        if heard:
            var host = heard.take()
            var record = api.coordinator.core.running.of(id.value())
            if record:
                show_running(host, id.value(), Optional[HostRunning](record.value().running.copy()), record.value().at, now, unix_now)
            hosts.append(host^)
        elif enrolled:
            hosts.append(unheard(enrolled.value()))
        else:
            continue
        kept.append(enrolled^)
    var index = RecordIndex(api.coordinator.core.ops.state().inventory)
    for i in range(len(hosts)):
        show_inventory(hosts[i], kept[i].copy(), index)
        show_groups(status_in_groups(api), hosts[i], kept[i].copy())
    return answered(ListHostsResponse(hosts^, next_page_token^))


def status_in_groups[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](api: Api[B, E, K, S, C]) -> Bool:
    """Whether the coordinator holds a host group."""
    return api.coordinator.core.in_group_mode()


def get_host[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], message: Span[UInt8, _]) -> GrpcAnswer:
    """`Hosts.Get`: the host `node_id`, as `Hosts.List` answers it, with the verdict of a `clear_record` the host reported. Changes nothing."""
    var request = read_message[GetHostRequest](message)
    if not request:
        return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    var id = _parse_id(request.value().node_id)
    if not id:
        return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    var now = api.coordinator.core.now()
    var unix_now = api.coordinator.core.ops.unix_now()
    var state = api.coordinator.core.fleet_state()
    var status = status_now(api)
    var heard = _heard_host(api, id.value(), status, state, now, unix_now)
    if not heard:
        return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    var host = heard.take()
    for i in range(len(host.services)):
        var cleared = state.clear_records.shown(id.value(), host.services[i].service)
        if cleared:
            host.services[i].last_update = Optional[ProtoUpdateResult](update_result(cleared.value()))
    var enrolled = Optional[EnrolledHost]()
    try:
        enrolled = api.enrolled.enrolled_host(host.node_id)
    except:
        return _hosts_refusal(HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    var record = api.coordinator.core.running.of(id.value())
    if record:
        show_running(host, id.value(), Optional[HostRunning](record.value().running.copy()), record.value().at, now, unix_now)
    show_inventory(host, enrolled.copy(), RecordIndex(api.coordinator.core.ops.state().inventory))
    show_groups(status_in_groups(api), host, enrolled^)
    return answered(GetHostResponse(Optional[Host](host^)))
