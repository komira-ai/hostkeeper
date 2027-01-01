# =============================================================================
# agent_service.mojo -- an agent that is itself a service the coordinator manages.
# =============================================================================
#
# The port of `own_agent` and `own_beat` of crates/hostkeeper-coordinator/src/agent_service.rs (docs/design/hostkeeper-design.md,
# section 3.3). An updater whose agent announced `order-v1` and is named after a managed service runs that service as the
# agent: the version it reports as its agent is the version of the service on that host. The listing of `services` in the
# beat does not always have it (a daemon lists what it installed, and the agent is not installed), so the beat is made to
# have it. `runs_itself` of the same file, whether a node's agent is a service, is hostkeeper_decide's (host.mojo).
#
# Differences from the Rust: `own_agent` answers whether the beat names such an agent (the Rust returns a reference to it).
# =============================================================================

from hostkeeper_wire import Health, Heartbeat, ORDER_FEATURE, ServiceBeat

from hostkeeper_decide.services import Services


def own_agent(services: Services, beat: Heartbeat) -> Bool:
    """Whether the heartbeat names an agent that is itself a managed service: the agent announced `order-v1` (a daemon
    without it sends the legacy service's own name as its agent) and is named after a service the coordinator manages."""
    if not beat.agent:
        return False
    var announced = False
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(ORDER_FEATURE):
            announced = True
    if not announced:
        return False
    return Bool(services.get(beat.agent.value().name.as_str()))


def own_beat(services: Services, mut beat: Heartbeat) -> Optional[ServiceBeat]:
    """Makes the beat list the agent's own service at the version of the agent: an entry the beat lists already has its
    version set to the agent's and answers none; one it does not list is answered, as healthy with nothing else to say, for
    the caller to add. A beat that names no such agent is left as it is and answers none."""
    if not own_agent(services, beat):
        return Optional[ServiceBeat]()
    var agent = beat.agent.value().copy()
    if beat.services:
        for i in range(len(beat.services.value())):
            if beat.services.value()[i].name == agent.name.as_str():
                beat.services.value()[i].version = agent.version.copy()
                return Optional[ServiceBeat]()
    return Optional[ServiceBeat](ServiceBeat(agent.name.as_str(), agent.version.copy(), Health.HEALTHY))
