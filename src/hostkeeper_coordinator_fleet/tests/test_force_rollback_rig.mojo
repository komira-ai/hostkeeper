# =============================================================================
# test_force_rollback_rig.mojo -- the update to a version below the one a host runs, as the order a coordinator answers with.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/force_rollback_tests.rs: the six tests run a coordinator and read the reply and
# the typed order of a heartbeat. The function-level halves of the rule (`below_running`, `rolls_back`) are test_force_rollback.mojo's.
#
# Differences from the Rust: an operator's hold is made by `hold_host` and `unhold_host` of testing_calls (the change the hold
# call makes of the ops state), and the entry of an order is compared by being present: its content is test_orders.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import OrderId, Outcome, ServiceBeat, ServiceReply, Token, UpdateResult

from hostkeeper_decide.decide_types import Gate, Skip, Why
from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.order_terms import order_id_text
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import WEB, Rig, beat_of, runs, set_native, web_rig
from hostkeeper_coordinator_fleet.testing_calls import (
    force_rollback_daemon,
    hold_host,
    ask_typed,
    unhold_host,
    why_of,
)


def _set(rig: Rig, to: String, n: Int) raises:
    """CI sets `web` to `to`, with the package digest `n` registered."""
    set_native(rig, String(WEB), String('{"version":"', to, '","min_up":{"storage":0,"frontend":0}}'), n)


def _told(mut rig: Rig, features: List[String], var services: List[ServiceBeat]) raises -> Tuple[ServiceReply, Optional[Order]]:
    """The reply and the typed order a daemon announcing `features` that runs `services` is answered with."""
    var made = ask_typed(rig, String("d1"), String("daemon"), beat_of(features, services^))
    return (made.reply.copy(), made.order.copy())


def _running(running: String) raises -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), running))
    return out^


def _without_feature() -> List[String]:
    var out = List[String]()
    var all = force_rollback_daemon()
    for i in range(len(all) - 1):
        out.append(all[i].copy())
    return out^


def _is_rollback(order: Optional[Order], to: String, n: Int) raises -> Bool:
    """Whether `order` is the rollback of `web` to `to`, whose package is `digest(n)`, at the first try, with the terms an
    update to `to` carries."""
    if not order:
        return False
    var o = order.value().copy()
    return (
        o.kind == Order.FORCE_ROLLBACK
        and o.service == String(WEB)
        and o.version.value() == version(to)
        and o.digest == digest(n)
        and not o.index_digest
        and o.order_id == order_id_text(String(WEB), version(to))
        and o.order_try == 1
        and Bool(o.target)
    )


def _is_update_reply(reply: ServiceReply, to: String) raises -> Bool:
    return reply == ServiceReply.update(Optional[String](String(WEB)), version(to))


# Proves: a host that runs web 2.0 and whose daemon announced `force-rollback-v1` is ordered the desired version set back to 1.0
# as a `force_rollback` with the terms of the update to 1.0 (its id, try, digest and entry), and the protobuf order carries each
# of those fields in its `force_rollback`.
# Catches: a desired version set back sent as an `update`, which the daemon refuses `below_running`; the rollback's terms or its
# protobuf verb differing from the update's.
def test_a_desired_version_below_the_running_one_goes_as_a_force_rollback() raises:
    """A desired version below the running one goes as a force rollback."""
    var rig = web_rig()
    _set(rig, String("1.0"), 7)
    var told = _told(rig, force_rollback_daemon(), _running(String("2.0")))
    assert_true(_is_update_reply(told[0], String("1.0")))
    assert_true(_is_rollback(told[1], String("1.0"), 7))
    var sent = told[1].value().to_proto()
    assert_equal(sent.order_id, order_id_text(String(WEB), version("1.0")))
    assert_equal(sent.try_, 1)
    assert_equal(sent._oneof0_case, 3)
    var verb = sent.force_rollback.value().copy()
    assert_equal(verb.service, String(WEB))
    assert_equal(verb.version, "1.0")
    assert_equal(verb.package_digest, digest(7))
    assert_equal(verb.index_digest, "")
    assert_true(Bool(verb.target))


# Proves: two builds of one release are told apart as the daemon tells them apart: a host that runs 1.0+b2 is ordered 1.0+b1 as a
# `force_rollback`, and one that runs 1.0+b1 is ordered 1.0+b2 as an `update`.
# Catches: the downgrade judged by the release numbers alone, which call the two builds the same release.
def test_a_lower_build_of_the_same_release_is_a_rollback() raises:
    """A lower build of the same release is a rollback."""
    var lower = web_rig()
    _set(lower, String("1.0+b1"), 7)
    var down = _told(lower, force_rollback_daemon(), _running(String("1.0+b2")))
    assert_true(_is_rollback(down[1], String("1.0+b1"), 7))
    var higher = web_rig()
    _set(higher, String("1.0+b2"), 8)
    var up = _told(higher, force_rollback_daemon(), _running(String("1.0+b1")))
    assert_true(Bool(up[1]))
    assert_equal(up[1].value().kind, Order.UPDATE)
    assert_true(up[1].value().version.value() == version("1.0+b2"))


# Proves: a host whose daemon announced `force-rollback-v1` and runs a version below the desired one is ordered an `update`, at
# its first try, not a rollback.
# Catches: every order to a daemon that takes the rollback sent as one.
def test_an_update_above_the_running_version_stays_an_update() raises:
    """An update above the running version stays an update."""
    var rig = web_rig()
    _set(rig, String("2.0"), 7)
    var told = _told(rig, force_rollback_daemon(), _running(String("1.0")))
    assert_true(_is_update_reply(told[0], String("2.0")))
    assert_true(Bool(told[1]))
    assert_equal(told[1].value().kind, Order.UPDATE)
    assert_true(told[1].value().version.value() == version("2.0"))
    assert_equal(told[1].value().order_try, 1)


# Proves: a host that runs web 2.0 and whose daemon has not announced `force-rollback-v1` is ordered nothing for the desired
# version set back to 1.0, the gate says why (`unsupported`), and its next heartbeat that announces the feature is ordered the
# `force_rollback`.
# Catches: the rollback sent as an `update` to a daemon that does not take the `force_rollback`, which refuses it `below_running`
# and is then left on the newer version for good.
def test_a_daemon_that_does_not_take_a_rollback_is_ordered_none_until_it_does() raises:
    """A daemon that does not take a rollback is ordered none until it does."""
    var rig = web_rig()
    _set(rig, String("1.0"), 7)
    var without = _told(rig, _without_feature(), _running(String("2.0")))
    assert_true(without[0] == ServiceReply.nothing())
    assert_false(Bool(without[1]))
    var why = why_of(rig, String(WEB), String("d1"))
    assert_true(Bool(why))
    assert_true(why.value() == Why.skip(Skip.UNSUPPORTED))
    var taking = _told(rig, force_rollback_daemon(), _running(String("2.0")))
    assert_true(_is_update_reply(taking[0], String("1.0")))
    assert_true(_is_rollback(taking[1], String("1.0"), 7))


# Proves: an operator's hold of the host holds its rollback as it holds an update: the held host is ordered nothing and the gate
# says `held`; released, it is ordered the `force_rollback`.
# Catches: a rollback that goes past the rules of the update plan, so that holding some hosts back does not keep them from being
# rolled back with the rest.
def test_a_held_host_is_ordered_no_rollback_until_it_is_released() raises:
    """A held host is ordered no rollback until it is released."""
    var rig = web_rig()
    _set(rig, String("1.0"), 7)
    hold_host(rig, String(WEB), String("d1"))
    var held = _told(rig, force_rollback_daemon(), _running(String("2.0")))
    assert_true(held[0] == ServiceReply.nothing())
    assert_false(Bool(held[1]))
    var why = why_of(rig, String(WEB), String("d1"))
    assert_true(Bool(why))
    assert_true(why.value() == Why.gate(Gate.HELD))
    unhold_host(rig, String(WEB), String("d1"))
    var freed = _told(rig, force_rollback_daemon(), _running(String("2.0")))
    assert_true(_is_update_reply(freed[0], String("1.0")))
    assert_true(_is_rollback(freed[1], String("1.0"), 7))


def _refused(reason: String) raises -> List[ServiceBeat]:
    """`web` at 2.0 whose last update, to the desired 1.0, failed with `reason` as the order of that version."""
    var one = runs(String(WEB), String("2.0"))
    var verdict = UpdateResult(version("1.0"), Outcome.FAILED)
    verdict.reason = Token.parse(reason)
    verdict.order_id = OrderId.parse(order_id_text(String(WEB), version("1.0")))
    verdict.order_try = Optional[UInt64](UInt64(1))
    one.last_update = Optional[UpdateResult](verdict^)
    var out = List[ServiceBeat]()
    out.append(one^)
    return out^


# Proves: a host that reports the desired 1.0 failed with `below_running` (the daemon's answer to an `update` an earlier coordinator
# sent) while it runs 2.0 is ordered the `force_rollback` at the second try; the same failure with any other reason holds it,
# told `failed_here`, as any failed update does.
# Catches: a host left on the newer version for good by the refusal of the `update` it was sent before; and a real failure of the
# rollback ordered again.
def test_a_refusal_below_running_does_not_hold_the_rollback_and_another_failure_does() raises:
    """A refusal below running does not hold the rollback and another failure does."""
    var below = web_rig()
    _set(below, String("1.0"), 7)
    var told = _told(below, force_rollback_daemon(), _refused(String("below_running")))
    assert_true(Bool(told[1]))
    assert_equal(told[1].value().kind, Order.FORCE_ROLLBACK)
    assert_equal(told[1].value().order_try, 2)
    var failed = web_rig()
    _set(failed, String("1.0"), 7)
    var again = _told(failed, force_rollback_daemon(), _refused(String("verify_failed")))
    assert_true(again[0] == ServiceReply.nothing())
    assert_false(Bool(again[1]))
    var why = why_of(failed, String(WEB), String("d1"))
    assert_true(Bool(why))
    assert_true(why.value() == Why.skip(Skip.FAILED_HERE))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
