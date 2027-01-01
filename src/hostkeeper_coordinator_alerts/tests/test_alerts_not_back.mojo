# =============================================================================
# test_alerts_not_back.mojo -- a host rebooting in its turn of a maintenance run that stays silent: the coordinator stores it not back
# at its group's `return_secs` when it observes the alerts (and not when it lists them), the alert follows from what is stored, the
# `silent_host` it would raise is spared while the turn is rebooting or not back, and the host's return stores the step its daemon
# reports. The clock is the coordinator's own, set by each test.
# =============================================================================
#
# Ports, at the level of `observe_alerts` / `list_alerts`, crates/hostkeeper-coordinator/src/alerts_not_back_tests.rs:
# `a_linux_host_rebooting_is_not_back_at_exactly_its_return_secs_of_silence`, `listing_the_alerts_does_not_store_a_host_not_back`,
# `a_host_rebooting_in_its_turn_is_not_silent_until_the_turn_ends`, `a_host_not_back_that_reports_again_has_its_step_stored_and_the_
# alert_clears`, `a_halted_turn_is_listed_with_its_host_and_group_until_its_step_moves_on` and `a_not_back_mark_the_store_refuses_is_
# made_again_at_the_next_observation`.
#
# Not ported here: the Mac's and the group's `return_secs`, the host never heard and the turn that moved on meanwhile, which
# test_alerts_maintenance.mojo holds over `note_not_back` (the observation calls it first and derives from what it stored; the tests
# here hold that the observation does call it and that a listing does not).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceStep
from hostkeeper_proto.operator import AlertKind, AlertSeverity
from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.maintenance_runs import Step

from hostkeeper_coordinator_maintenance.testing_calls import GROUP, MaintRig, batch_policy, ids
from hostkeeper_coordinator_maintenance.testing_engine import RUN, at_step, scheduled, starts, tell, turn_of

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_observe import Station, of_kind
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _rebooting() raises -> MaintRig:
    """A rig whose host `h1`, with `h2` waiting behind it in the group, is stored rebooting in its turn."""
    var rig = scheduled(batch_policy(1, 0), ids("h1", "h2"))
    assert_true(starts(rig, "h1"))
    _ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_REBOOTING))
    assert_true(turn_of(rig, "h1").step == Step.REBOOTING)
    return rig^


def _heard_at(rig: MaintRig) raises -> Int:
    return rig.farm.world.rig.c.core.fleet_state().fleet.node(HostId.parse("h1")).value().seen


def _observed(mut station: Station, mut book: Book[NoRows], rig: MaintRig, kind: Kind) raises -> List[Alert]:
    """Every alert of `kind` that an observation of the alerts finds now."""
    station.reads.kept = rig.kept.copy()
    return of_kind(station.observe(rig.farm.world, book), kind)


def _silent_h1(mut station: Station, mut book: Book[NoRows], rig: MaintRig) raises -> List[Alert]:
    """The `silent_host` alerts of `h1` an observation finds now."""
    var out = List[Alert]()
    var found = _observed(station, book, rig, Kind.SILENT_HOST)
    for i in range(len(found)):
        if found[i].subject.host == "h1":
            out.append(found[i].copy())
    return out^


def _step_of(rig: MaintRig, host: String) raises -> Step:
    return turn_of(rig, host).step


def _put_step(mut rig: MaintRig, host: String, step: Step, reason: String = String()) raises:
    """Sets the stored step of the turn of `host` in the first run, as another coordinator's heartbeat would."""
    var runs = rig.runs()
    for i in range(len(runs[0].hosts)):
        if runs[0].hosts[i].host_id == host:
            runs[0].hosts[i].step = step
            runs[0].hosts[i].reason = reason.copy()
    rig.store_runs(runs^)


def _of_kind_listed(mut station: Station, mut book: Book[NoRows], rig: MaintRig, kind: Int) raises -> List[Int]:
    """The places, among the alerts `Alerts.List` answers now, of those of `kind`."""
    station.reads.kept = rig.kept.copy()
    var listed = station.list(rig.farm.world, book)
    var out = List[Int]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == kind:
            out.append(i)
    return out^


# Proves: a Linux host stored rebooting that has been silent for 1199 seconds (the default `return_secs`, 1200, less one) is left
# rebooting and raises no alert; at 1200 seconds the observation stores its turn not back, with one `maintenance_step` entry by the
# coordinator naming the host, its group and the run, and raises `maintenance_not_back` for it; a second observation writes nothing
# more.
# Catches: a host marked a second early or late, an alert raised without the step stored (so no other coordinator would see it), and an
# entry written at every observation.
def test_an_observation_stores_a_linux_host_not_back_at_exactly_its_return_secs_of_silence() raises:
    var rig = _rebooting()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    var heard = _heard_at(rig)
    rig.farm.world.rig.at(heard + 1_199)
    var audited = len(rig.audit())
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 0)
    assert_true(_step_of(rig, "h1") == Step.REBOOTING)
    assert_equal(len(rig.audit()), audited)

    rig.farm.world.rig.at(heard + 1_200)
    var found = _observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)
    assert_equal(len(found), 1)
    assert_equal(found[0].subject.host, "h1")
    assert_equal(found[0].subject.group, String(GROUP))
    assert_true(String("maintenance run ") + String(RUN) + ", " in found[0].message)
    assert_true(_step_of(rig, "h1") == Step.NOT_BACK)
    var entries = rig.audit()
    assert_equal(len(entries), audited + 1)
    assert_equal(entries[audited].action, "maintenance_step")
    assert_equal(entries[audited].node_id.value(), "h1")
    assert_equal(entries[audited].host_group.value(), String(GROUP))
    assert_equal(entries[audited].reason.value(), "run " + String(RUN) + " not_back")

    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 1)
    assert_equal(len(rig.audit()), audited + 1)


# Proves: `Alerts.List` alone stores nothing: past `return_secs` it answers no `maintenance_not_back`, leaves the turn rebooting and
# writes no entry; the next observation stores it.
# Catches: a read call that writes the ops state, which a viewer of the alerts could then trigger.
def test_listing_the_alerts_does_not_store_a_host_not_back() raises:
    var rig = _rebooting()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    rig.farm.world.rig.at(_heard_at(rig) + 2_000)
    var audited = len(rig.audit())
    assert_equal(len(_of_kind_listed(station, book, rig, AlertKind.ALERT_KIND_MAINTENANCE_NOT_BACK)), 0)
    assert_true(_step_of(rig, "h1") == Step.REBOOTING)
    assert_equal(len(rig.audit()), audited)
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 1)
    assert_true(_step_of(rig, "h1") == Step.NOT_BACK)


# Proves: a host stored rebooting raises no `silent_host` from the silent threshold (300 s) up to its `return_secs`, nor once it is
# stored not back; once its turn ends (stored done) while it stays silent, `silent_host` is raised for it again, with the silence in its
# message.
# Catches: a silent-host alert for the quiet of a reboot, which the not-back alert answers, and a host whose turn ended that is never
# reported silent again.
def test_a_host_rebooting_in_its_turn_is_not_silent_until_the_turn_ends() raises:
    var rig = _rebooting()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    var heard = _heard_at(rig)
    for seconds in [300, 1_199]:
        rig.farm.world.rig.at(heard + seconds)
        assert_equal(len(_silent_h1(station, book, rig)), 0, "at " + String(seconds))
    rig.farm.world.rig.at(heard + 1_200)
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 1)
    assert_equal(len(_silent_h1(station, book, rig)), 0)

    _put_step(rig, "h1", Step.DONE)
    var silent = _silent_h1(station, book, rig)
    assert_equal(len(silent), 1)
    assert_equal(silent[0].message, "h1 has not heartbeated for 1200 s (the threshold is 300 s)")


# Proves: a host stored not back that heartbeats again, reporting its turn at checking, has its step stored as its daemon reports it,
# and the next observation no longer raises `maintenance_not_back` for it.
# Catches: a not-back alert that outlives the host's return, and a return that does not resume the stored turn.
def test_a_host_not_back_that_reports_again_has_its_step_stored_and_the_alert_clears() raises:
    var rig = _rebooting()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    var heard = _heard_at(rig)
    rig.farm.world.rig.at(heard + 1_200)
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 1)
    assert_true(_step_of(rig, "h1") == Step.NOT_BACK)

    rig.farm.world.rig.at(heard + 1_300)
    _ = tell(rig, "h1", at_step(MaintenanceStep.MAINTENANCE_STEP_CHECKING))
    assert_true(_step_of(rig, "h1") == Step.CHECKING)
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 0)
    assert_true(_step_of(rig, "h1") == Step.CHECKING)


# Proves: a turn stored halted raises `maintenance_halted` over a coordinator, and `Alerts.List` answers it critical, about the host
# and its group; once the stored step is another it is gone.
# Catches: a halted alert that `Alerts.List` does not carry with the host and the group, and one that stays after the turn moved on.
def test_a_halted_turn_is_listed_with_its_host_and_group_until_its_step_moves_on() raises:
    var rig = _rebooting()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    _put_step(rig, "h1", Step.HALTED, "apply linux: exit 1")
    station.reads.kept = rig.kept.copy()
    var listed = station.list(rig.farm.world, book)
    var places = List[Int]()
    for i in range(len(listed.alerts)):
        if listed.alerts[i].kind.value == AlertKind.ALERT_KIND_MAINTENANCE_HALTED:
            places.append(i)
    assert_equal(len(places), 1)
    ref alert = listed.alerts[places[0]]
    assert_equal(alert.severity.value, AlertSeverity.ALERT_SEVERITY_CRITICAL)
    assert_equal(alert.host_id, "h1")
    assert_equal(alert.host_group, String(GROUP))
    assert_true(String("apply linux: exit 1") in alert.message)

    _put_step(rig, "h1", Step.CHECKING)
    assert_equal(len(_of_kind_listed(station, book, rig, AlertKind.ALERT_KIND_MAINTENANCE_HALTED)), 0)


# Proves: a not-back mark the store refuses leaves the turn rebooting and raises nothing; once the store takes writes again the next
# observation stores it and raises the alert.
# Catches: an alert raised for a step that was not stored, and a refusal that is remembered and never tried again.
def test_a_not_back_mark_the_store_refuses_is_made_again_at_the_next_observation() raises:
    var rig = _rebooting()
    var station = Station()
    var book = Book[NoRows](Thresholds())
    rig.farm.world.rig.at(_heard_at(rig) + 1_200)
    rig.farm.world.rig.fake.fail()
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 0)
    assert_true(_step_of(rig, "h1") == Step.REBOOTING)
    rig.farm.world.rig.fake.heal()
    assert_equal(len(_observed(station, book, rig, Kind.MAINTENANCE_NOT_BACK)), 1)
    assert_true(_step_of(rig, "h1") == Step.NOT_BACK)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
