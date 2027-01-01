# =============================================================================
# test_service_health.mojo -- what the hosts say of their services, heard from their gRPC heartbeats: kept as each host's last
# word, and the second each service became unhealthy written to the store once and removed when it is no longer; the contract the
# memory store keeps.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/service_health_tests.rs: the_memory_store_keeps_the_contract,
# a_services_word_is_kept_whole_and_an_update_is_not_unhealthy,
# a_service_is_written_when_it_becomes_unhealthy_and_removed_when_it_is_not and a_store_that_fails_is_written_by_the_next_heartbeat.
#
# Not ported: an_observation_reads_the_heard_hosts_services_and_survives_an_unreadable_store (it reads `health_facts`) and
# alerts_list_raises_an_outage_of_a_group_once (it reads `Alerts.List`), which are step H12's, with the alerts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_coordinator_fleet.testing import who

from hostkeeper_coordinator_groups.service_health import MemoryUnhealthy, ServiceSaid, UnhealthyStore
from hostkeeper_coordinator_groups.service_health_hear import hear_services, hear_services_in
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_service_health import (
    Failing,
    beat,
    conformance,
    held_text,
    not_placeable,
    since_text,
)


def _beats(*of: ProtoServiceBeat) -> List[ProtoServiceBeat]:
    var out = List[ProtoServiceBeat]()
    for one in of:
        out.append(one.copy())
    return out^


# Proves: the memory store keeps the contract every store of the seconds keeps.
# Catches: a second beginning that moves the second forward, which would never let an unhealthy service reach its threshold, and an
# end that leaves the service, or ends another.
def test_the_memory_store_keeps_the_contract() raises:
    var store = MemoryUnhealthy()
    conformance(store, store, store)


# Proves: a heartbeat's word of a service is kept whole as the host's last (health, reason, body, restarts, and whether it is
# updating); a service is counted unhealthy only when it is unhealthy and neither updating nor waiting for its promotion.
# Catches: a word that drops the body or the restarts the alerts print, and an update's window counted as an outage.
def test_a_services_word_is_kept_whole_and_an_update_is_not_unhealthy() raises:
    var said = ServiceSaid.of(not_placeable())
    var want = ServiceSaid(
        ProtoHealth.HEALTH_UNHEALTHY,
        Optional[String]("health_url_status"),
        Optional[String]("503 not placeable: memory short"),
        Optional[ServiceRestarts](ServiceRestarts(89, 7, "exit-code", Optional[Int32](Int32(1)))),
        False,
    )
    assert_true(said == want)
    assert_true(said.counts_unhealthy())
    var updating = not_placeable()
    updating.updating = Optional[String]("2.0")
    var waiting = not_placeable()
    waiting.promotion_pending = True
    var moving = _beats(updating, waiting)
    for i in range(len(moving)):
        var one = ServiceSaid.of(moving[i])
        assert_true(one.moving)
        assert_false(one.counts_unhealthy())
    assert_false(ServiceSaid.of(beat("js-agent", ProtoHealth.HEALTH_HEALTHY)).counts_unhealthy())
    var unlike = want.copy()
    unlike.restarts = Optional[ServiceRestarts]()
    assert_false(said == unlike)


# Proves: the first heartbeat that says a service is unhealthy writes the second it was heard, the next ones leave that second, a
# healthy heartbeat removes it, a heartbeat that no longer lists the service removes it, and an update's heartbeat removes it; each
# heartbeat is kept as the host's last word, and a host that is gone is forgotten.
# Catches: a second moved forward by every heartbeat (the alert would never be raised), a second that outlives the recovery (the
# next blip would be raised at once), and a removed service whose second stays.
def test_a_service_is_written_when_it_becomes_unhealthy_and_removed_when_it_is_not() raises:
    var rig = GroupsRig()
    rig.at(2000)
    var now = rig.c.core.ops.unix_now()
    var d1 = who("d1", "daemon")
    var store = rig.c.service_health.unhealthy.copy()

    hear_services(rig.c, d1, _beats(not_placeable(), beat("tierstore", ProtoHealth.HEALTH_UNHEALTHY)))
    assert_equal(held_text(store.of_host("d1")), "js-agent=" + String(now) + ";tierstore=" + String(now) + ";")
    rig.at(2300)
    hear_services(rig.c, d1, _beats(not_placeable()))
    assert_equal(held_text(store.of_host("d1")), "js-agent=" + String(now) + ";")
    var words = rig.c.service_health.reports.all()
    assert_equal(len(words), 1)
    assert_equal(words.key_at(0), "d1")
    assert_equal(len(words.value_at(0)), 1)
    assert_equal(words.value_at(0).key_at(0), "js-agent")
    hear_services(rig.c, d1, _beats(beat("js-agent", ProtoHealth.HEALTH_HEALTHY)))
    assert_equal(held_text(store.of_host("d1")), "")
    hear_services(rig.c, d1, _beats(not_placeable()))
    assert_equal(held_text(store.of_host("d1")), "js-agent=" + String(now + 300) + ";")
    var updating = not_placeable()
    updating.updating = Optional[String]("2.0")
    hear_services(rig.c, d1, _beats(updating))
    assert_equal(held_text(store.of_host("d1")), "")

    rig.c.service_health.reports.forget("d1")
    assert_equal(len(rig.c.service_health.reports.all()), 0)


# Proves: a store that cannot be read writes nothing and still keeps the heartbeat's word; one that cannot be written leaves what
# it held, and the next heartbeat after it can be written writes the beginning and the end it missed.
# Catches: a heartbeat failed by the store of the alerts, and a missed write that is never made again.
def test_a_store_that_fails_is_written_by_the_next_heartbeat() raises:
    var rig = GroupsRig()
    rig.at(2000)
    var now = rig.c.core.ops.unix_now()
    var failing = Failing()
    var d1 = who("d1", "daemon")

    failing.fail_reads(True)
    hear_services_in(rig.c, failing, d1, _beats(not_placeable()))
    failing.fail_reads(False)
    assert_equal(since_text(failing.all()), "")
    assert_equal(len(rig.c.service_health.reports.all()), 1)

    failing.fail_writes(True)
    hear_services_in(rig.c, failing, d1, _beats(not_placeable()))
    assert_equal(since_text(failing.all()), "")
    failing.fail_writes(False)
    hear_services_in(rig.c, failing, d1, _beats(not_placeable()))
    assert_equal(held_text(failing.of_host("d1")), "js-agent=" + String(now) + ";")

    failing.fail_writes(True)
    hear_services_in(rig.c, failing, d1, List[ProtoServiceBeat]())
    assert_equal(held_text(failing.of_host("d1")), "js-agent=" + String(now) + ";")
    failing.fail_writes(False)
    hear_services_in(rig.c, failing, d1, List[ProtoServiceBeat]())
    assert_equal(since_text(failing.all()), "")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
