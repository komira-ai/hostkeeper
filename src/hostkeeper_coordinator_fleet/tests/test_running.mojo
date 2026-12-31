# =============================================================================
# test_running.mojo -- what each host runs, as its daemon said in its last heartbeat.
# =============================================================================
#
# New behaviour tests of `said`, `Kept` and `note_running` of crates/hostkeeper-coordinator/src/running.rs. The fifteen Rust tests
# of running_tests.rs run a coordinator (its enrollment store, its JSON and gRPC heartbeats and `Hosts.List` / `Hosts.Get`), which a
# later unit ports with the coordinator's `Core`; the behaviour each asserts of the record is asserted here at the function:
#   - a daemon that did not announce target-v1 runs its services from archives, and the legacy service is listed first by name;
#   - a daemon that announced it and whose installers were read names the installer of each service, else archives;
#   - a daemon that announced it over the JSON route keeps the installer its last record held, else none is known;
#   - a service reported absent is not listed, the versions it is updating to are;
#   - the record is kept with the host's enrollment only when the host is ordered and the coordinator has an enrollment.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Agent, AgentName, Health, Heartbeat, Platform, ServiceBeat, Version

from hostkeeper_decide.consts import ARCHIVE_INSTALLER, QUIET_START, TARGET_FEATURE
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.picks_state import Heard
from hostkeeper_decide.testing import id, version

from hostkeeper_coordinator_fleet.running import HostRunning, Kept, RunningService, note_running, said
from hostkeeper_coordinator_fleet.testing import runs


def _daemon(target: Bool) raises -> Heartbeat:
    """A heartbeat of the deployed daemon `hostkeeper` 0.1.0 whose top level is `hostkeeper` at 1.0."""
    var beat = Heartbeat(Platform.LINUX_X86_64, version("1.0"), Health.HEALTHY)
    beat.agent = Optional[Agent](Agent(AgentName.parse("hostkeeper").value().copy(), version("0.1.0")))
    if target:
        beat.agent_features.append(String(TARGET_FEATURE))
    return beat^


def _absent(service: String, v: String) raises -> ServiceBeat:
    var one = runs(service, v)
    one.health = Health.ABSENT
    return one^


def _services(*beats: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    for i in range(len(beats)):
        out.append(beats[i].copy())
    return out^


def _entry(service: String, v: String, installer: String) -> RunningService:
    return RunningService(service, v, installer, Optional[String]())


def _hear(mut fleet: Fleet, host: String, listed: List[String], named: List[List[String]]):
    """The daemon of `host` listed `listed` over gRPC and runs each `[service, installer]` of `named`."""
    var installers = SMap[String]()
    for i in range(len(named)):
        installers.put(named[i][0], named[i][1])
    fleet.picks.hear(host, Heard.of(listed.copy(), installers^).value().copy())


# Proves: a daemon that did not announce target-v1 runs every service from archives; the record names the daemon and its version,
# lists the legacy service (when one is named) and every service that is not absent by name, with the version it is updating to.
# Catches: an installer invented for a daemon that names none, an absent service listed, and a record not in name order.
def test_a_daemon_without_target_runs_every_service_from_archives() raises:
    """A daemon without target-v1 runs every service from archives."""
    var fleet = Fleet(0, QUIET_START)
    var db = runs("db", "3.0")
    db.updating = Optional[Version](version("3.1"))
    var services = _services(runs("web", "2.0"), _absent("gone", "1.0"), db^)
    var record = said(fleet, id("d1"), _daemon(False), services, Optional[String]("hostkeeper"), Optional[HostRunning]())
    assert_equal(record.agent_name, "hostkeeper")
    assert_equal(record.agent_version, "0.1.0")
    assert_equal(len(record.services), 3)
    assert_equal(record.services[0], RunningService("db", "3.0", String(ARCHIVE_INSTALLER), Optional[String]("3.1")))
    assert_equal(record.services[1], _entry("hostkeeper", "1.0", String(ARCHIVE_INSTALLER)))
    assert_equal(record.services[2], _entry("web", "2.0", String(ARCHIVE_INSTALLER)))
    var bare = said(fleet, id("d1"), Heartbeat(Platform.LINUX_X86_64, version("1.0"), Health.HEALTHY), List[ServiceBeat](), Optional[String](), Optional[HostRunning]())
    assert_equal(bare.agent_name, "")
    assert_equal(bare.agent_version, "")
    assert_equal(len(bare.services), 0)
    assert_equal(String(bare), " : 0 services")
    assert_equal(String(_entry("web", "2.0", "deb")), "web 2.0 deb")


# Proves: a legacy service that is absent is not listed; one that is not is listed with the version its top level updates to.
# Catches: the legacy service listed while absent, or its update dropped.
def test_the_legacy_service_is_listed_unless_it_is_absent() raises:
    """The legacy service is listed unless it is absent."""
    var fleet = Fleet(0, QUIET_START)
    var beat = _daemon(False)
    beat.updating = Optional[Version](version("1.1"))
    var listed = said(fleet, id("d1"), beat, List[ServiceBeat](), Optional[String]("hostkeeper"), Optional[HostRunning]())
    assert_equal(len(listed.services), 1)
    assert_true(listed.services[0].updating.value() == "1.1")
    var gone = _daemon(False)
    gone.health = Health.ABSENT
    var none = said(fleet, id("d1"), gone, List[ServiceBeat](), Optional[String]("hostkeeper"), Optional[HostRunning]())
    assert_equal(len(none.services), 0)


# Proves: a daemon that announced target-v1 and whose installers were read over gRPC runs each service from the installer it
# named, and from archives when it named none for it.
# Catches: the installer of one service given to another, and an empty installer for a service the daemon named none for.
def test_a_daemon_that_announced_target_runs_from_the_installers_it_named() raises:
    """A daemon that announced target-v1 runs from the installers it named."""
    var fleet = Fleet(0, QUIET_START)
    _hear(fleet, "d1", ["deb", String(ARCHIVE_INSTALLER)], [["web", "deb"]])
    var services = _services(runs("web", "2.0"), runs("db", "3.0"))
    var record = said(fleet, id("d1"), _daemon(True), services, Optional[String](), Optional[HostRunning]())
    assert_equal(record.services[0], _entry("db", "3.0", String(ARCHIVE_INSTALLER)))
    assert_equal(record.services[1], _entry("web", "2.0", "deb"))


# Proves: a daemon that announced target-v1 and whose installers were not read keeps the installer its last record held for each
# service, and none is known (empty) for a service the record did not hold or for a host with no record.
# Catches: an installer lost on every heartbeat of the JSON route, and one made up.
def test_a_daemon_heard_over_json_keeps_the_installer_of_its_last_record() raises:
    """A daemon heard over the JSON route keeps the installer of its last record."""
    var fleet = Fleet(0, QUIET_START)
    var before = HostRunning("hostkeeper", "0.1.0", [_entry("web", "2.0", "deb")])
    var services = _services(runs("web", "2.0"), runs("db", "3.0"))
    var record = said(fleet, id("d1"), _daemon(True), services, Optional[String](), Optional[HostRunning](before^))
    assert_equal(record.services[0], _entry("db", "3.0", ""))
    assert_equal(record.services[1], _entry("web", "2.0", "deb"))
    var first = said(fleet, id("d1"), _daemon(True), services, Optional[String](), Optional[HostRunning]())
    assert_equal(first.services[1], _entry("web", "2.0", ""))


# Proves: the kept record of a host is replaced by each heartbeat with the time of the heartbeat, found by the host, and forgotten
# when the host is released; a copy of the record store is another handle to the same records.
# Catches: a record that outlives its host's release, and a store whose copy does not see the heartbeats of the original.
def test_the_kept_record_is_replaced_by_each_heartbeat_and_forgotten_on_release() raises:
    """The kept record is replaced by each heartbeat and forgotten on release."""
    var kept = Kept()
    var other = kept.copy()
    assert_false(Bool(kept.of(id("d1"))))
    kept.note(id("d1"), HostRunning("hostkeeper", "0.1.0", List[RunningService]()), 10)
    kept.note(id("d1"), HostRunning("hostkeeper", "0.2.0", [_entry("web", "2.0", "deb")]), 20)
    var found = other.of(id("d1")).value().copy()
    assert_equal(found.at, 20)
    assert_equal(found.running.agent_version, "0.2.0")
    assert_false(Bool(other.of(id("d2"))))
    other.forget(id("d1"))
    assert_false(Bool(kept.of(id("d1"))))


# Proves: noting a heartbeat replaces the host's record with what it says and takes the previous record's installers for a daemon
# heard over JSON; it answers the record to write with the host's enrollment only when the host is ordered and the coordinator has
# an enrollment, and none otherwise (the record is kept all the same).
# Catches: an enrollment written for a duplicate host or a retiring one, and a record kept only when it is written.
def test_note_running_answers_the_record_to_write_only_for_an_ordered_enrolled_host() raises:
    """`note_running` answers the record to write only for an ordered, enrolled host."""
    var fleet = Fleet(0, QUIET_START)
    var kept = Kept()
    var services = _services(runs("web", "2.0"))
    var first = note_running(fleet, kept, id("d1"), _daemon(True), services, Optional[String](), True, True, 5)
    assert_equal(first.value().services[0], _entry("web", "2.0", ""))
    assert_equal(kept.of(id("d1")).value().at, 5)
    kept.note(id("d1"), HostRunning("hostkeeper", "0.1.0", [_entry("web", "2.0", "deb")]), 6)
    var again = note_running(fleet, kept, id("d1"), _daemon(True), services, Optional[String](), True, True, 7)
    assert_equal(again.value().services[0], _entry("web", "2.0", "deb"))
    assert_equal(kept.of(id("d1")).value().at, 7)
    assert_false(Bool(note_running(fleet, kept, id("d1"), _daemon(True), services, Optional[String](), False, True, 8)))
    assert_equal(kept.of(id("d1")).value().at, 8)
    assert_false(Bool(note_running(fleet, kept, id("d1"), _daemon(True), services, Optional[String](), True, False, 9)))
    assert_equal(kept.of(id("d1")).value().at, 9)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
