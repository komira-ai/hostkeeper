# =============================================================================
# test_halt_membership.mojo -- a halt report counts only from a host the service counts, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/halt_membership_tests.rs, the five tests: a halt report from a host the selector
# drops, from an unmanaged host and from a counted host, and a halted service with a bad desired version and with release failures
# past the rollback threshold. The rig is testing.mojo's; the hold the Rust reads from the status is `why_of`, the gate's reason.
# The rule at function level is tested in test_halt.mojo.
#
# Differences from the Rust: the labels of the host are set in the ops store, as the operator's `set_labels` does.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, Heartbeat, Outcome, Phase, ServiceBeat, ServiceReply, Token, UpdateResult, Version

from hostkeeper_coordinator_store.halts import Halt

from hostkeeper_decide.consts import HEARTBEAT_V2
from hostkeeper_decide.decide_types import Gate, Why
from hostkeeper_decide.testing import LEGACY, beat, version

from hostkeeper_coordinator_fleet.testing import heartbeat_native_typed, who
from hostkeeper_coordinator_fleet.testing_calls import (
    Say,
    hosts,
    definition_rig,
    halted_by,
    label_host,
    marks_of,
    membership_rig,
    restart_with,
    round,
    seed_marks,
    set_plain,
    tainted_halt,
    two_failed,
    wanted,
    why_of,
)
from hostkeeper_coordinator_fleet.testing_rollback import AUTO

comptime DAEMONS: StaticString = '[[service]]\nname = "other"\nroles = ["daemon"]\n[service.selector]\nroles = ["daemon"]\n'
comptime ZONE_A: StaticString = '[[service]]\nname = "other"\nroles = ["daemon"]\n[service.selector]\nlabels = { zone = "a" }\n'
comptime ONE: StaticString = '{"version":"1.0","min_up":{"storage":0,"frontend":0}}'
comptime TWO: StaticString = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'


def _halting(v2: Bool) raises -> Heartbeat:
    """The heartbeat of a host that lists `other` at 1.0 and reports that its update to 3.0, the version desired, halted."""
    var out = beat("1.0")
    if v2:
        out.agent_features.append(String(HEARTBEAT_V2))
    var one = ServiceBeat(String("other"), version("1.0"), Health.HEALTHY)
    var report = UpdateResult(version("3.0"), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.HALT)
    report.reason = Token.parse(String("disk_tainted"))
    one.last_update = Optional[UpdateResult](report^)
    var services = List[ServiceBeat]()
    services.append(one^)
    out.services = Optional[List[ServiceBeat]](services^)
    return out^


def _others() -> List[String]:
    var out = List[String]()
    out.append(String("other"))
    return out^


# Proves: a host the selector leaves out raises no halt: its word about the service is not recorded.
# Catches: a host the selector drops raising a halt that stops the whole service, though its word about the service is not
# recorded.
def test_a_halt_report_from_a_host_the_selector_drops_raises_nothing() raises:
    """A halt report from a host the selector drops raises nothing."""
    var rig = membership_rig(String(ZONE_A), _others())
    _ = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), _halting(True))
    assert_false(Bool(halted_by(rig, String("other"))))


# Proves: a host that cannot list services is not counted, so its halt report raises nothing.
# Catches: a host that cannot list services (not counted, so not recorded) raising a halt.
def test_a_halt_report_from_an_unmanaged_host_raises_nothing() raises:
    """A halt report from an unmanaged host raises nothing."""
    var rig = membership_rig(String(DAEMONS), _others())
    _ = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), _halting(False))
    assert_false(Bool(halted_by(rig, String("other"))))


# Proves: the same report from a host the selector picks halts the service (it pins behaviour that exists).
# Catches: a halt report of a counted host that is not raised.
def test_the_same_halt_report_from_a_counted_host_halts_the_service() raises:
    """The same halt report from a counted host halts the service."""
    var rig = membership_rig(String(ZONE_A), _others())
    label_host(rig, String("d1"), String("zone"), String("a"))
    _ = heartbeat_native_typed(rig, who(String("d1"), String("daemon")), _halting(True))
    assert_equal(halted_by(rig, String("other")).value(), "d1")


# Proves: a halted service whose desired version is also marked bad answers `halted` to every host, not `bad`, and nothing is
# ordered (the halt gate is checked first).
# Catches: a bad version's reason shown for a host a halt holds.
def test_a_halted_service_with_a_bad_desired_version_holds_at_halted() raises:
    """A halted service with a bad desired version holds at `halted`."""
    var rig = definition_rig(String(AUTO), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    set_plain(rig, String(LEGACY), String("2.0"))
    var marks = marks_of(rig)
    marks.halt = Optional[Halt](tainted_halt("d1", "2.0"))
    marks.bad = List[Version]()
    marks.bad.append(version("2.0"))
    seed_marks(rig, String(LEGACY), marks^)
    restart_with(rig, String(AUTO))
    var replies = round(rig, 2_100, List[Say]())
    assert_true(replies[len(replies) - 1] == ServiceReply.nothing())
    for i in range(len(hosts())):
        var why = why_of(rig, String(LEGACY), hosts()[i])
        assert_true(Bool(why))
        assert_true(why.value() == Why.gate(Gate.HALTED))


# Proves: a halted service with failures past the rollback threshold marks nothing bad and keeps its desired version (the
# rollback plan returns nothing while a halt stands).
# Catches: a rollback made under a halt.
def test_a_halted_service_with_release_failures_marks_nothing_bad() raises:
    """A halted service with release failures marks nothing bad."""
    var rig = definition_rig(String(AUTO), String(ONE))
    _ = round(rig, 2_000, List[Say]())
    set_plain(rig, String(LEGACY), String("2.0"))
    var marks = marks_of(rig)
    marks.halt = Optional[Halt](tainted_halt("d1", "2.0"))
    seed_marks(rig, String(LEGACY), marks^)
    restart_with(rig, String(AUTO))
    _ = round(rig, 2_100, List[Say]())
    _ = round(rig, 2_115, two_failed())
    assert_equal(len(marks_of(rig).bad), 0)
    assert_equal(wanted(rig).as_str(), "2.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
