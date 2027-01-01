# =============================================================================
# test_alerts_observe_more.mojo -- the journal the observation writes, and the alert `updates_due` over a coordinator: it is logged
# once, clears when the next beats report nothing due, and `Alerts.List` counts each due host in the group the enrollment records.
# =============================================================================
#
# Ports alerts_journal_tests.rs `the_observation_of_the_alerts_writes_the_journal` (the info line `alert=cleared` is not read back: the
# komira log has no capture; the clearing record is asserted), and alerts_updates_tests.rs `the_alert_clears_when_the_next_beats_report_
# nothing_due` (over the observation and the book, as the test reads the log through `Book.logged`), `alerts_list_answers_the_updates_
# due_of_the_coordinators_fleet` and `alerts_list_counts_each_due_host_in_its_recorded_group`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.testing_failed_hosts import told
from hostkeeper_coordinator_groups.testing_group_farm import host_in, lone, new_farm
from hostkeeper_coordinator_maintenance.testing_calls import MaintRig, batch_policy, linux, none

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_records import CODE_ALERT_CLEARED, CODE_ALERT_RAISED, host_records
from hostkeeper_coordinator_alerts.testing_observe import Station, of_kind
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _records_of(station: Station, host: String) raises -> List[Record]:
    """The records of `host`'s log, oldest first."""
    var read = host_records(station.log, HostId.parse(host))
    read.reverse()
    return read^


# Proves: over a coordinator the observation of the alerts journals them: a host silent past the threshold is raised in its log as
# `silent_host`, critical, once however often it is observed, and when the host heartbeats again the observation clears it; a listing
# writes nothing.
# Catches: a journal nothing calls, and one called by the listing rather than the observation.
def test_the_observation_of_the_alerts_writes_the_journal() raises:
    var world = new_farm()
    lone(world, "d1")
    var station = Station()
    var book = Book[NoRows](Thresholds())
    world.rig.at(2_000)
    assert_equal(told(world, "d1", "1.0"), "nothing")
    world.rig.at(2_400)
    var unix = world.rig.c.core.ops.unix_now()
    _ = station.list(world, book)
    assert_equal(len(_records_of(station, "d1")), 0)
    _ = station.observe(world, book)
    _ = station.observe(world, book)
    var raised = _records_of(station, "d1")
    assert_equal(len(raised), 1)
    assert_equal(raised[0].code, String(CODE_ALERT_RAISED))
    assert_equal(raised[0].severity, "critical")
    assert_equal(raised[0].component, "host")
    assert_equal(raised[0].time_unix, unix)
    assert_true(raised[0].message.startswith("silent_host: d1 has not heartbeated for 400 s"))

    world.rig.at(2_500)
    assert_equal(told(world, "d1", "1.0"), "nothing")
    _ = station.observe(world, book)
    var ended = _records_of(station, "d1")
    assert_equal(len(ended), 2)
    assert_equal(ended[0].code, String(CODE_ALERT_RAISED))
    assert_equal(ended[1].code, String(CODE_ALERT_CLEARED))
    assert_equal(ended[1].about, ended[0].event_id)


def _logged_updates_due(book: Book[NoRows]) -> Int:
    var count = 0
    for i in range(len(book.logged)):
        if 'alert="updates_due"' in book.logged[i]:
            count += 1
    return count


# Proves: the alert stands across observations while a host is due and is logged once with its token `updates_due`; it clears when the
# next beats report nothing due, and when updates are due again it is first observed anew and logged again.
# Catches: an alert logged at every observation, one that outlives the report of nothing due, and a return that keeps the old time.
def test_the_alert_clears_when_the_next_beats_report_nothing_due() raises:
    var rig = MaintRig()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    rig.hear("d1", True, linux())
    var first_at = rig.farm.world.rig.c.core.ops.unix_now()
    station.reads.kept = rig.kept.copy()
    var first = of_kind(station.observe(rig.farm.world, book), Kind.UPDATES_DUE)
    assert_equal(len(first), 1)
    assert_equal(first[0].message, "Updates due on 1 host in no host group")
    assert_equal(_logged_updates_due(book), 1)
    rig.farm.world.rig.at(1_015)
    station.reads.kept = rig.kept.copy()
    var again = station.observe(rig.farm.world, book)
    assert_equal(len(of_kind(again, Kind.UPDATES_DUE)), 1)
    for i in range(len(again)):
        if again[i].alert.subject.kind == Kind.UPDATES_DUE:
            assert_equal(again[i].first_unix, first_at)
    assert_equal(_logged_updates_due(book), 1)
    rig.hear("d1", True, none())
    station.reads.kept = rig.kept.copy()
    assert_equal(len(of_kind(station.observe(rig.farm.world, book), Kind.UPDATES_DUE)), 0)
    rig.farm.world.rig.at(1_045)
    rig.hear("d1", True, linux())
    station.reads.kept = rig.kept.copy()
    var back = station.observe(rig.farm.world, book)
    assert_equal(len(of_kind(back, Kind.UPDATES_DUE)), 1)
    for i in range(len(back)):
        if back[i].alert.subject.kind == Kind.UPDATES_DUE:
            assert_equal(back[i].first_unix, rig.farm.world.rig.c.core.ops.unix_now())
    assert_equal(_logged_updates_due(book), 2)


# Proves: over a coordinator, `Alerts.List` answers one `UPDATES_DUE` warning for hosts that are due when it holds no host group (they
# are in none), and none once the hosts' next beats report nothing due.
# Catches: hosts counted in a group a coordinator does not hold, and an alert that stays when nothing is due.
def test_alerts_list_answers_the_updates_due_of_the_coordinators_fleet() raises:
    var rig = MaintRig()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    rig.hear("d1", True, linux())
    rig.hear("d2", True, linux())
    station.reads.kept = rig.kept.copy()
    var listed = station.list(rig.farm.world, book)
    var due = List[Int]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_UPDATES_DUE:
            due.append(i)
    assert_equal(len(due), 1)
    assert_equal(listed.alerts[due[0]].severity.value, AlertSeverity.ALERT_SEVERITY_WARNING)
    assert_equal(listed.alerts[due[0]].host_group, "")
    assert_equal(listed.alerts[due[0]].message, "Updates due on 2 hosts in no host group")
    rig.hear("d1", True, none())
    rig.hear("d2", True, none())
    station.reads.kept = rig.kept.copy()
    var after = station.list(rig.farm.world, book)
    for i in range(len(after.alerts)):
        assert_false(after.alerts[i].kind.value == AlertKind.ALERT_KIND_UPDATES_DUE)


# Proves: over a coordinator that holds host groups, `Alerts.List` counts each due host in the group the enrollment store records for
# it: one alert for the group with its name in `host_group`, and one for the enrolled host in no group; a host that keeps a report with
# nothing due is in no alert.
# Catches: every host counted in one group, and a host with nothing due counted.
def test_alerts_list_counts_each_due_host_in_its_recorded_group() raises:
    var rig = MaintRig()
    rig.put_group("mac-ci", batch_policy(1, 0))
    rig.member("mac-ci", "g1")
    rig.member("mac-ci", "g2")
    rig.member("mac-ci", "g3")
    rig.farm.world.enroll("n1")
    rig.hear("g1", True, linux())
    rig.hear("g2", True, linux())
    rig.hear("n1", True, linux())
    rig.hear("g3", True, none())
    var station = Station()
    var book = Book[NoRows](Thresholds())
    station.reads.kept = rig.kept.copy()
    var listed = station.list(rig.farm.world, book)
    var groups = List[String]()
    var messages = List[String]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_UPDATES_DUE:
            groups.append(listed.alerts[i].host_group.copy())
            messages.append(listed.alerts[i].message.copy())
    assert_equal(len(groups), 2)
    assert_equal(groups[0], "")
    assert_equal(messages[0], "Updates due on 1 host in no host group")
    assert_equal(groups[1], "mac-ci")
    assert_equal(messages[1], "Updates due on 2 hosts of mac-ci")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
