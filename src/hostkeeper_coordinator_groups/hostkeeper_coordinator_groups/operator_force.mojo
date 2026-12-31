# =============================================================================
# operator_force.mojo -- `Releases.Force`: the operator's fix of a service on the hosts it names, for a coordinator that holds
# host groups or none.
# =============================================================================
#
# The port of `Coordinator::force` of crates/hostkeeper-coordinator/src/force.rs: a coordinator that holds a host group forces by
# group (`force_in_groups` of the fleet package, over the groups `reach_of` reads); one that holds none forces the service of the
# rollout file (`force` of the fleet package). The fleet's lock is held to the end of the call, so no heartbeat decides or rolls
# back between the plan and the writes, as for CI's set. What each refuses, orders and writes is in the two modules named.
#
# Differences from the Rust: the call is a free function over the `Coordinator`, taking the seams the fleet's lock reads.
# =============================================================================

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import ForceRequest, ForceResponse, SkippedHost

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.force_call import force as force_service
from hostkeeper_coordinator_fleet.force_targets import ForceRefused
from hostkeeper_coordinator_fleet.group_force import force_in_groups
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_reach import reach_of


def force[
    B: Backend, S: Seams
](c: Coordinator[B], mut seams: S, caller: Caller, request: ForceRequest) raises ForceRefused -> ForceResponse:
    """`Releases.Force`: forces `request.service` to `request.version` on the targeted hosts, for the operator `caller`. Raises
    the refusal as `ForceRefused`: a refused force changes nothing."""
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var made = ForceResponse(List[ProtoEntry](), List[String](), 0, List[SkippedHost]())
    var failure = Optional[ForceRefused]()
    try:
        if c.core.in_group_mode():
            made = force_in_groups(caller, c.core.ops, c.core.desired, reach_of(c), state, request, c.core.now())
        else:
            made = force_service(caller, c.core.ops, c.core.desired, c.core.services, state, request, c.core.now())
    except why:
        failure = Optional[ForceRefused](why^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return made^
