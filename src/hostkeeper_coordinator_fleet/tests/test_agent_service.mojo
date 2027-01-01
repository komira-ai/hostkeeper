# =============================================================================
# test_agent_service.mojo -- an agent that is itself a service the coordinator manages.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/agent_service_tests.rs: only_an_order_v1_agent_named_after_a_managed_service_runs_it
# (without its last assertions, on `runs_itself` of a node, which hostkeeper_decide ports and tests with the node).
#
# The rest of agent_service_tests.rs, the tests that ask a coordinator rig for a heartbeat answer or the convergence of a
# service whose agent is the service, is ported in test_agent_service_rig.mojo.
# an_order_of_the_other_kind_to_the_same_version_takes_the_next_try is ported on the pure fleet, under another name, by
# hostkeeper_decide (test_an_order_given_again_is_past_the_try_it_replaces in test_fleet_model.mojo, its test of the tries of an
# uninstall).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Agent, AgentName, Health, Heartbeat, ORDER_FEATURE, ServiceBeat

from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import beat, version

from hostkeeper_coordinator_fleet.agent_service import own_agent, own_beat
from hostkeeper_coordinator_fleet.testing_forces import force_services


def _daemon(running: String, listed: Optional[ServiceBeat]) raises -> Heartbeat:
    """A heartbeat of a daemon named `web` that announced `order-v1` and runs its agent at `running`, listing `listed`."""
    var out = beat(running)
    out.agent = Optional[Agent](Agent(AgentName.parse("web").value().copy(), version(running)))
    out.agent_features.append(String(ORDER_FEATURE))
    var services = List[ServiceBeat]()
    if listed:
        services.append(listed.value().copy())
    out.services = Optional[List[ServiceBeat]](services^)
    return out^


# Proves: only an agent that announced `order-v1` and is named after a managed service runs it: a heartbeat with no agent, one
# of an agent that did not announce the feature, and one of an agent no service is named for are left as they were and answer
# none; an agent that lists no entry of its service is answered one at its version, healthy; one that lists it has the
# version of the entry set to the agent's.
# Catches: a host taken for its agent's service when the agent is not that service.
def test_only_an_order_v1_agent_named_after_a_managed_service_runs_it() raises:
    """Only an order-v1 agent named after a managed service runs it."""
    var defined = force_services()
    var listed = ServiceBeat("web", version("0.2.0"), Health.HEALTHY)

    var no_agent = _daemon("0.1.83", Optional[ServiceBeat](listed.copy()))
    no_agent.agent = Optional[Agent]()
    var no_order = _daemon("0.1.83", Optional[ServiceBeat](listed.copy()))
    no_order.agent_features = List[String]()
    var unmanaged = _daemon("0.1.83", Optional[ServiceBeat](listed.copy()))
    unmanaged.agent = Optional[Agent](Agent(AgentName.parse("updater").value().copy(), version("0.1.83")))
    var refused = List[Heartbeat]()
    refused.append(no_agent^)
    refused.append(no_order^)
    refused.append(unmanaged^)
    for i in range(len(refused)):
        var before = refused[i].copy()
        assert_false(own_agent(defined, refused[i]))
        assert_false(Bool(own_beat(defined, refused[i])))
        assert_true(refused[i] == before)

    var empty = _daemon("0.1.83", Optional[ServiceBeat]())
    assert_true(own_agent(defined, empty))
    var own = own_beat(defined, empty).value().copy()
    assert_equal(own.name, "web")
    assert_equal(own.version.as_str(), "0.1.83")
    assert_true(own.health == Health.HEALTHY)
    assert_equal(len(empty.services.value()), 0)

    var with_entry = _daemon("0.1.83", Optional[ServiceBeat](listed.copy()))
    assert_false(Bool(own_beat(defined, with_entry)))
    assert_equal(with_entry.services.value()[0].version.as_str(), "0.1.83")

    var other_entry = _daemon("0.1.83", Optional[ServiceBeat](ServiceBeat("db", version("1.0"), Health.HEALTHY)))
    assert_true(Bool(own_beat(defined, other_entry)))
    assert_equal(other_entry.services.value()[0].version.as_str(), "1.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
