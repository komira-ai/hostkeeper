# =============================================================================
# test_rollback_override_rig.mojo -- the failures an override acknowledged, over a coordinator answering heartbeats.
# =============================================================================
#
# The port of the two coordinator tests of crates/hostkeeper-coordinator/src/rollback_override_tests.rs that run a rig:
# an_order_is_not_sent_when_its_ack_cannot_be_dropped and a_blocked_ack_drop_holds_the_order_across_a_restart. The rest of the file
# is test_rollback_override.mojo's, at the function level; an_ops_file_without_failure_acked_loads_and_is_written_back_without_it is
# the store's (the file is its format).
#
# Differences from the Rust: the ops store that cannot be written is the fake refusing the commits that carry an ops state
# (`refuse_ops`), and the file whose write is blocked the same.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Outcome, Phase, ServiceReply, UpdateResult, Version

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.halts import FailureAck

from hostkeeper_decide.testing import LEGACY, id, version

from hostkeeper_coordinator_fleet.testing_calls import (
    Say,
    definition_rig,
    hosts,
    marks_of,
    persisted,
    restart_with,
    round,
    seed_marks,
    set_plain,
)
from hostkeeper_coordinator_fleet.testing_rollback import AUTO, failure, good, release
from hostkeeper_wire import Class

comptime TWO: StaticString = '{"version":"2.0","min_up":{"storage":0,"frontend":0}}'
comptime THREE: StaticString = '{"version":"3.0","min_up":{"storage":0,"frontend":0}}'


def _ack(node: String, target: String) raises -> FailureAck:
    """The ack of a failure after the commit that the release is blamed for, which `node` reported."""
    var report = UpdateResult(version(target), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.AFTER_COMMIT)
    report.class_ = Optional[Class](Class.RELEASE)
    return FailureAck(node.copy(), report^)


def _d1_fails() raises -> List[Say]:
    var kinds = release()
    var out = List[Say]()
    out.append(Say(String("d1"), failure(kinds[0], kinds[1], "2.0")))
    return out^


# Proves: an order is never given while its host's ack is held: when the ack cannot be dropped durably, the host is not ordered
# and holds no slot, and the ack stands.
# Catches: an order given to a host whose ack could not be dropped, which a restart would find with the ack still held.
def test_an_order_is_not_sent_when_its_ack_cannot_be_dropped() raises:
    """An order is not sent when its ack cannot be dropped."""
    var rig = definition_rig(String(AUTO), String(THREE))
    var marks = good()
    marks.failure_acked.append(_ack(String("d1"), String("2.0")))
    seed_marks(rig, String(LEGACY), marks^)
    rig.fake.refuse_ops(store_failure())
    var replies = round(rig, 2_000, _d1_fails())
    assert_true(replies[0] == ServiceReply.nothing())
    var kept = marks_of(rig).failure_acked.copy()
    assert_equal(len(kept), 1)
    assert_true(kept[0] == _ack(String("d1"), String("2.0")))
    var state = rig.core.fleet_state()
    var held = state.fleet.get_in(String(LEGACY), id("d1"))
    assert_true(Bool(held))
    assert_false(held.value().holds_slot())  # no order exists for it


# Proves: while the ops store cannot be written the host is not ordered; after a restart and a store that can be written again
# it is ordered, and the ack is gone from the store by then.
# Catches: an order that is held for ever, or one given while the ack still stands in the store.
def test_a_blocked_ack_drop_holds_the_order_across_a_restart() raises:
    """A blocked ack drop holds the order across a restart."""
    var rig = definition_rig(String(AUTO), String(TWO))
    set_plain(rig, String(LEGACY), String("3.0"))
    var marks = marks_of(rig)
    marks.last_good = Optional[Version](version("1.0"))
    marks.failure_acked.append(_ack(String("d1"), String("2.0")))
    seed_marks(rig, String(LEGACY), marks^)
    restart_with(rig, String(AUTO))
    rig.fake.refuse_ops(store_failure())

    var replies = round(rig, 2_100, _d1_fails())
    assert_true(replies[0] == ServiceReply.nothing())
    assert_equal(len(persisted(rig).failure_acked), 1)
    assert_true(persisted(rig).failure_acked[0] == _ack(String("d1"), String("2.0")))

    restart_with(rig, String(AUTO))
    rig.fake.heal()
    var again = round(rig, 2_200, _d1_fails())
    assert_true(again[0] == ServiceReply.update(Optional[String](), version("3.0")))
    assert_equal(len(persisted(rig).failure_acked), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
