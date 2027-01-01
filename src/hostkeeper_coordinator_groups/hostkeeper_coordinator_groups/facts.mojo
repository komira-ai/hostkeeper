# =============================================================================
# facts.mojo -- the facts a heartbeat over gRPC is answered with: the host's id, its host group and its labels.
# =============================================================================
#
# Ports `Coordinator::host_facts` and `Coordinator::approved_group` of crates/hostkeeper-coordinator/src/facts.rs
# (docs/design/hostgroups.md, sections 6.4 and 9). A daemon that announces `facts-v1` reports, in `facts_generation`, the
# generation of the facts it last wrote; the coordinator sends the facts, whole, when its generation of the host is not that one.
# A daemon that does not announce the feature, one that beats over the JSON route and a coordinator that does not advertise the
# feature send and read nothing.
#
# The generation of a host's facts and the audit actions that raise it are the store's (the generations of the operations store);
# the generation a daemon reported and the test of whether it asked are the fleet's (facts_state.mojo). The group the facts name
# is the one the host's record holds, and, for a host the record places in none, the role it was approved for: the name the
# migration gives its group.
#
# Differences from the Rust: the enrollment store is the `EnrolledHosts` call parameter (a host the store holds no record of is
# `None`, a store that cannot be read raises `EnrolledError`); the fleet's lock is taken with the seams' marks refresh the lock
# takes in the Rust fleet too.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.agent import HeartbeatRequest, HostFacts
from hostkeeper_wire import Identity

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.facts_state import facts_asked
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.seams import EnrolledHosts

comptime UNGROUPED_ROLE = "ungrouped"
"""The role a host approved in no group holds (the enrollment's `UNGROUPED_ROLE`): it is in no group."""


def approved_group[E: EnrolledHosts](enrolled: E, who: Identity) -> Optional[String]:
    """The group the enrollment record of the host `who` holds (which picks its facts, its operator keys and its host
    prerequisites); else the role it holds (none for the placeholder role); `who`'s own role when the coordinator has no
    enrollment or the store holds no record of the host (a certificate of the farm's CA). None when the store cannot be read: the
    next beat tries again."""
    var own = Optional[String](who.role.as_str())
    try:
        var held = enrolled.enrolled_host(who.host_id.as_str())
        if not held:
            return own^
        if held.value().host_group != "":
            return Optional[String](held.value().host_group.copy())
        if held.value().role == String(UNGROUPED_ROLE):
            return Optional[String](String())
        return Optional[String](held.value().role.copy())
    except why:
        warn[
            "the host's group cannot be read; its facts, operator keys and host prerequisites wait for the next heartbeat",
            "hostkeeper_coordinator_groups.facts",
        ](Field("host", ArgStr(who.host_id.as_str())), Field("why", ArgStr(String(why))))
        return Optional[String]()


def host_facts[B: Backend, S: Seams, E: EnrolledHosts](
    c: Coordinator[B], mut seams: S, enrolled: E, who: Identity, request: HeartbeatRequest
) -> Optional[HostFacts]:
    """The facts the answer to a heartbeat over gRPC from `who` carries, if it carries them: when the daemon announced `facts-v1`,
    this coordinator advertises it, and the generation the daemon reported is not the current one."""
    if not facts_asked(request, c.core.features):
        return Optional[HostFacts]()
    var host = who.host_id.as_str()
    var reported = request.facts_generation
    if reported and reported.value() == c.core.ops.facts_generation(host):
        return Optional[HostFacts]()
    # Under the fleet's lock, which a move holds from the write of the host's group to the end of its commit.
    c.core.lock_fleet(seams)
    # First: the generation is read before the content, so a beat never pairs a raised generation with the content before it.
    var generation = c.core.ops.facts_generation(host)
    var group = approved_group(enrolled, who)
    if not group:
        c.core.unlock_fleet()
        return Optional[HostFacts]()
    var labels = Dict[String, String]()
    var held = c.core.ops.state().hosts.get(host)
    if held:
        for i in range(len(held.value().labels)):
            labels[held.value().labels.key_at(i)] = held.value().labels.value_at(i)
    c.core.unlock_fleet()
    return Optional[HostFacts](HostFacts(generation, host^, group.take(), labels^))
