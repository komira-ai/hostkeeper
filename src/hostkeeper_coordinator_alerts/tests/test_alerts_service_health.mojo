# =============================================================================
# test_alerts_service_health.mojo -- what an observation reads of the hosts' services (`health_facts`), and `Alerts.List` over a
# coordinator that holds host groups: an outage of a group is one alert.
# =============================================================================
#
# Restores the two tests test_service_health.mojo of the groups package left for this step, from
# crates/hostkeeper-coordinator/src/service_health_tests.rs: `an_observation_reads_the_heard_hosts_services_and_survives_an_unreadable_store`
# and `alerts_list_raises_an_outage_of_a_group_once`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind

from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.service_health import ServiceReports, ServiceSaid, Services
from hostkeeper_coordinator_groups.testing_group_farm import group_of, host_in, lone, new_farm, tell, pairs
from hostkeeper_coordinator_groups.testing_service_health import Failing, not_placeable

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.log_alerts import health_facts
from hostkeeper_coordinator_alerts.testing_hardware import Faulty
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime AGENT = "js-agent"
comptime NOW: UInt64 = 1_800_000_000


def _said() -> Services:
    var services = Services()
    _ = services.insert(String(AGENT), ServiceSaid.of(not_placeable()))
    return services^


# Proves: the facts of an observation hold the services of the heard hosts alone (`d9`, which said as much, is not read), with the second
# each became unhealthy; when the seconds cannot be read no service is unhealthy for the observation (and the services stay), and they
# are read again once they can.
# Catches: an alert of a host the coordinator no longer hears, and an observation that fails whole, or invents a start, because one store
# could not be read.
def test_an_observation_reads_the_heard_hosts_services_and_survives_an_unreadable_store() raises:
    var world = new_farm()
    var services = ServiceReports()
    services.note(String("d1"), _said())
    services.note(String("d9"), _said())
    var failing = Failing()
    failing.begin(String("d1"), String(AGENT), NOW)
    failing.begin(String("d9"), String(AGENT), NOW)
    var station = Station()
    var log = Faulty()
    var heard = List[HostId]()
    heard.append(HostId.parse("d1"))

    var facts = health_facts(station.reads.health.copy(), services, failing.copy(), world.enrolled, log, False, heard)
    assert_equal(len(facts.services), 1)
    assert_equal(facts.services.key_at(0), "d1")
    assert_equal(len(facts.unhealthy_since), 1)
    assert_equal(facts.unhealthy_since.get("d1").value().get(String(AGENT)).value(), NOW)
    assert_equal(len(facts.groups), 0)

    failing.fail_reads(True)
    var unread = health_facts(station.reads.health.copy(), services, failing.copy(), world.enrolled, log, False, heard)
    assert_equal(len(unread.unhealthy_since), 0)
    assert_equal(len(unread.services), 1)

    failing.fail_reads(False)
    var again = health_facts(station.reads.health.copy(), services, failing.copy(), world.enrolled, log, False, heard)
    assert_equal(len(again.unhealthy_since), 1)


# Proves: over a coordinator that holds host groups, `Alerts.List` raises the unhealthy job agent of three hosts of one group as one
# alert of the group (no host named), and that of a host in no group as an alert of its own.
# Catches: the groups read for no host, or a host's group not read, so an outage of a group is raised once per host.
def test_alerts_list_raises_an_outage_of_a_group_once() raises:
    var world = new_farm()
    group_of(world, "web")
    var hosts = List[String]()
    hosts.append("g1")
    hosts.append("g2")
    hosts.append("g3")
    for i in range(len(hosts)):
        host_in(world, hosts[i], "web")
    lone(world, "n1")
    hosts.append("n1")
    var station = Station()
    for i in range(len(hosts)):
        _ = tell(world, hosts[i], pairs())
        station.unhealthy.begin(hosts[i], String(AGENT), 1)
        station.reads.services.note(hosts[i], _said())
    var book = Book[NoRows](Thresholds())
    var all = station.list(world, book).alerts.copy()
    var found = List[String]()
    for i in range(len(all)):
        if all[i].kind.value == AlertKind.ALERT_KIND_SERVICE_UNHEALTHY:
            found.append(String(all[i].host_group, "/", all[i].host_id))
    assert_equal(len(found), 2)
    assert_equal(found[0], "web/")
    assert_equal(found[1], "/n1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
