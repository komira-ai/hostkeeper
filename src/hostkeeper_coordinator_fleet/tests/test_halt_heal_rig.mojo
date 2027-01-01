# =============================================================================
# test_halt_heal_rig.mojo -- the repair update of a halted host, as the reply and the order of a heartbeat.
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/halt_heal_tests.rs that need the fleet package alone:
# a_halt_is_retried_once_when_a_newer_version_is_desired (without its read of `Releases.Status`),
# a_host_that_holds_its_own_halt_too_lifts_it_and_is_ordered_the_newer_version and
# a_host_that_holds_only_its_own_halt_is_sent_a_generation_once
# (the operator's `clear_halt` is made by `clear_halt_as_operator` of testing_calls). The rule of the retry, one test each, is
# test_halt_heal.mojo's.
#
# Not ported here: a_host_whose_own_halt_is_not_known_to_be_older_is_not_retried,
# a_generation_that_cannot_count_further_is_not_retried,
# a_halt_with_a_report_not_older_than_the_desired_version_stands, an_operator_halt_is_not_retried,
# a_held_host_is_not_retried_until_the_hold_is_lifted, a_host_that_is_updating_or_not_counted_is_not_retried,
# a_halt_is_not_healed_in_the_quiet_start (as test_a_halt_is_not_healed_in_the_quiet_start_or_with_nothing_desired) and
# the_legacy_service_is_retried_and_a_write_that_fails_leaves_the_halt: each is asserted at the decision in test_halt_heal.mojo,
# and asserts no reply the rule does not. Ported elsewhere: the groups package's test_group_self_heal.mojo has
# a_group_that_paused_self_healing_is_not_retried_until_it_resumes over its host groups, and test_halt_heal_repair.mojo has
# a_failed_repair_force_is_audited_and_the_host_is_then_ordered_the_update.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Health, LocalHalt, Outcome, Phase, ServiceBeat, Token, UpdateResult

from hostkeeper_coordinator_store.halts import Halt
from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import WEB, Rig, beat_of, runs, web_rig
from hostkeeper_coordinator_fleet.testing_calls import (
    Told,
    ask_typed,
    clear_halt_as_operator,
    entries,
    installer,
    marks_of_service,
    set_web,
)

comptime RETRIED: StaticString = "retried once by a force: 0.3.225 is desired, newer than 0.3.224, at which the host halted"
"""The reason of the retry of 0.3.224 by 0.3.225, forced."""


def _halting(running: String, target: String, generation: Optional[UInt64]) raises -> ServiceBeat:
    """web as the host reports it running `running`, healthy, its update to `target` halted (`not_ready`); holding a halt of
    its own under `generation`, when it holds one."""
    var one = runs(String(WEB), running)
    var last = UpdateResult(version(target), Outcome.FAILED)
    last.phase = Optional[Phase](Phase.HALT)
    last.reason = Token.parse(String("not_ready"))
    one.last_update = Optional[UpdateResult](last^)
    if generation:
        one.local_halt = Optional[LocalHalt](
            LocalHalt(Token.parse(String("not_ready")), generation.value(), Optional[UInt64]())
        )
    return one^


def _answer(mut rig: Rig, var services: List[ServiceBeat]) raises -> Told:
    """The reply, the order and the generations told for a heartbeat of d1."""
    return ask_typed(rig, String("d1"), String("daemon"), beat_of(installer(), services^))


def _one(var beat: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(beat^)
    return out^


def _generation(rig: Rig) -> UInt64:
    return rig.core.ops.state().halt_generation_in(Optional[GroupName](), String(WEB))


def _halt_of(rig: Rig) -> Optional[Halt]:
    return marks_of_service(rig, String(WEB)).halt.copy()


def _updates_to(order: Optional[Order], to: String) -> Bool:
    """Whether `order` is the update of web to `to`."""
    return Bool(order) and order.value().kind == Order.UPDATE and order.value().version.value().as_str() == to


def _repairs_to(order: Optional[Order], to: String) -> Bool:
    """Whether `order` is the repair force of web to `to`."""
    return (
        Bool(order)
        and order.value().kind == Order.FORCE
        and order.value().version.value().as_str() == to
        and order.value().order_id.startswith("repair-")
    )


def _halted_with(generation: Optional[UInt64]) raises -> Rig:
    """A rig whose d1 halted its update of web to 0.3.224 (reporting what `_halting` says with `generation`), with 0.3.225
    desired after it."""
    var rig = web_rig()
    set_web(rig, String("0.3.224"), 7)
    var told = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), generation)))
    assert_false(Bool(told.order))
    assert_true(Bool(_halt_of(rig)))
    assert_equal(_halt_of(rig).value().node_id, "d1")
    set_web(rig, String("0.3.225"), 8)
    return rig^


# Proves: the incident of a host whose rollback halted (`not_ready`, a hook's halt) at 0.3.224: once 0.3.225 is desired the next
# heartbeat's reply clears the halt with no operator call, as one `clear_halt` by the coordinator naming the host, with the reason that
# says what is retried and why, the generation counts, and the host is forced to 0.3.225 in the same reply; then the host halts at
# 0.3.225 too, and that halt stands for an operator: it is not retried again, and nothing more is audited.
# Catches: a halt that outlives the release that could repair it and holds the host until an operator's `clear_halt`, or one that is
# retried at every release and every heartbeat.
def test_a_halt_is_retried_once_when_a_newer_version_is_desired() raises:
    """A halt is retried once when a newer version is desired."""
    var rig = _halted_with(Optional[UInt64]())
    assert_equal(_generation(rig), 0)

    var told = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64]())))
    assert_false(Bool(_halt_of(rig)))
    assert_equal(_generation(rig), 1)
    assert_equal(told.halts.get(String(WEB)).value(), 1)
    assert_true(_repairs_to(told.order, String("0.3.225")))
    var cleared = entries(rig, String("clear_halt"))
    assert_equal(len(cleared), 1)
    assert_equal(cleared[0].by, "coordinator")
    assert_equal(cleared[0].service.value(), String(WEB))
    assert_equal(cleared[0].node_id.value(), "d1")
    assert_equal(cleared[0].reason.value(), String(RETRIED))

    # The newer release halts as well: its report is of the desired version, so it stands.
    for _ in range(2):
        var again = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.225"), Optional[UInt64]())))
        assert_false(Bool(again.order))
        var standing = _halt_of(rig)
        assert_true(Bool(standing))
        assert_equal(standing.value().target.as_str(), "0.3.225")
    assert_equal(_generation(rig), 1)
    assert_equal(len(entries(rig, String("clear_halt"))), 1)
    assert_equal(len(entries(rig, String("halt"))), 2)


# Proves: a host that holds a halt of its own as well as the coordinator's (the incident's: generation 5 held, a hook's halt raised by
# its report) is retried the same: the clear issues a generation past the one it holds, which the reply carries so that it lifts its own
# halt, the host is forced to 0.3.225 in that reply with that generation, and a halt of its own at 0.3.225, under the generation it was
# told, stands.
# Catches: a clear that counts from the coordinator's last generation alone, which the host never lifts under.
def test_a_host_that_holds_its_own_halt_too_lifts_it_and_is_ordered_the_newer_version() raises:
    """A host that holds its own halt too lifts it and is ordered the newer version."""
    var rig = _halted_with(Optional[UInt64](UInt64(5)))

    var told = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64](UInt64(5)))))
    assert_false(Bool(_halt_of(rig)))
    assert_equal(_generation(rig), 6)
    assert_equal(told.halts.get(String(WEB)).value(), 6)
    assert_true(_repairs_to(told.order, String("0.3.225")))
    assert_equal(told.order.value().halt_generation, 6)  # the force lifts the halt it holds
    assert_equal(len(entries(rig, String("clear_halt"))), 1)

    var next = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64]())))
    assert_true(_updates_to(next.order, String("0.3.225")))

    var halted = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.225"), Optional[UInt64](UInt64(6)))))
    assert_false(Bool(halted.order))
    assert_true(Bool(_halt_of(rig)))
    var last = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.225"), Optional[UInt64](UInt64(6)))))
    assert_equal(last.halts.get(String(WEB)).value(), 6)
    assert_equal(_generation(rig), 6)
    assert_equal(len(entries(rig, String("clear_halt"))), 1)


# Proves: a host that holds a halt of its own only (the coordinator's was cleared by an operator, and the host halted again under the
# generation issued) is retried when a newer version is desired: the generation issued is one past the one it holds, audited
# `clear_halt` by the coordinator naming the host and no other halt, and the force of the newer version carries it; a second heartbeat
# before it has lifted does not issue another generation, and when it has lifted it is ordered the newer version.
# Catches: a retry that needs the coordinator's halt, or one that counts a generation at every heartbeat for as long as the host has
# not lifted.
def test_a_host_that_holds_only_its_own_halt_is_sent_a_generation_once() raises:
    """A host that holds only its own halt is sent a generation once."""
    var rig = web_rig()
    set_web(rig, String("0.3.224"), 7)
    _ = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64]())))
    _ = clear_halt_as_operator(rig, String(WEB), String("looked"))
    assert_equal(_generation(rig), 1)
    # The host halts again under the generation it was told, the report an operator cleared.
    _ = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64](UInt64(1)))))
    assert_false(Bool(_halt_of(rig)))
    assert_equal(len(entries(rig, String("clear_halt"))), 1)

    set_web(rig, String("0.3.225"), 8)
    var told = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64](UInt64(1)))))
    assert_equal(_generation(rig), 2)
    assert_equal(told.halts.get(String(WEB)).value(), 2)
    assert_true(_repairs_to(told.order, String("0.3.225")))
    assert_equal(told.order.value().halt_generation, 2)
    var cleared = entries(rig, String("clear_halt"))
    assert_equal(len(cleared), 2)
    assert_equal(cleared[1].by, "coordinator")
    assert_equal(cleared[1].node_id.value(), "d1")
    assert_equal(cleared[1].reason.value(), String(RETRIED))

    _ = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64](UInt64(1)))))
    assert_equal(_generation(rig), 2)
    assert_equal(len(entries(rig, String("clear_halt"))), 2)

    var lifted = _answer(rig, _one(_halting(String("0.3.223"), String("0.3.224"), Optional[UInt64]())))
    assert_true(_updates_to(lifted.order, String("0.3.225")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
