# =============================================================================
# pick_counts.mojo -- how many hosts a release picks an entry for, and what a daemon said of its installers.
# =============================================================================
#
# The port of `counts` and `Coordinator::hear_installers` of crates/hostkeeper-coordinator/src/picks.rs. The pick itself
# (`pick`, `skip`, `unpicked`, `picked`, `order_of`) and the state it reads (`Picks`, `Heard`) are hostkeeper_decide's
# (picks.mojo, picks_state.mojo); `show` of the same file (the host as `Hosts.List` and `Hosts.Get` make it) is a later
# step's, with the gRPC report.
#
# Differences from the Rust: `hear_installers` answers whether the list broke a rule (the caller then notes the dropped
# fact, which counts and logs it), where the Rust calls `note_extras_dropped` itself; the drift each service reported is
# not kept (the decision's `Heard` holds none, and no pick reads one).
# =============================================================================

from hostkeeper_proto.agent import HeartbeatRequest
from hostkeeper_wire import HostId

from hostkeeper_decide.consts import HEARTBEAT_V2, TARGET_FEATURE
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet, id_of
from hostkeeper_decide.ordered import SMap, SSet
from hostkeeper_decide.picks import Pick, pick
from hostkeeper_decide.picks_state import Heard
from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.converge_types import PickCounts


def pick_counts(def_: ServiceDef, desired: Desired, fleet: Fleet) -> Optional[PickCounts]:
    """How many hosts of `def_` the release of `desired`'s version picks an entry for, and picks none for by why; none when
    the version has no release kept, which the status leaves out as it always has. The hosts are those the decision asks
    of: assigned the service, not excluded from it, not held, and with a word of the service or a daemon that lists every
    service it runs."""
    var service = def_.name.copy()
    if not fleet.picks.release(service, desired.version):
        return Optional[PickCounts]()
    var ids = SSet()
    var nodes = fleet.node_ids()
    for i in range(len(nodes)):
        _ = ids.add(nodes[i].as_str())
    var heard = fleet.hosts_of(service)
    for i in range(len(heard)):
        _ = ids.add(heard[i].id.as_str())
    var counts = PickCounts()
    for i in range(len(ids)):
        var id = id_of(ids.key_at(i))
        var asked = (
            fleet.is_assigned(def_, id)
            and not fleet.is_excluded(service, id)
            and not fleet.is_held(service, id)
            and (Bool(fleet.get_in(service, id)) or fleet.announced(id, String(HEARTBEAT_V2)))
        )
        if not asked:
            continue
        var kind = pick(fleet, service, desired.version, id).kind
        if kind == Pick.ENTRY:
            counts.picked += 1
        elif kind == Pick.NO_TARGET:
            counts.no_target += 1
        elif kind == Pick.NO_BUILD_FOR_HOST:
            counts.no_build_for_host += 1
        elif kind == Pick.INSTALLER_DROPPED:
            counts.installer_dropped += 1
            counts.dropped.append(id.as_str())
    return Optional[PickCounts](counts^)


def hear_installers(mut fleet: Fleet, id: HostId, request: HeartbeatRequest) -> Bool:
    """Notes the installers a heartbeat over gRPC from `id` said, when its daemon announced `target-v1`: what the picks of
    this heartbeat and the next ones read, until another heartbeat over gRPC says others. Answers whether the list broke a
    rule (the list read before it is kept, and the caller notes a dropped fact); a daemon that did not announce the
    feature says nothing, and nothing is dropped."""
    var announced = False
    for i in range(len(request.features)):
        if request.features[i] == String(TARGET_FEATURE):
            announced = True
    if not announced:
        return False
    var running = SMap[String]()
    for i in range(len(request.services)):
        if request.services[i].installer:
            running.put(request.services[i].name, request.services[i].installer.value())
    var heard = Heard.of(request.installers.copy(), running^)
    if not heard:
        return True
    fleet.picks.hear(id.as_str(), heard.take())
    return False
