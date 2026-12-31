# =============================================================================
# test_facts_state.mojo -- the generation of the facts each host reported.
# =============================================================================
#
# New behaviour tests of `Reported`, `facts_asked` and `hear_facts` of crates/hostkeeper-coordinator/src/facts.rs. The Rust tests
# of facts_tests.rs run a coordinator over an enrollment store (a move waits for the report, the facts a heartbeat's answer
# carries); a later unit ports them with the coordinator's `Core`. The fleet state's part is asserted here: a host that announced
# the feature and has not reported the generation is awaited, and a host that did not announce it is not.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat

from hostkeeper_decide.testing import id

from hostkeeper_coordinator_fleet.consts import FACTS_FEATURE
from hostkeeper_coordinator_fleet.facts_state import Reported, facts_asked, hear_facts
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing import heartbeat_request


def _features(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return out^


# Proves: a host is awaited while it announced the feature and reported no generation or another than the current one; once it
# reports the current generation it is not; a host that did not announce the feature, or never beat, is never awaited; a host
# that stops announcing it is forgotten.
# Catches: a move held for a host that cannot report, and one that goes on before the host reports its generation.
def test_a_host_is_awaited_until_it_reports_the_generation_its_move_raised() raises:
    """A host is awaited until it reports the generation its move raised."""
    var reported = Reported()
    assert_false(reported.awaits(id("d1"), 3))
    reported.hear(id("d1"), True, Optional[UInt64]())
    assert_true(reported.awaits(id("d1"), 3))
    reported.hear(id("d1"), True, Optional[UInt64](2))
    assert_true(reported.awaits(id("d1"), 3))
    reported.hear(id("d1"), True, Optional[UInt64](3))
    assert_false(reported.awaits(id("d1"), 3))
    reported.hear(id("d1"), True, Optional[UInt64](2))
    reported.hear(id("d1"), False, Optional[UInt64](2))
    assert_false(reported.awaits(id("d1"), 3))
    reported.hear(id("d2"), False, Optional[UInt64]())
    assert_false(reported.awaits(id("d2"), 3))


# Proves: a heartbeat asks for the facts only when the daemon announces `facts-v1` and the coordinator advertises it.
# Catches: a feature read from the one side alone.
def test_the_facts_are_asked_only_when_both_sides_have_the_feature() raises:
    """The facts are asked only when both sides have the feature."""
    var both = heartbeat_request(_features(String(FACTS_FEATURE)), List[String](), List[ProtoServiceBeat](), Optional[UInt64](4))
    assert_true(facts_asked(both, _features(String(FACTS_FEATURE), "other-v1")))
    assert_false(facts_asked(both, _features("other-v1")))
    assert_false(facts_asked(both, List[String]()))
    var none = heartbeat_request(_features("other-v1"), List[String](), List[ProtoServiceBeat](), Optional[UInt64](4))
    assert_false(facts_asked(none, _features(String(FACTS_FEATURE))))


# Proves: hearing a heartbeat notes the generation it reported when the feature is on both sides, and forgets the host
# otherwise; the fleet state's `facts` is the one heard.
# Catches: a generation kept for a host whose daemon does not announce the feature.
def test_hearing_a_heartbeat_keeps_the_generation_reported_in_the_fleet_state() raises:
    """Hearing a heartbeat keeps the generation reported in the fleet state."""
    var state = FleetState(0, 0)
    var on = _features(String(FACTS_FEATURE))
    hear_facts(state.facts, id("d1"), heartbeat_request(_features(String(FACTS_FEATURE)), List[String](), List[ProtoServiceBeat](), Optional[UInt64](2)), on)
    assert_true(state.facts.awaits(id("d1"), 3))
    hear_facts(state.facts, id("d1"), heartbeat_request(_features(String(FACTS_FEATURE)), List[String](), List[ProtoServiceBeat](), Optional[UInt64](3)), on)
    assert_false(state.facts.awaits(id("d1"), 3))
    hear_facts(state.facts, id("d1"), heartbeat_request(_features(String(FACTS_FEATURE)), List[String](), List[ProtoServiceBeat](), Optional[UInt64](2)), on)
    hear_facts(state.facts, id("d1"), heartbeat_request(_features("other-v1"), List[String](), List[ProtoServiceBeat](), Optional[UInt64](2)), on)
    assert_false(state.facts.awaits(id("d1"), 3))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
