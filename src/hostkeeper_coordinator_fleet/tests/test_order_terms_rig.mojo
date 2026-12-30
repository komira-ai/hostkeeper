# =============================================================================
# test_order_terms_rig.mojo -- the terms of an update over a coordinator answering heartbeats (order_terms.mojo, heartbeat.mojo).
# =============================================================================
#
# The port of the rig tests of crates/hostkeeper-coordinator/src/order_terms_tests.rs: an_order_v1_agent_is_sent_the_terms_of_the_order_as_exact_bytes,
# an_agent_without_order_v1_is_sent_the_bytes_it_always_was, no_release_means_no_order_for_any_agent_and_no_slot,
# a_reordered_update_after_a_verdict_is_sent_the_next_try, a_resent_order_keeps_its_try_until_the_host_reports_a_verdict,
# an_order_v1_agent_is_not_the_legacy_service_and_its_entry_naming_it_is_ordered and
# a_plain_agent_is_still_answered_about_the_legacy_service_by_its_top_level, the answers compared as the exact bytes the JSON
# route and the typed route send (`write_text` of the answer's JSON). The two tests of the terms alone are test_order_terms.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Heartbeat, ORDER_FEATURE, OrderId, Outcome, ServiceBeat, UpdateResult

from hostkeeper_coordinator_store._json import write_text

from hostkeeper_decide.consts import TARGET_FEATURE
from hostkeeper_decide.testing import beat, digest, version

from hostkeeper_coordinator_fleet.features import FEATURES, sends
from hostkeeper_coordinator_fleet.heartbeat import HeartbeatRefused
from hostkeeper_coordinator_fleet.testing import (
    WEB,
    Rig,
    beat_of,
    heartbeat_native_typed,
    rig_of,
    runs,
    web_db_services,
    web_rig,
    who,
)
from hostkeeper_coordinator_fleet.testing_calls import json_answer, set_plain, set_without_release

comptime WEB_ORDER: StaticString = "update-33e0fe2c5f9ee4b0e0ab882467d70d38"
"""The order id of `web` at 2.0: `update-` and the first 32 hex characters of the SHA-256 of `web`, a newline and `2.0`."""


def _agent(features: List[String], running: String, last: Optional[UpdateResult]) raises -> Heartbeat:
    """A heartbeat of an agent that announced `features` and `target-v1` and runs `running` of `web`, with `last` as the last
    update it reports of `web`."""
    var one = runs(String(WEB), running)
    one.last_update = last.copy()
    var all = features.copy()
    all.append(String(TARGET_FEATURE))
    var services = List[ServiceBeat]()
    services.append(one^)
    return beat_of(all, services^)


def _order_v1() -> List[String]:
    var out = List[String]()
    out.append(String(ORDER_FEATURE))
    return out^


def _none() -> List[String]:
    return List[String]()


def _bytes(mut rig: Rig, host: String, var b: Heartbeat) raises -> String:
    """The answer to `host`'s heartbeat as the bytes a transport that carries typed orders sends."""
    var made = heartbeat_native_typed(rig, who(host, String("daemon")), b^)
    return write_text(made.answer.to_json())


def _legacy_rig() raises -> Rig:
    """A rig whose legacy service is `web`, past its quiet start."""
    var rig = rig_of(web_db_services(), Optional[String](String(WEB)))
    rig.at(2_100)
    return rig^


def _verdict(id: String, n: Optional[UInt64]) raises -> UpdateResult:
    """A verdict of the order `id` at try `n`, which ended `Succeeded`."""
    var result = UpdateResult(version("2.0"), Outcome.SUCCEEDED)
    result.order_id = OrderId.parse(id)
    result.order_try = n
    return result^


def _with_terms(n: Int) -> String:
    """The update answer an agent that announced `order-v1` is sent for `web` at 2.0, try `n`."""
    return String(
        '{"reply":"update","service":"web","version":"2.0","order_id":"',
        String(WEB_ORDER),
        '","order_try":',
        n,
        ',"package_digest":"',
        digest(1),
        '","features":["order-v1","target-v1"]}',
    )


# Proves: an `order-v1` agent is sent the order id, the try and the package digest of the version right after the reply's keys
# and before `features`, as exact bytes; the coordinator advertises the feature and gates the three fields on it.
# Catches: terms missing from the answer, misplaced, or taken from the wrong version's digest; a feature that is gated but not
# advertised.
def test_an_order_v1_agent_is_sent_the_terms_of_the_order_as_exact_bytes() raises:
    """An `order-v1` agent is sent the terms of the order as exact bytes."""
    var rig = web_rig()
    assert_equal(
        _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]())),
        '{"reply":"nothing","features":["order-v1","target-v1"]}',
    )
    set_plain(rig, String(WEB), String("2.0"), 1)
    assert_equal(
        _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]())), _with_terms(1)
    )
    var advertised = False
    var all = FEATURES()
    for i in range(len(all)):
        if all[i] == String(ORDER_FEATURE):
            advertised = True
    assert_true(advertised)
    var agreed = Optional[List[String]](_order_v1())
    var fields = List[String]()
    fields.append(String("order_id"))
    fields.append(String("order_try"))
    fields.append(String("package_digest"))
    for i in range(len(fields)):
        assert_true(sends(fields[i], agreed))
        assert_false(sends(fields[i], Optional[List[String]]()))


# Proves: an agent that did not announce `order-v1` is answered with the bytes of the same state as before this feature: no
# terms, with or without other features; and the JSON route, which carries no order, answers every agent `nothing`.
# Catches: terms sent to an agent whose strict reader refuses an unknown field, and an order on the JSON route.
def test_an_agent_without_order_v1_is_sent_the_bytes_it_always_was() raises:
    """An agent without `order-v1` is sent the bytes it always was."""
    var rig = web_rig()
    var hosts = List[String]()
    hosts.append(String("d1"))
    hosts.append(String("d2"))
    for i in range(len(hosts)):
        _ = _bytes(rig, hosts[i], _agent(_none(), String("1.0"), Optional[UpdateResult]()))
    set_plain(rig, String(WEB), String("2.0"), 1)
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), String("1.0")))
    assert_equal(
        json_answer(rig, String("d1"), String("daemon"), beat_of(_none(), services^)), '{"reply":"nothing"}'
    )
    # Another rig: the one slot of `web` is d1's in this one.
    var other = web_rig()
    var halting = List[String]()
    halting.append(String("halt-v1"))
    _ = _bytes(other, String("d2"), _agent(halting, String("1.0"), Optional[UpdateResult]()))
    set_plain(other, String(WEB), String("2.0"), 1)
    var featured = _bytes(other, String("d2"), _agent(halting, String("1.0"), Optional[UpdateResult]()))
    assert_true(
        featured.startswith('{"reply":"update","service":"web","version":"2.0","features":'), featured
    )
    assert_false("order_" in featured)
    assert_false("package_digest" in featured)


# Proves: a version with no release kept is ordered to no agent, whatever it announced, and takes no slot: a plain agent on the
# same role is told nothing either.
# Catches: an order with no entry sent to an agent that needs one; a slot taken by an order that was not sent.
def test_no_release_means_no_order_for_any_agent_and_no_slot() raises:
    """No release means no order for any agent and no slot."""
    var rig = web_rig()
    _ = _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]()))
    _ = _bytes(rig, String("d2"), _agent(_none(), String("1.0"), Optional[UpdateResult]()))
    set_without_release(rig, String(WEB), String("2.0"))

    assert_equal(
        _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]())),
        '{"reply":"nothing","features":["order-v1","target-v1"]}',
    )
    assert_equal(
        _bytes(rig, String("d2"), _agent(_none(), String("1.0"), Optional[UpdateResult]())),
        '{"reply":"nothing","features":["target-v1"]}',
    )
    # A release for the version orders at once: no slot was taken by the orders not sent.
    set_plain(rig, String(WEB), String("2.0"), 1)
    assert_equal(
        _bytes(rig, String("d2"), _agent(_none(), String("1.0"), Optional[UpdateResult]())),
        '{"reply":"update","service":"web","version":"2.0","features":["target-v1"]}',
    )


# Proves: a host that reported a verdict of try 1 of this order id is sent try 2 when the order is given again; a verdict of
# another order of the service (an install, an earlier update) at try 7 raises it to 8, since the daemon keys tries per service
# (design 8.3).
# Catches: a try that never rises (the verdict would be counted as a replay), one that restarts at 1 after another order's
# verdict (the daemon refuses it `try_conflict` or `stale_try`), and one that restarts at 1 after a coordinator restart.
def test_a_reordered_update_after_a_verdict_is_sent_the_next_try() raises:
    """A reordered update after a verdict is sent the next try."""
    var rig = web_rig()
    _ = _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]()))
    set_plain(rig, String(WEB), String("2.0"), 1)

    assert_equal(
        _bytes(
            rig,
            String("d1"),
            _agent(_order_v1(), String("1.0"), Optional[UpdateResult](_verdict(String(WEB_ORDER), Optional[UInt64](1)))),
        ),
        _with_terms(2),
    )
    assert_equal(
        _bytes(
            rig,
            String("d1"),
            _agent(_order_v1(), String("1.0"), Optional[UpdateResult](_verdict(String(WEB_ORDER), Optional[UInt64](4)))),
        ),
        _with_terms(5),
    )
    assert_equal(
        _bytes(
            rig,
            String("d1"),
            _agent(
                _order_v1(),
                String("1.0"),
                Optional[UpdateResult](_verdict(String("update-someone-else"), Optional[UInt64](7))),
            ),
        ),
        _with_terms(8),
    )

    # A coordinator that restarted remembers no tries: the host's word is what counts.
    rig.restart()
    rig.at(2_100)
    assert_equal(
        _bytes(
            rig,
            String("d1"),
            _agent(_order_v1(), String("1.0"), Optional[UpdateResult](_verdict(String(WEB_ORDER), Optional[UInt64](1)))),
        ),
        _with_terms(2),
    )


# Proves: an order that is sent again before the host reported a verdict keeps its try.
# Catches: a try that counts the answers instead of the verdicts.
def test_a_resent_order_keeps_its_try_until_the_host_reports_a_verdict() raises:
    """A resent order keeps its try until the host reports a verdict."""
    var rig = web_rig()
    _ = _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]()))
    set_plain(rig, String(WEB), String("2.0"), 1)
    for _ in range(3):
        assert_equal(
            _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]())), _with_terms(1)
        )


# Proves: with a legacy service set, an `order-v1` agent's top level is not the legacy service: a heartbeat with no `services`
# is refused, and its `services` entry naming the legacy service is ordered with the service named.
# Catches: the top level of a daemon counted as the legacy service's state, and an update that does not name its service (the
# daemon would update the wrong thing).
def test_an_order_v1_agent_is_not_the_legacy_service_and_its_entry_naming_it_is_ordered() raises:
    """An `order-v1` agent is not the legacy service and its entry naming it is ordered."""
    var rig = _legacy_rig()
    var bare = _agent(_order_v1(), String("1.0"), Optional[UpdateResult]())
    bare.services = Optional[List[ServiceBeat]]()
    var refused = False
    try:
        _ = json_answer(rig, String("d1"), String("daemon"), bare^)
    except _:
        refused = True
    assert_true(refused)

    _ = _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]()))
    set_plain(rig, String(WEB), String("2.0"), 1)
    assert_equal(
        _bytes(rig, String("d1"), _agent(_order_v1(), String("1.0"), Optional[UpdateResult]())), _with_terms(1)
    )


# Proves: with a legacy service set, an agent that did not announce `order-v1` is still answered about the legacy service,
# whose state is its top level, without a service name or terms.
# Catches: a legacy agent's answer changed by the feature.
def test_a_plain_agent_is_still_answered_about_the_legacy_service_by_its_top_level() raises:
    """A plain agent is still answered about the legacy service by its top level."""
    var rig = _legacy_rig()
    var target = List[String]()
    target.append(String(TARGET_FEATURE))
    _ = _bytes(rig, String("d2"), beat_of(target, List[ServiceBeat]()))
    set_plain(rig, String(WEB), String("2.0"), 1)
    assert_equal(
        _bytes(rig, String("d2"), beat_of(target, List[ServiceBeat]())),
        '{"reply":"update","version":"2.0","features":["target-v1"]}',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
