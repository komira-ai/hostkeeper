# =============================================================================
# test_decide_why.mojo -- the decision names the rule that held.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/decide_why_tests.rs: one test per rule, each with a fleet where only that
# rule fails, so a reply of nothing can be told from every other nothing; a gate and a skip are told apart.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, Outcome, Reply

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.decide_types import Decision, Gate, Skip, Why
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import (
    KBF_ENTRY,
    LEGACY,
    HostSpec,
    beat,
    decide_in,
    decide_why,
    desired,
    fleet,
    id,
    kbf_services,
    last,
    role,
    secs,
    updating,
    version,
)

comptime NOW: Int = 1_000

comptime TWO: StaticString = "[[service]]\nname = \"server\"\nroles = [\"daemon\"]\n\n[[service]]\nname = \"agent\"\nroles = [\"daemon\"]\n"


def _gate(why: Gate) -> Decision:
    return Decision.gate(why)


def _skip(why: Skip) -> Decision:
    return Decision.skip(why)


def _update(target: String) raises -> Decision:
    return Decision.update(version(target))


def _wants(service: String, want: Desired) -> SMap[Desired]:
    """The desired states of one service."""
    var out = SMap[Desired]()
    out.put(service, want.copy())
    return out^


def _why(
    services: Services, all: SMap[Desired], service: String, f: Fleet, host: String, now: Int
) raises -> Decision:
    """The decision, asserted to carry the reply `decide_in` gives for the same question."""
    var decision = decide_why(services, all, service, f, id(host), now)
    var reply = decide_in(services, all, service, f, id(host), now)
    if decision.kind == Decision.UPDATE:
        assert_true(reply == Reply.update(decision.version.value()))
    else:
        assert_true(reply == Reply.nothing())
    return decision^


def _kbf(d: Desired, f: Fleet, host: String, now: Int) raises -> Decision:
    """`kbf`'s decision for `host` under `d` at `now`."""
    return _why(kbf_services(), _wants(String(LEGACY), d), String(LEGACY), f, host, now)


def _both(want: Desired) -> SMap[Desired]:
    """The desired state `want` of both services of `TWO`."""
    var all = SMap[Desired]()
    all.put("server", want.copy())
    all.put("agent", want.copy())
    return all^


def _one(seen: Int, name: String, role_name: String, var b: Heartbeat) raises -> Fleet:
    """A fleet of one host that heartbeated the legacy service at `seen`."""
    var hosts = List[HostSpec]()
    hosts.append(HostSpec(name, role_name, b^))
    return fleet(seen, hosts)


def _pair(
    seen: Int,
    first: String,
    first_role: String,
    var first_beat: Heartbeat,
    second: String,
    second_role: String,
    var second_beat: Heartbeat,
) raises -> Fleet:
    """A fleet of two hosts that heartbeated the legacy service at `seen`."""
    var hosts = List[HostSpec]()
    hosts.append(HostSpec(first, first_role, first_beat^))
    hosts.append(HostSpec(second, second_role, second_beat^))
    return fleet(seen, hosts)


def test_a_host_that_passes_every_rule_is_ordered() raises:
    """A host behind the desired version with every rule satisfied is ordered, and the decision carries the desired
    version."""
    var f = _one(NOW, "d1", "daemon", beat("1.0"))
    assert_equal(_kbf(desired("2.0", 1, 1), f, "d1", NOW), _update("2.0"))


def test_a_service_without_a_definition_holds_as_not_a_member() raises:
    """A service no definition names is not one the host is a member of, even with a desired state: the coordinator
    orders only the services it manages and assigns."""
    var f = _one(NOW, "d1", "daemon", beat("1.0"))
    var all = _wants("ghost", desired("2.0", 1, 1))
    assert_equal(_why(kbf_services(), all, "ghost", f, "d1", NOW), _skip(Skip.NOT_A_MEMBER))


def test_a_service_without_a_desired_state_holds_as_no_desired() raises:
    """A defined service with no desired state holds with `NoDesired`."""
    var f = _one(NOW, "d1", "daemon", beat("1.0"))
    assert_equal(_why(kbf_services(), SMap[Desired](), String(LEGACY), f, "d1", NOW), _skip(Skip.NO_DESIRED))


def test_a_host_that_has_not_heartbeated_holds_as_not_a_member() raises:
    """A host the coordinator has not heard from holds with `NotAMember`."""
    var f = _one(NOW, "d1", "daemon", beat("1.0"))
    assert_equal(_kbf(desired("2.0", 1, 1), f, "d2", NOW), _skip(Skip.NOT_A_MEMBER))


def test_a_host_whose_role_the_service_does_not_run_on_holds_as_not_a_member() raises:
    """A host whose role the definition does not run on holds with `NotAMember`: a storage host asked about a service
    that runs on daemons."""
    var want = desired("2.0", 0, 0)
    var services = Services.parse(String(TWO))
    var all = _both(want)
    var f = Fleet(secs(0), QUIET_START)
    f.record_in("server", id("s1"), role("storage"), beat("1.0"), NOW)
    assert_equal(_why(services, all, "server", f, "s1", NOW), _skip(Skip.NOT_A_MEMBER))


def test_the_first_thirty_seconds_hold_as_quiet() raises:
    """Within thirty seconds of the coordinator starting the hold is `Quiet`; at thirty seconds the same host is
    ordered."""
    var d = desired("2.0", 1, 1)
    var f = Fleet(secs(1_000), QUIET_START)
    f.record_in(String(LEGACY), id("d1"), role("daemon"), beat("1.0"), secs(1_029))
    assert_equal(_kbf(d, f, "d1", secs(1_000)), _gate(Gate.QUIET))
    assert_equal(_kbf(d, f, "d1", secs(1_029)), _gate(Gate.QUIET))
    assert_equal(_kbf(d, f, "d1", secs(1_030)), _update("2.0"))


def test_a_host_that_is_updating_holds_as_updating() raises:
    """A host in the middle of an update holds with `Updating`."""
    var f = _one(NOW, "d1", "daemon", updating(beat("1.0"), "2.0"))
    assert_equal(_kbf(desired("2.0", 1, 1), f, "d1", NOW), _gate(Gate.UPDATING))


def test_a_host_busy_with_another_service_holds_as_busy_elsewhere() raises:
    """A host with an order outstanding for another service holds with `BusyElsewhere`, and the service that ordered it
    still answers with the order."""
    var want = desired("2.0", 0, 0)
    var services = Services.parse(String(TWO))
    var all = _both(want)
    var f = Fleet(secs(0), QUIET_START)
    f.record_in("server", id("h"), role("daemon"), beat("1.0"), NOW)
    f.record_in("agent", id("h"), role("daemon"), beat("1.0"), NOW)
    f.order("server", id("h"), version("2.0"), NOW)
    assert_equal(_why(services, all, "agent", f, "h", NOW), _gate(Gate.BUSY_ELSEWHERE))
    assert_equal(_why(services, all, "server", f, "h", NOW), _update("2.0"))


def test_a_host_at_the_desired_version_holds_as_up_to_date() raises:
    """A host that runs the desired version holds with `UpToDate`."""
    var f = _one(NOW, "d1", "daemon", beat("2.0"))
    assert_equal(_kbf(desired("2.0", 1, 1), f, "d1", NOW), _skip(Skip.UP_TO_DATE))


def test_a_host_that_failed_this_version_holds_as_failed_here() raises:
    """A host that failed an update to the desired version holds with `FailedHere`; a different desired version lifts
    it."""
    var f = _one(NOW, "d1", "daemon", last(beat("1.0"), "2.0", Outcome.FAILED))
    assert_equal(_kbf(desired("2.0", 1, 1), f, "d1", NOW), _skip(Skip.FAILED_HERE))
    assert_equal(_kbf(desired("3.0", 1, 1), f, "d1", NOW), _update("3.0"))


def test_a_role_with_no_free_slot_holds_as_no_slot() raises:
    """A storage host asked while another storage host updates, in a plan of one stage, holds with `NoSlot` (the storage
    limit is 1); with the default plan, where the first stage holds one of the two hosts, the same host holds with
    `StageWait`."""
    var f = _pair(NOW, "s1", "storage", updating(beat("1.0"), "2.0"), "s2", "storage", beat("1.0"))
    var d = desired("2.0", 0, 0)
    var whole = Services.parse(String(KBF_ENTRY) + "\nstages = [100]\n")
    var all = _wants(String(LEGACY), d)
    assert_equal(_why(whole, all, String(LEGACY), f, "s2", NOW), _gate(Gate.NO_SLOT))
    assert_equal(_kbf(d, f, "s2", NOW), _gate(Gate.STAGE_WAIT))


def test_the_first_failing_rule_is_the_one_named() raises:
    """The first failing rule is the one named: a host that is both up to date and in a role with no slot is `UpToDate`,
    and an updating host in a quiet start is `Quiet`."""
    var f = _pair(NOW, "s1", "storage", updating(beat("1.0"), "2.0"), "s2", "storage", beat("2.0"))
    var d = desired("2.0", 0, 0)
    assert_equal(_kbf(d, f, "s2", NOW), _skip(Skip.UP_TO_DATE))
    var quiet = Fleet(secs(1_000), QUIET_START)
    quiet.record_in(String(LEGACY), id("s1"), role("storage"), updating(beat("1.0"), "2.0"), secs(1_000))
    assert_equal(_kbf(d, quiet, "s1", secs(1_000)), _gate(Gate.QUIET))


def test_the_decision_says_why_it_holds_for_the_status() raises:
    """A host that would be ordered says no reason; a gate and a skip say theirs, each in its own words, through
    `Decision.why` (the status's `hold`).

    Catches: a decision whose reason is dropped, or a gate and a skip reported as one another.
    """
    assert_false(Bool(_update("2.0").why()))
    var gated = _gate(Gate.NO_SLOT).why()
    assert_true(Bool(gated))
    assert_true(gated.value() == Why.gate(Gate.NO_SLOT))
    var skipped = _skip(Skip.UP_TO_DATE).why()
    assert_true(Bool(skipped))
    assert_true(skipped.value() == Why.skip(Skip.UP_TO_DATE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
