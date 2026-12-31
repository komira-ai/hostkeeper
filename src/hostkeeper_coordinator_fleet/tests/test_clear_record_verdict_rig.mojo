# =============================================================================
# test_clear_record_verdict_rig.mojo -- the verdict of a `clear_record` order in a heartbeat, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of the two rig tests of crates/hostkeeper-coordinator/src/clear_record_verdict_tests.rs:
# a_clear_record_verdict_leaves_the_failure_the_gate_reads (without its read of the host page, `Hosts.Get`, which is H11's) and
# a_failed_clear_record_verdict_on_an_unhealthy_host_holds_no_update_slot. The third,
# only_an_order_id_of_clear_record_and_a_number_is_a_clear_record_verdict, is test_clear_record.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, OrderId, Outcome, ServiceReply, Token, UpdateResult, VerdictAck, VERDICT_ACKS_FEATURE

from hostkeeper_decide.testing import LEGACY, beat, id, version

from hostkeeper_coordinator_fleet.testing import Rig, heartbeat_native_typed, who
from hostkeeper_coordinator_fleet.testing_calls import definition_rig
from hostkeeper_coordinator_fleet.testing_rollback import failure, release

comptime ONE_STAGE: StaticString = "stages = [100]"
"""The definition line that rolls the service in one stage."""

comptime TWO_SERIAL: StaticString = '{"version":"2.0","max_updating":{"daemon":1},"min_up":{"storage":0,"frontend":0}}'
"""2.0 desired, one daemon of the service updating at a time."""


def _acking(var b: Heartbeat) -> Heartbeat:
    """`b` from an agent that announced `verdict-acks-v1` and `heartbeat-v2`."""
    var features = List[String]()
    features.append(String(VERDICT_ACKS_FEATURE))
    features.append(String("heartbeat-v2"))
    b.agent_features = features^
    return b^


def _ack(order: String, attempt: UInt64) raises -> VerdictAck:
    return VerdictAck(String(LEGACY), OrderId.parse(order).value().copy(), attempt)


def _ask(mut rig: Rig, host: String, var b: Heartbeat, at: Int) raises -> Tuple[ServiceReply, List[VerdictAck]]:
    """The answer to `b` from `host` at `at`: its reply and its acks."""
    rig.at(at)
    var answer = heartbeat_native_typed(rig, who(host, String("daemon")), b^).answer.copy()
    return (answer.reply.copy(), answer.acks.copy())


def _failed_two() raises -> Heartbeat:
    """A release failure of 2.0 that ends try 1 of `o-1`, from a host at 1.0."""
    var kinds = release()
    var b = failure(kinds[0], kinds[1], "2.0")
    var last = b.last_update.value().copy()
    last.order_id = OrderId.parse(String("o-1"))
    last.order_try = Optional[UInt64](UInt64(1))
    b.last_update = Optional[UpdateResult](last^)
    return b^


def _cleared(outcome: Outcome, reason: String) raises -> UpdateResult:
    """The verdict of the `clear_record` order `clear-record-7`, try 1, from a host at 1.0: `outcome` with `reason`, naming
    1.0, the version the host runs."""
    var out = UpdateResult(version("1.0"), outcome)
    out.reason = Token.parse(reason)
    out.order_id = OrderId.parse(String("clear-record-7"))
    out.order_try = Optional[UInt64](UInt64(1))
    return out^


def _carrying(var verdict: UpdateResult) raises -> Heartbeat:
    """A heartbeat of a host at 1.0 that carries `verdict`."""
    var b = beat("1.0")
    b.last_update = Optional[UpdateResult](verdict^)
    return b^


def _read_as(mut rig: Rig, host: String) raises -> Optional[UpdateResult]:
    """What the fleet reads as the host's verdict of the service."""
    var state = rig.core.fleet_state()
    var found = state.fleet.get_in(String(LEGACY), id(host))
    if found:
        return found.value().beat.last_update.copy()
    return Optional[UpdateResult]()


# Proves: a `clear_record` verdict is not kept as the host's standing verdict, nor read by the gate in place of the failure it fell
# back from: d1 failed 2.0 and runs 1.0, and the failure stands for it once acknowledged. Its succeeded `clear_record` verdict is
# acknowledged by its order id and try and is the one shown for the host, but the failure of 2.0 still stands, the fleet still reads
# it, and d1 is not ordered 2.0, at that heartbeat or after; d2, which never failed, is.
# Catches: a `clear_record` verdict kept as the host's standing verdict.
def test_a_clear_record_verdict_leaves_the_failure_the_gate_reads() raises:
    """A clear-record verdict leaves the failure the gate reads."""
    var rig = definition_rig(String(ONE_STAGE), String(TWO_SERIAL))
    var failed = _failed_two().last_update.copy()
    var first = _ask(rig, String("d1"), _acking(_failed_two()), 2_000)
    assert_true(first[0] == ServiceReply.nothing())
    assert_equal(len(first[1]), 1)
    assert_true(first[1][0] == _ack(String("o-1"), 1))

    var verdict = _cleared(Outcome.SUCCEEDED, String("record_cleared"))
    var second = _ask(rig, String("d1"), _acking(_carrying(verdict.copy())), 2_015)
    assert_true(second[0] == ServiceReply.nothing())
    assert_equal(len(second[1]), 1)
    assert_true(second[1][0] == _ack(String("clear-record-7"), 1))
    var d1 = id("d1")
    assert_true(rig.core.verdicts.standing(String(LEGACY), d1) == failed)
    assert_true(_read_as(rig, String("d1")) == failed)
    var state = rig.core.fleet_state()
    var shown = state.clear_records.shown(d1, String(LEGACY))
    assert_true(Bool(shown))
    assert_true(shown.value() == verdict)

    var third = _ask(rig, String("d1"), _acking(beat("1.0")), 2_030)
    assert_true(third[0] == ServiceReply.nothing())
    assert_equal(len(third[1]), 0)
    assert_true(_read_as(rig, String("d1")) == failed)
    var other = _ask(rig, String("d2"), _acking(beat("1.0")), 2_030)
    assert_true(other[0] == ServiceReply.update(Optional[String](), version("2.0")))


# Proves: a failed `clear_record` verdict is not taken as a failed update: an unhealthy host at 1.0 with no update behind it reports
# `record_reads` for its `clear_record`; it is acknowledged, stands for nothing, the fleet reads no verdict for the host, and the host
# holds no update slot. Its next verdict of another order ends the one shown.
# Catches: a failed `clear_record` verdict taken as a failed update.
def test_a_failed_clear_record_verdict_on_an_unhealthy_host_holds_no_update_slot() raises:
    """A failed clear-record verdict on an unhealthy host holds no update slot."""
    var rig = definition_rig(String(ONE_STAGE), String(TWO_SERIAL))
    var sick = _carrying(_cleared(Outcome.FAILED, String("record_reads")))
    sick.health = Health.UNHEALTHY
    var told = _ask(rig, String("d1"), _acking(sick^), 2_000)
    assert_equal(len(told[1]), 1)
    assert_true(told[1][0] == _ack(String("clear-record-7"), 1))
    var d1 = id("d1")
    assert_false(Bool(rig.core.verdicts.standing(String(LEGACY), d1)))
    assert_false(Bool(_read_as(rig, String("d1"))))
    var state = rig.core.fleet_state()
    var host = state.fleet.get_in(String(LEGACY), d1)
    assert_true(Bool(host))
    assert_false(host.value().holds_slot())

    _ = _ask(rig, String("d1"), _acking(_failed_two()), 2_015)
    var after = rig.core.fleet_state()
    assert_false(Bool(after.clear_records.shown(d1, String(LEGACY))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
