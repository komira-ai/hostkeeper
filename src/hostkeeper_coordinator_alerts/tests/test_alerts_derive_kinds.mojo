# =============================================================================
# test_alerts_derive_kinds.mojo -- `derive` over the facts of the kinds other modules word: the Xcode alerts, the maintenance runs, the
# updates due, a host silent mid-update and a host refusing jobs (derive.mojo).
# =============================================================================
#
# Ports, through `derive` (the Rust's tests call it; the Mojo tests of the words call the derivation of the kind), the whole-derivation
# halves of crates/hostkeeper-coordinator/src/alerts_xcode_tests.rs (xcode_version_taken_is_one_warning_per_refused_version,
# xcode_release_waiting_is_one_warning_naming_the_release), alerts_maintenance_tests.rs (the halted and not back turns, and the silent host
# a turn spares), alerts_updates_tests.rs (hosts_with_updates_due_are_counted_in_one_alert_for_each_group), silent_tests.rs
# (the_alert_names_the_host_from_the_bound_on) and placements_tests.rs (the_alert_names_the_provider_down_and_how_long).
#
# Not ported here: the listings through `Alerts.List` of these (test_alerts_xcode_put.mojo, test_alerts_not_back.mojo and
# test_alerts_observe_more.mojo) and the alert that clears when the next beats report nothing due (the book; test_alerts_observe_more.mojo).
#
# New: `test_derive_keeps_the_first_alert_of_a_subject` (the link of a cause is test_alerts_cause.mojo's, and through the coordinator test_alerts_observe_more.mojo's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services, updating
from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind, MaintenanceReport
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_groups.placements import HostRun, Refusing
from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.testing_calls import none, report_of
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_xcode.xcode_store import Taken
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeRelease
from hostkeeper_coordinator_xcode.testing_xcode import release

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.derive import derive
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.maintenance_alerts import halted, not_back
from hostkeeper_coordinator_alerts.testing_derive import UNIX, at, derived, fleet_of, names, node, quiet_store, shown, waiting
from hostkeeper_coordinator_alerts.thresholds import Thresholds
from hostkeeper_coordinator_alerts.xcode_alerts import version_taken, xcode_release_waiting


def _kinds(alerts: List[Alert]) -> List[String]:
    """The log token and the host of each of `alerts`."""
    var out = List[String]()
    for i in range(len(alerts)):
        out.append(String(alerts[i].subject.kind.log_token()) + " " + alerts[i].subject.host)
    return out^


def _of_kind(alerts: List[Alert], kind: Kind) -> List[Alert]:
    var out = List[Alert]()
    for i in range(len(alerts)):
        if alerts[i].subject.kind == kind:
            out.append(alerts[i].copy())
    return out^


# Proves: facts that name a refused second build give one `xcode_version_taken` alert for each version through `derive`, in the order of
# the versions, and a release waiting gives one `xcode_release_waiting`, and the alerts are the derivations' own.
# Catches: an Xcode fact the derivation leaves out, or one that gives the alert twice.
def test_derive_lists_the_xcode_alerts_of_the_facts() raises:
    var fleet = fleet_of(List[String](), 0)
    var store = quiet_store()
    store.xcode_taken.append(Taken("27.2", "27B52", "27B53"))
    store.xcode_taken.append(Taken("26.4", "26E10", "26E11"))
    store.xcode_waiting = Optional[XcodeRelease](release("27.2", "27B52", Channel.RELEASE))
    var found = derived(fleet, OpsState(), store)
    assert_equal(len(found), 3)
    var want = List[Alert]()
    want.extend(xcode_release_waiting(store.xcode_waiting))
    want.extend(version_taken(store.xcode_taken))
    assert_equal(len(_of_kind(found, Kind.XCODE_RELEASE_WAITING)), 1)
    assert_equal(shown(_of_kind(found, Kind.XCODE_RELEASE_WAITING)), shown(xcode_release_waiting(store.xcode_waiting)))
    var taken = _of_kind(found, Kind.XCODE_VERSION_TAKEN)
    assert_equal(len(taken), 2)
    assert_equal(taken[0].subject.version, "26.4")
    assert_equal(taken[1].subject.version, "27.2")
    assert_equal(len(derived(fleet, OpsState(), quiet_store())), 0)


def _turns() -> OpsState:
    """A run whose hosts h1 to h4 are halted, not back, rebooting and done."""
    var run = Run("run-1", "test", "alice", 1)
    var steps = List[Step]()
    steps.append(Step.HALTED)
    steps.append(Step.NOT_BACK)
    steps.append(Step.REBOOTING)
    steps.append(Step.DONE)
    for i in range(len(steps)):
        var row = RunHost("h" + String(i + 1), steps[i], 0)
        row.host_group = "alpha"
        run.hosts.append(row^)
    var ops = OpsState()
    ops.maintenance_runs.append(run^)
    return ops^


# Proves: through `derive`, a host whose turn is stored halted raises `maintenance_halted` and one stored not back raises
# `maintenance_not_back`, as those derivations word them, and the hosts whose turn is stored rebooting or not back are not also
# `silent_host` (their quiet is the turn's) while a halted one and one whose turn is done, silent as long, are.
# Catches: a derivation that leaves the maintenance alerts out, or raises the quiet of a reboot as a silent host as well.
def test_derive_lists_the_maintenance_alerts_and_spares_the_hosts_of_a_turn() raises:
    var fleet = fleet_of(names("h1", "h2", "h3", "h4"), 0)
    var ops = _turns()
    var found = derived(fleet, ops, quiet_store())
    assert_equal(_kinds(found), ["silent_host h1", "silent_host h4", "maintenance_halted h1", "maintenance_not_back h2"])
    assert_equal(shown(_of_kind(found, Kind.MAINTENANCE_HALTED)), shown(halted(ops)))
    assert_equal(shown(_of_kind(found, Kind.MAINTENANCE_NOT_BACK)), shown(not_back(ops)))


# Proves: through `derive`, the hosts of the facts' `Due` that have something due are counted in one `updates_due` alert for each host
# group.
# Catches: a derivation that leaves the due facts out.
def test_derive_counts_the_hosts_with_updates_due_in_one_alert_for_each_group() raises:
    var fleet = fleet_of(names("d1", "d2"), 990)
    var store = quiet_store()
    var report = report_of(none())
    report.due.append(
        DueItem(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX), String(), String(), False, String("pkg"), False)
    )
    var groups = SMap[String]()
    groups.put("d1", "linux-ci")
    groups.put("d2", "mac-ci")
    store.due.groups = Optional[SMap[String]](groups^)
    store.due.kept.keep(HostId.parse("d1"), Kept(report.copy()))
    store.due.kept.keep(HostId.parse("d2"), Kept(report^))
    var found = derived(fleet, OpsState(), store)
    assert_equal(len(found), 2)
    var want = List[String]()
    want.append("Updates due on 1 host of linux-ci")
    want.append("Updates due on 1 host of mac-ci")
    var said = List[String]()
    for i in range(len(found)):
        assert_true(found[i].subject.kind == Kind.UPDATES_DUE)
        said.append(found[i].message.copy())
    assert_equal(said, want)


# Proves: through `derive`, a host whose last word of a service is an update running and that has been silent for the bound (3600 s) is
# `silent_while_updating` with the service, the target and the silence, beside its `silent_host`, and not a second before the bound.
# Catches: a derivation that leaves the fleet's silent updates out, and one that raises the alert before its bound.
def test_derive_names_a_host_silent_mid_update_from_the_bound_on() raises:
    var fleet = FleetState(0, QUIET_START)
    fleet.note_node(id("d1"), node(0))
    fleet.record_named_in(String(LEGACY), id("d1"), "daemon", updating(beat("1.0"), "2.0"), 0)
    var before = derive(fleet, OpsState(), kbf_services(), quiet_store(), at(3_599), Thresholds())
    assert_equal(_kinds(before), ["silent_host d1"])
    var found = derive(fleet, OpsState(), kbf_services(), quiet_store(), at(3_600), Thresholds())
    assert_equal(_kinds(found), ["silent_host d1", "silent_while_updating d1"])
    assert_equal(
        found[1].message,
        (
            "d1 has not heartbeated for 3600 s and its last word was an update of kbf to 2.0: after 3600 s of silence that word holds no"
            " update slot and no rollout place, so the other rollouts go on. The update may still be running on the host: check the host"
            " before acting on it"
        ),
    )
    assert_equal(found[1].subject.service, "kbf")
    assert_equal(found[1].subject.version, "2.0")


# Proves: through `derive`, a heard host whose refusals grew over the window stands as `host_refuses_jobs` naming the provider down and
# the minutes since its run began, and a host the fleet has not heard raises none.
# Catches: a derivation that leaves the refusing hosts out, or raises one for a host the coordinator never heard.
def test_derive_names_a_host_refusing_the_jobs_that_wait_for_it() raises:
    var fleet = fleet_of(names("mac-1"), 990)
    var run = Refusing(60, UNIX + 60)
    run.last_refused = 960
    run.refusals.put("provider-down", 840)
    _ = run.down.add("tierstore")
    var store = quiet_store()
    store.refusing.append(HostRun(id("mac-1"), run.copy()))
    store.refusing.append(HostRun(id("mac-2"), run^))
    var found = derive(fleet, OpsState(), kbf_services(), store, at(1_020), Thresholds())
    assert_equal(len(found), 1)
    assert_true(found[0].subject == Subject.of(Kind.HOST_REFUSES_JOBS, host="mac-1"))
    assert_equal(
        found[0].message,
        (
            "mac-1 has taken no job for 16 minutes while jobs wait that it could run: the job server refuses it because the mount"
            " provider tierstore is down on the host (provider-down, 840 refusals in that time). It ends at the host's next placement"
        ),
    )
    assert_equal(found[0].said.reason, "provider-down")


# Proves: two derivations that find one subject give one alert, the first found: a request listed twice in the facts is one
# `waiting_for_operator`, and a host silent in two ways of one subject (the same duplicate in the set twice) is one alert; the answer is
# sorted by subject whatever order the derivations ran in.
# Catches: an answer that lists one condition twice, or whose order follows the order of the derivations.
def test_derive_keeps_the_first_alert_of_a_subject() raises:
    var fleet = fleet_of(names("d2", "d1"), 990)
    var store = quiet_store()
    store.waiting.append(waiting("ab", False, Optional[String]()))
    var again = waiting("ab", False, Optional[String]())
    again.posted_unix = UNIX + 99
    store.waiting.append(again^)
    _ = store.duplicates.add("d2")
    _ = store.duplicates.add("d1")
    var found = derived(fleet, OpsState(), store)
    assert_equal(_kinds(found), ["waiting_for_operator ", "duplicate d1", "duplicate d2"])
    assert_true(String(UNIX + 10) in found[0].message)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
