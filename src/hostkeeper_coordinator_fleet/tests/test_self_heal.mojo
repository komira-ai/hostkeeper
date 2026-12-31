# =============================================================================
# test_self_heal.mojo -- what pauses the coordinator's self-healing.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/self_heal.rs gives `paused`. The group's policy key is asserted in
# test_halt_heal.mojo (a_group_that_paused_self_healing_is_not_retried_until_it_resumes); the operator's hold is asserted here.
# The Rust file has no test module of its own: its rules are tested through the heal of halts and the readiness restart.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_decide.marks import HoldMark, HoldScope, Marks
from hostkeeper_decide.testing import id

from hostkeeper_coordinator_fleet.self_heal import paused
from hostkeeper_coordinator_fleet.testing_forces import ForceHost, force_services, forcing_state


def _farm() -> List[ForceHost]:
    var hosts = List[ForceHost]()
    hosts.append(ForceHost("d1", "daemon", "1.0"))
    hosts.append(ForceHost("s1", "storage", "1.0"))
    return hosts^


# Proves: an operator's hold of the service on a host, of its role or of the whole fleet pauses self-healing for the host it
# holds, and a hold of another host, another role or another service does not; a service made for no group is not paused by a
# policy.
# Catches: a repair or a restart ordered to a host an operator holds, or one withheld from a host nobody holds.
def test_an_operators_hold_pauses_self_healing_for_the_host_it_holds() raises:
    """An operator's hold pauses self-healing for the host it holds."""
    var state = forcing_state(_farm(), "2.0")
    var services = force_services()
    var def_ = services.get("web").value().copy()
    assert_false(paused(def_, state, id("d1")))
    var marks = Marks()
    marks.holds.append(HoldMark(String("web"), HoldScope.host("d1")))
    marks.holds.append(HoldMark(String("db"), HoldScope(HoldScope.FLEET, "")))
    state.fleet.set_marks(marks^)
    assert_true(paused(def_, state, id("d1")))
    assert_false(paused(def_, state, id("s1")))
    var by_role = Marks()
    by_role.holds.append(HoldMark(String("web"), HoldScope(HoldScope.ROLE, "storage")))
    state.fleet.set_marks(by_role^)
    assert_false(paused(def_, state, id("d1")))
    assert_true(paused(def_, state, id("s1")))
    var whole = Marks()
    whole.holds.append(HoldMark(String("web"), HoldScope(HoldScope.FLEET, "")))
    state.fleet.set_marks(whole^)
    assert_true(paused(def_, state, id("d1")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
