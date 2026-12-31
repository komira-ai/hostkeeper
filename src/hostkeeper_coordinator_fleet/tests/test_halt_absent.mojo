# =============================================================================
# test_halt_absent.mojo -- a halt clears itself when its host reports the service absent, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/halt_absent_tests.rs: all nine tests, each over the rig of testing.mojo (a
# coordinator on the manual clock over a fake backend), the host's heartbeat answered through `heartbeat_with_orders`, the order
# read off the answer. The rule at function level (`clear_if_absent`) is tested in test_halt.mojo.
#
# Differences from the Rust: the operator's halt is raised by `raise_by_operator` over the coordinator's ops store, as the
# `halt` call of the operator does after the call's checks (`halt` of the groups package's operator_calls.mojo); an ops store that cannot be written is the fake
# backend told to refuse (`fail`) once the halt is in the store; the legacy service is the one of `definition_rig`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, ServiceBeat, ServiceReply, UpdateResult

from hostkeeper_decide.decide_types import Gate, Skip, Why
from hostkeeper_decide.testing import LEGACY, beat, version

from hostkeeper_coordinator_fleet.halt import ABSENT_REASON, raise_by_operator
from hostkeeper_coordinator_fleet.testing import WEB, Rig, heartbeat_native_typed, runs, web_rig, who
from hostkeeper_coordinator_fleet.testing_calls import (
    absent,
    definition_rig,
    entries,
    halted_by,
    is_install_of,
    one,
    operator,
    order_to,
    restart_with,
    seed_marks,
    set_plain,
    tainted_halt,
    told,
    why_of,
)
from hostkeeper_coordinator_fleet.testing_halts import halting as halting_report
from hostkeeper_coordinator_fleet.testing_rollback import AUTO

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps

comptime ONE: StaticString = '{"version":"1.0","min_up":{"storage":0,"frontend":0}}'
comptime TWO: StaticString = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'


def _halting(service: String, health: Health) raises -> ServiceBeat:
    """`service` at 1.0 in `health`, reporting that its install of 2.0 halted."""
    var out = ServiceBeat(service.copy(), version("1.0"), health)
    out.last_update = Optional[UpdateResult](halting_report("2.0", "unit_failed"))
    return out^


def _halting_at(service: String, order_try: UInt64) raises -> ServiceBeat:
    """`service` absent, reporting that its install of 2.0 halted at the try `order_try`."""
    var out = ServiceBeat(service.copy(), version("1.0"), Health.ABSENT)
    var report = halting_report("2.0", "unit_failed")
    report.order_try = Optional[UInt64](order_try)
    out.last_update = Optional[UpdateResult](report^)
    return out^


def _generation(rig: Rig, service: String) -> UInt64:
    return rig.core.ops.state().halt_generation_in(Optional[GroupName](), service)


def _held(rig: Rig, service: String, host: String) raises -> Bool:
    """Whether the gate holds `host` of `service` as halted."""
    var why = why_of(rig, service, host)
    return Bool(why) and why.value() == Why.gate(Gate.HALTED)


def _halted() raises -> Rig:
    """A halted `web` of host `d1`, which listed it healthy when it halted; 2.0 is desired."""
    var rig = web_rig()
    set_plain(rig, String(WEB), String("2.0"), 7)
    assert_false(Bool(order_to(rig, String("d1"), one(_halting(String(WEB), Health.HEALTHY)))))
    assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    return rig^


# Proves: the host that halted `web` and then reports it absent clears the halt with no operator call, the clear is one
# `clear_halt` entry by the coordinator naming the host and the reason, the generation counts (the agents lift their hold on
# it), the host is ordered the install of the desired version in the same reply although its report of the failed 2.0 still
# stands, and the report it repeats does not raise the halt again.
# Catches: a halt that outlives the install it protected and holds the service for the group until an operator's `clear_halt`.
def test_a_halt_clears_itself_when_its_host_reports_the_service_absent() raises:
    """A halt clears itself when its host reports the service absent."""
    var rig = _halted()
    assert_true(_held(rig, String(WEB), "d1"))
    assert_equal(_generation(rig, String(WEB)), 0)
    var order = order_to(rig, String("d1"), one(_halting(String(WEB), Health.ABSENT)))
    assert_true(is_install_of(order, String(WEB)))
    assert_false(Bool(halted_by(rig, String(WEB))))
    assert_equal(_generation(rig, String(WEB)), 1)
    var cleared = entries(rig, String("clear_halt"))
    assert_equal(len(cleared), 1)
    assert_equal(cleared[0].by, "coordinator")
    assert_equal(cleared[0].service.value(), "web")
    assert_equal(cleared[0].node_id.value(), "d1")
    assert_equal(cleared[0].reason.value(), String(ABSENT_REASON))
    # The host repeats the report of the failed install: not a new halt.
    _ = order_to(rig, String("d1"), one(_halting(String(WEB), Health.ABSENT)))
    assert_false(Bool(halted_by(rig, String(WEB))))
    assert_equal(len(entries(rig, String("clear_halt"))), 1)
    assert_equal(len(entries(rig, String("halt"))), 1)


# Proves: once the halt is gone the gate does not hold the absent host as `failed_here` for the 2.0 it failed: its failed
# report is set aside as `Hosts.Retry` does.
# Catches: a clear that lifts the halt and leaves the host skipped as `failed_here`, so no order is sent.
def test_the_cleared_host_is_not_held_by_its_failed_report() raises:
    """The cleared host is not held by its failed report."""
    var rig = _halted()
    _ = order_to(rig, String("d1"), one(_halting(String(WEB), Health.ABSENT)))
    assert_false(Bool(why_of(rig, String(WEB), "d1")))


# Proves: a host that reports its halt and the service absent in one heartbeat is cleared by it, and ordered the install.
# Catches: a clear that reads only a halt standing from an earlier heartbeat.
def test_a_host_that_reports_its_halt_and_the_service_absent_at_once_is_cleared() raises:
    """A host that reports its halt and the service absent at once is cleared."""
    var rig = web_rig()
    set_plain(rig, String(WEB), String("2.0"), 7)
    var order = order_to(rig, String("d1"), one(_halting(String(WEB), Health.ABSENT)))
    assert_true(is_install_of(order, String(WEB)))
    assert_false(Bool(halted_by(rig, String(WEB))))
    assert_equal(len(entries(rig, String("halt"))), 1)
    assert_equal(len(entries(rig, String("clear_halt"))), 1)


# Proves: a halt whose host still has the service installed stays, healthy or not, however often it reports, and nothing is
# audited as a clear.
# Catches: a halt cleared by any heartbeat of its host, or by a heartbeat that does not say the service is absent.
def test_a_halt_whose_host_still_runs_the_service_stays() raises:
    """A halt whose host still runs the service stays."""
    var rig = _halted()
    var healths = List[Health]()
    healths.append(Health.HEALTHY)
    healths.append(Health.UNHEALTHY)
    for i in range(len(healths)):
        assert_false(Bool(order_to(rig, String("d1"), one(_halting(String(WEB), healths[i])))))
        assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    assert_false(Bool(order_to(rig, String("d1"), one(runs(String(WEB), String("1.0"))))))
    assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    assert_true(_held(rig, String(WEB), "d1"))
    assert_equal(_generation(rig, String(WEB)), 0)
    assert_equal(len(entries(rig, String("clear_halt"))), 0)


# Proves: another host reporting the service absent does not clear the halt of a host that has it, and neither does the
# halting host's absence while another host reported a halt too (it may still run the service).
# Catches: a halt cleared by the wrong host, or one that swallows another host's halt report.
def test_an_absent_report_of_another_host_does_not_clear_the_halt() raises:
    """An absent report of another host does not clear the halt."""
    var rig = _halted()
    _ = order_to(rig, String("d2"), one(absent(String(WEB), String("1.0"))))
    assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    # d2 halts as well while the halt stands, and keeps the service.
    _ = order_to(rig, String("d2"), one(_halting(String(WEB), Health.HEALTHY)))
    var out = told(rig, String("d1"), one(_halting(String(WEB), Health.ABSENT)))
    assert_true(out.reply == ServiceReply.nothing())
    assert_false(Bool(out.order))
    assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    assert_equal(len(entries(rig, String("clear_halt"))), 0)


# Proves: a halt an operator raised names no host, and no host's absent report clears it.
# Catches: an operator's halt cleared by a host that never ran the service.
def test_an_operator_halt_is_not_cleared_by_an_absent_host() raises:
    """An operator's halt is not cleared by an absent host."""
    var rig = web_rig()
    set_plain(rig, String(WEB), String("2.0"), 7)
    _ = raise_by_operator(rig.core.ops, String(WEB), version("2.0"), operator(), String("a bad disk"))
    _ = order_to(rig, String("d1"), one(absent(String(WEB), String("1.0"))))
    assert_equal(halted_by(rig, String(WEB)).value(), "")
    assert_equal(len(entries(rig, String("clear_halt"))), 0)


def _legacy_halt() raises -> ServiceOps:
    """The halt `d1` raised of the legacy service."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](
        Halt(
            String("d1"),
            String("unit_failed"),
            version("2.0"),
            Optional[UpdateResult](halting_report("2.0", "unit_failed")),
            HaltOrigin.HOOK,
        )
    )
    return marks^


def _legacy_beat(health: Health) raises -> Heartbeat:
    """The top-level beat of a host that lists no services: the legacy service in `health`."""
    var out = beat("1.0")
    out.health = health
    return out^


# Proves: the legacy service, reported in the heartbeat's top-level fields, is cleared by the same word: its halting host
# reports it absent.
# Catches: a clear that reads only the listed services.
def test_the_legacy_service_of_a_host_reporting_it_absent_is_cleared() raises:
    """The legacy service of a host that reports it absent is cleared."""
    var rig = definition_rig(String(AUTO), String(TWO))
    seed_marks(rig, String(LEGACY), _legacy_halt())
    restart_with(rig, String(AUTO))
    _ = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), _legacy_beat(Health.HEALTHY))
    assert_true(Bool(rig.core.ops.marks(String(LEGACY)).halt))
    _ = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), _legacy_beat(Health.ABSENT))
    assert_false(Bool(rig.core.ops.marks(String(LEGACY)).halt))
    assert_equal(len(entries(rig, String("clear_halt"))), 1)


# Proves: a clear that cannot be written leaves the halt standing, and the host is ordered nothing; the clear is not recorded
# as done.
# Catches: a halt lifted in memory only, which a restart would bring back, or a host ordered while its halt stands.
def test_a_clear_that_cannot_be_written_leaves_the_halt_standing() raises:
    """A clear that cannot be written leaves the halt standing."""
    var rig = definition_rig(String(AUTO), String(ONE))
    seed_marks(rig, String(LEGACY), _legacy_halt())
    rig.fake.fail()
    var made = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), _legacy_beat(Health.ABSENT))
    assert_true(made.answer.reply == ServiceReply.nothing())
    assert_true(Bool(rig.core.ops.marks(String(LEGACY)).halt))
    assert_equal(len(entries(rig, String("clear_halt"))), 0)


# Proves: only a halt of the first try of its order clears itself: a halt that names try 1 clears, and a halt of try 2 (the
# install a clear ordered again halted too) stands with its host held, no clear entry and no new generation, so a check that
# fails before anything is placed cannot clear and retry at every heartbeat; an operator's clear still lifts it.
# Catches: a halt that is cleared and re-ordered at every heartbeat for as long as its cause stays.
def test_a_halt_of_a_later_try_than_the_first_stays_for_an_operator() raises:
    """A halt of a later try than the first stays for an operator."""
    var rig = web_rig()
    set_plain(rig, String(WEB), String("2.0"), 7)
    assert_false(Bool(order_to(rig, String("d1"), one(_halting_at(String(WEB), 2)))))
    assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    assert_false(Bool(order_to(rig, String("d1"), one(_halting_at(String(WEB), 2)))))
    assert_equal(halted_by(rig, String(WEB)).value(), "d1")
    assert_true(_held(rig, String(WEB), "d1"))
    assert_equal(_generation(rig, String(WEB)), 0)
    assert_equal(len(entries(rig, String("clear_halt"))), 0)

    var first = web_rig()
    set_plain(first, String(WEB), String("2.0"), 7)
    assert_true(is_install_of(order_to(first, String("d1"), one(_halting_at(String(WEB), 1))), String(WEB)))
    assert_false(Bool(halted_by(first, String(WEB))))
    assert_equal(len(entries(first, String("clear_halt"))), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
