# =============================================================================
# test_halt_clear.mojo -- the lift of a standing halt, as a `clear_halt` makes it.
# =============================================================================
#
# Ported from group_local_halt_tests.rs as `test_<rust_name>`: a_clear_issues_one_past_the_generation_issued_and_the_one_held
# (`past_held` on its own). Not ported here, a rig's: a_clear_in_a_group_issues_past_a_hosts_own_halt (a group's farm, the
# `operate` call and the decision's `why`), which is the groups package's test_group_halt_scope.mojo.
#
# New behaviour tests of the helpers of crates/hostkeeper-coordinator/src/operate.rs that lift a halt (`clear_standing`,
# `past_held`, `cleared`, `lifted_entry`), which the Rust crate tests through the operator call (halt_race_tests.rs,
# group_local_halt_tests.rs: the rig's `clear_halt`). The call itself is `clear_halt` of the groups package's operate.mojo
# (test_operate.mojo, test_halt_race_clears.mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Outcome, Phase, UpdateResult

from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import ServiceOps

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.halt_clear import Lifted, clear_standing, cleared, counted, lifted_entry, past_held


def _halt(node: String, target: String) raises -> Halt:
    return Halt(node.copy(), String("check"), version(target), Optional[UpdateResult](), HaltOrigin.HOOK)


def _standing(issued: UInt64) raises -> ServiceOps:
    """Marks whose generation is `issued` and in which `s1` has halted at 2.0."""
    var marks = ServiceOps()
    marks.halt_generation = issued
    marks.halt = Optional[Halt](_halt("s1", "2.0"))
    return marks^


def _ack(node: String, target: String) raises -> HaltAck:
    return HaltAck.of_halt(_halt(node, target))


# Proves: a generation counts up by one and stops at the greatest one instead of wrapping.
# Catches: a generation that wraps to 0 after the greatest, which would lift nobody's hold.
def test_a_generation_counts_up_and_saturates() raises:
    """A generation counts up by one and saturates."""
    assert_equal(counted(0), UInt64(1))
    assert_equal(counted(41), UInt64(42))
    assert_equal(counted(UInt64.max), UInt64.max)


# Proves: lifting a standing halt acknowledges its report and every report kept while it stood, one per host (a host's
# older acknowledgement is replaced), clears the kept reports and counts the generation; it answers the halt that stood.
# Catches: a clear that leaves a kept report standing (the halt would be raised again by the next heartbeat) or keeps two
# acknowledgements of one host.
def test_clearing_a_standing_halt_acknowledges_every_report_and_counts_the_generation() raises:
    """A clear acknowledges every report and counts the generation."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](_halt("d1", "2.0"))
    marks.halt_seen.append(_ack("d2", "2.0"))
    marks.halt_acked.append(_ack("d2", "1.0"))
    marks.halt_acked.append(_ack("d9", "1.0"))
    marks.halt_generation = 3
    var lifted = clear_standing(marks)
    assert_equal(lifted.value().node_id, "d1")
    assert_false(Bool(marks.halt))
    assert_equal(len(marks.halt_seen), 0)
    assert_equal(marks.halt_generation, UInt64(4))
    assert_equal(len(marks.halt_acked), 3)
    assert_equal(marks.halt_acked[0].node_id, "d9")
    assert_equal(marks.halt_acked[1].node_id, "d1")
    assert_equal(marks.halt_acked[2].node_id, "d2")
    assert_equal(marks.halt_acked[2].target, version("2.0"))


# Proves: with no halt standing a clear changes nothing and answers none.
# Catches: a clear of no halt that counts a generation.
def test_clearing_no_halt_changes_nothing() raises:
    """A clear of no halt changes nothing."""
    var marks = ServiceOps()
    marks.halt_generation = 5
    assert_false(Bool(clear_standing(marks)))
    assert_equal(marks.halt_generation, UInt64(5))


# Proves: a clear issues a generation one past both the last one issued and the one a host holds, so the host lifts its own
# halt; with no halt standing and a halt held by a host it still answers, and with neither it answers none.
# Catches: a clear that counts from its own generation alone (a host holding another coordinator's higher generation would
# never lift), and a clear of nothing that counts a generation.
def test_a_clear_issues_a_generation_past_the_one_a_host_holds() raises:
    """A clear issues a generation past the one a host holds."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](_halt("d1", "2.0"))
    marks.halt_generation = 2
    var lifted = past_held(marks, Optional[UInt64](7))
    assert_true(lifted.value().is_standing())
    assert_equal(marks.halt_generation, UInt64(8))
    var own = ServiceOps()
    own.halt_generation = 9
    var held = past_held(own, Optional[UInt64](4))
    assert_false(held.value().is_standing())
    assert_equal(own.halt_generation, UInt64(10))
    var none = ServiceOps()
    none.halt_generation = 9
    assert_false(Bool(past_held(none, Optional[UInt64]())))
    assert_equal(none.halt_generation, UInt64(9))


# Proves: the count of a clear, case by case: with no halt standing and no host holding one nothing is lifted and the
# generation stays; a standing halt alone counts one; a host's halt alone, under one at or below the generation issued, counts
# one too, and under one above it the generation is one past it; a standing halt with a host's halt above the generation is one
# past the host's; the greatest generation stays.
# Catches: a clear that counts from either number alone, or that counts a generation for a halt no one holds.
def test_a_clear_issues_one_past_the_generation_issued_and_the_one_held() raises:
    """A clear issues one past the generation issued and the one held."""
    var nothing = ServiceOps()
    nothing.halt_generation = 3
    assert_false(Bool(past_held(nothing, Optional[UInt64]())))
    assert_equal(nothing.halt_generation, UInt64(3))
    var alone = _standing(3)
    assert_true(past_held(alone, Optional[UInt64]()).value().is_standing())
    assert_equal(alone.halt_generation, UInt64(4))
    assert_false(Bool(alone.halt))
    var held = List[UInt64]()
    held.append(2)
    held.append(3)
    held.append(15)
    var issued = List[UInt64]()
    issued.append(4)
    issued.append(4)
    issued.append(16)
    for i in range(len(held)):
        var marks = ServiceOps()
        marks.halt_generation = 3
        assert_false(past_held(marks, Optional[UInt64](held[i])).value().is_standing())
        assert_equal(marks.halt_generation, issued[i])
    var both = _standing(3)
    assert_true(past_held(both, Optional[UInt64](15)).value().is_standing())
    assert_equal(both.halt_generation, UInt64(16))
    var top = ServiceOps()
    top.halt_generation = 3
    _ = past_held(top, Optional[UInt64](UInt64.max))
    assert_equal(top.halt_generation, UInt64.max)


# Proves: the entry of a clear is `clear_halt` by the actor, for the service, naming the host that raised the halt (none for
# an operator's halt), the group and the reason.
# Catches: an entry that names a host for an operator's halt, or loses the group.
def test_the_entry_of_a_clear_names_the_host_and_the_group() raises:
    """The entry of a clear names the host and the group."""
    var group = Optional[GroupName](GroupName(_checked="web-farm"))
    var hook = cleared(Named("alice"), String("web"), group, _halt("d1", "2.0"), String("why"))
    assert_equal(hook.action, "clear_halt")
    assert_equal(hook.by, "alice")
    assert_equal(hook.service.value(), "web")
    assert_equal(hook.node_id.value(), "d1")
    assert_equal(hook.host_group.value(), "web-farm")
    assert_equal(hook.reason.value(), "why")
    var operator = Halt(String(), String("operator"), version("2.0"), Optional[UpdateResult](), HaltOrigin.OPERATOR)
    var by_operator = cleared(Named("alice"), String("web"), Optional[GroupName](), operator, String("why"))
    assert_false(Bool(by_operator.node_id))
    assert_false(Bool(by_operator.host_group))


# Proves: the entry of what was lifted names the host of a halt that stood, and none when only hosts held halts of their
# own.
# Catches: an entry that names a host for halts only hosts held.
def test_the_entry_of_a_lift_names_a_host_only_for_a_halt_that_stood() raises:
    """The entry of a lift names a host only for a halt that stood."""
    var stood = lifted_entry(Named("coordinator"), String("web"), Optional[GroupName](), Lifted(Optional[Halt](_halt("d1", "2.0"))), String("r"))
    assert_equal(stood.node_id.value(), "d1")
    var held = lifted_entry(Named("coordinator"), String("web"), Optional[GroupName](GroupName(_checked="g1")), Lifted(Optional[Halt]()), String("r"))
    assert_false(Bool(held.node_id))
    assert_equal(held.host_group.value(), "g1")
    assert_equal(held.action, "clear_halt")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
