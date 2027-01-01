# =============================================================================
# test_alerts_groups.mojo -- the `halt` alerts of the packages of host groups, and the `prerequisite_failed` alerts of the hosts whose
# prerequisites failed (group_alerts.mojo, prerequisite_alerts.mojo), and the words of a halt (alerts.mojo).
# =============================================================================
#
# Ports: `group_incident_tests.rs::the_halts_of_groups_are_alerts` (its derivation; the operator's Halt and ClearHalt calls and the
# listing are in the groups package and in test_alerts_halt_scope.mojo: the halts are written in the ops state the way those calls write them), and the two tests
# of alerts_tests.rs `prerequisite_failed_names_each_host_whose_last_report_holds_a_failed_state` and
# `prerequisite_failed_is_raised_only_for_a_host_of_the_fleet_that_announces_the_feature`.
#
# New: `test_a_halt_of_a_hook_names_its_host_and_check_and_quotes_what_it_said` (the words `halted_by` and `halt_holds` give a halt that
# is no operator's, which the Rust tests only through the whole coordinator).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup, HostGroups, Policy
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.testing import LEGACY, beat, id, version
from hostkeeper_proto.agent import PrerequisiteState, PrerequisiteStatus, PrerequisitesRefusal, PrerequisitesReport
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import Health, Outcome, Platform, UpdateResult, Version

from hostkeeper_coordinator_alerts.alerts import Alert, Subject, halt_holds, halted_by
from hostkeeper_coordinator_alerts.group_alerts import halts_in
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.prerequisite_alerts import prerequisite_failures
from hostkeeper_coordinator_alerts.testing_alerts import UNIX
from hostkeeper_coordinator_groups.prerequisites import FEATURE


def _group(name: String, packages: List[String]) raises -> HostGroup:
    """A host group of `packages` that wants nothing."""
    return HostGroup(packages.copy(), Policy(), 1, "test", 0, OrderedMap[GroupDesired]())


def _groups() raises -> HostGroups:
    """Two host groups, `alpha` of `web` and `cfg`, and `beta` of `web`."""
    var table = OrderedMap[HostGroup]()
    var alpha = List[String]()
    alpha.append("web")
    alpha.append("cfg")
    _ = table.insert("alpha", _group("alpha", alpha))
    var beta = List[String]()
    beta.append("web")
    _ = table.insert("beta", _group("beta", beta))
    return HostGroups(table^)


def _halt(node_id: String, at: String, origin: HaltOrigin) raises -> Halt:
    return Halt(node_id.copy(), "check", version(at), Optional[UpdateResult](), origin)


def _halted(mut ops: OpsState, group: String, package: String, var halt: Halt) raises:
    """`halt` stands for `package` in `group`."""
    var marks = ServiceOps()
    marks.halt = Optional[Halt](halt^)
    ops.put_marks_in(Optional[GroupName](GroupName.parse(group)), package, marks^)


def _words(alerts: List[Alert]) -> List[String]:
    var out = List[String]()
    for i in range(len(alerts)):
        out.append(alerts[i].subject.service + " " + alerts[i].subject.version + " " + alerts[i].message)
    return out^


# Proves: halts of packages in groups are alerts: an operator's halt of a package in two groups at the same version is one alert naming
# both groups, halts at two versions are two alerts, a halt of a package only a group lists is an alert, and a halt that is cleared
# ends its alert.
# Catches: group halts missing from the alerts, because only the package's own marks were read.
def test_the_halts_of_groups_are_alerts() raises:
    var groups = _groups()
    var ops = OpsState()
    assert_equal(len(halts_in(ops, groups)), 0)
    _halted(ops, "alpha", "web", _halt("", "1.0", HaltOrigin.OPERATOR))
    _halted(ops, "beta", "web", _halt("", "1.0", HaltOrigin.OPERATOR))
    _halted(ops, "alpha", "cfg", _halt("", "1.0", HaltOrigin.OPERATOR))
    var listed = halts_in(ops, groups)
    assert_equal(
        _words(listed),
        [
            "cfg 1.0 cfg is halted at 1.0 by an operator in host group alpha: nothing is ordered for it there until an operator"
            " clears the halt",
            "web 1.0 web is halted at 1.0 by an operator in host group alpha, beta: nothing is ordered for it there until an"
            " operator clears the halt",
        ],
    )
    for i in range(len(listed)):
        assert_true(listed[i].subject.kind == Kind.HALT)

    _halted(ops, "beta", "web", _halt("", "2.0", HaltOrigin.OPERATOR))
    var versions = List[String]()
    var after = halts_in(ops, groups)
    for i in range(len(after)):
        if after[i].subject.service == "web":
            versions.append(after[i].subject.version)
    assert_equal(versions, ["1.0", "2.0"])

    var none = ServiceOps()
    for group in ["alpha", "beta"]:
        for package in ["web", "cfg"]:
            if group == "beta" and package == "cfg":
                continue
            ops.put_marks_in(Optional[GroupName](GroupName.parse(group)), package, none.copy())
    assert_equal(len(halts_in(ops, groups)), 0)


# Proves: the halt a hook's check raised is worded with the host and the check that reported it, with what the host said quoted and
# escaped (a quote or a line break of the hook's stays inside the alert line), and holds the hosts that reported it alone; a halt the
# host said nothing of has no quotation; the alert of a halt that differs in host stands apart from one that does not.
# Catches: a halt a hook raised worded as an operator's, and a hook's line break inside the alert's line.
def test_a_halt_of_a_hook_names_its_host_and_check_and_quotes_what_it_said() raises:
    var said = UpdateResult(version("2.0"), Outcome.FAILED)
    said.detail = Optional[String]('bad "one"\nsecond')
    var hook = Halt("d1", "disk", version("2.0"), Optional[UpdateResult](said^), HaltOrigin.HOOK)
    assert_equal(halted_by(hook), 'd1, check disk ("bad \\"one\\"\\nsecond")')
    var silent = Halt("d1", "disk", version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK)
    assert_equal(halted_by(silent), "d1, check disk")
    var empty = UpdateResult(version("2.0"), Outcome.FAILED)
    empty.detail = Optional[String]("")
    assert_equal(
        halted_by(Halt("d1", "disk", version("2.0"), Optional[UpdateResult](empty^), HaltOrigin.HOOK)), "d1, check disk"
    )
    assert_equal(halted_by(_halt("", "1.0", HaltOrigin.OPERATOR)), "an operator")
    assert_equal(
        halt_holds(hook, " there"),
        "the hosts that reported it are ordered nothing of it there, and no host there is ordered a version it was reported at,"
        " until an operator clears the halt",
    )
    assert_equal(
        halt_holds(_halt("", "1.0", HaltOrigin.OPERATOR), ""),
        "nothing is ordered for it until an operator clears the halt",
    )

    var groups = _groups()
    var ops = OpsState()
    _halted(ops, "alpha", "web", hook.copy())
    _halted(ops, "beta", "web", Halt("d2", "disk", version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    var alerts = halts_in(ops, groups)
    assert_equal(len(alerts), 2)
    assert_equal(alerts[0].subject.host, "d1")
    assert_equal(alerts[1].subject.host, "d2")
    assert_equal(
        alerts[1].message,
        "web is halted at 2.0 by d2, check disk in host group beta: the hosts that reported it are ordered nothing of it there,"
        " and no host there is ordered a version it was reported at, until an operator clears the halt",
    )


def _state(name: String, status: Int) -> PrerequisiteState:
    return PrerequisiteState(name.copy(), PrerequisiteStatus(status), String(), String(), 0, 0, 0)


def _failed(name: String, failures: UInt32, next: UInt64, reason: String) -> PrerequisiteState:
    """A failed state of `name` with `failures` in a row, the next try at `next` and `reason`."""
    var out = _state(name, PrerequisiteStatus.PREREQUISITE_STATUS_FAILED)
    out.failures = failures
    out.next_try_unix = next
    out.reason = reason.copy()
    return out^


def _report(var states: List[PrerequisiteState]) -> PrerequisitesReport:
    return PrerequisitesReport(String(), Optional[PrerequisitesRefusal](), states^)


def _fleet(silent_on_it: List[String]) raises -> Fleet:
    """A fleet of d1, d2 and d3 whose daemons announce `prerequisites-v1`, but the hosts of `silent_on_it`, which announce no
    feature."""
    var fleet = Fleet(0, QUIET_START)
    var names = ["d1", "d2", "d3"]
    for n in range(len(names)):
        var node = Node("daemon", Platform.LINUX_X86_64, 990)
        node.announced.put(String(LEGACY), Health.HEALTHY)
        var silent = False
        for s in range(len(silent_on_it)):
            if silent_on_it[s] == names[n]:
                silent = True
        if not silent:
            node.features.append(String(FEATURE))
        fleet.note_node(id(names[n]), node^)
        fleet.record_named_in(String(LEGACY), id(names[n]), "daemon", beat("1.0"), 990)
    return fleet^


def _states(*items: PrerequisiteState) -> List[PrerequisiteState]:
    var out = List[PrerequisiteState]()
    for item in items:
        out.append(item.copy())
    return out^


# Proves: a `prerequisite_failed` alert names each host whose last report holds a failed state, with each failed prerequisite, its
# failures in a row, the next try and the reason, one alert for the host and not one for each prerequisite, at warning; a host whose
# states are pending, present, installing, not applicable, unknown or of a status that no release knows raises none; and a report of
# the same host with its state present, or no report, raises none.
# Catches: an alert for a host whose prerequisites are present, being installed or unknown, one that does not name its host, the
# prerequisite, the failures, the next try and the reason, and one that stands after the host's last report no longer holds a failure.
def test_prerequisite_failed_names_each_host_whose_last_report_holds_a_failed_state() raises:
    var reports = HostMap[PrerequisitesReport]()
    reports.put(
        "d1",
        _report(
            _states(_failed("xcode-command-line-tools", 3, UNIX + 7_200, "softwareupdate --install exited 1: no space"))
        ),
    )
    reports.put(
        "d2",
        _report(
            _states(
                _failed("xcode-command-line-tools", 1, UNIX + 60, "pkgutil exited 2"),
                _failed("another-one", 2, UNIX + 90, "it broke"),
            )
        ),
    )
    var quiet = _states(
        _state("a", PrerequisiteStatus.PREREQUISITE_STATUS_PENDING),
        _state("b", PrerequisiteStatus.PREREQUISITE_STATUS_PRESENT),
        _state("c", PrerequisiteStatus.PREREQUISITE_STATUS_INSTALLING),
        _state("d", PrerequisiteStatus.PREREQUISITE_STATUS_NOT_APPLICABLE),
        _state("e", PrerequisiteStatus.PREREQUISITE_STATUS_UNKNOWN),
        _state("f", 99),
    )
    reports.put("d3", _report(quiet^))
    var fleet = _fleet(List[String]())
    var alerts = prerequisite_failures(fleet, reports)
    var then = (
        "its daemon tries again by itself, and until it succeeds the host lacks what its host group needs"
    )
    assert_equal(len(alerts), 2)
    assert_true(alerts[0].subject == Subject.of(Kind.PREREQUISITE_FAILED, host="d1"))
    assert_equal(alerts[0].subject.kind.severity().number(), AlertSeverity.ALERT_SEVERITY_WARNING)
    assert_equal(
        alerts[0].message,
        "d1 cannot make sure of its host prerequisites (xcode-command-line-tools failed 3 in a row, next try at unix 1800007200:"
        " softwareupdate --install exited 1: no space); " + then,
    )
    assert_true(alerts[1].subject == Subject.of(Kind.PREREQUISITE_FAILED, host="d2"))
    assert_equal(
        alerts[1].message,
        "d2 cannot make sure of its host prerequisites (xcode-command-line-tools failed 1 in a row, next try at unix 1800000060:"
        " pkgutil exited 2; another-one failed 2 in a row, next try at unix 1800000090: it broke); " + then,
    )

    reports.put(
        "d1", _report(_states(_state("xcode-command-line-tools", PrerequisiteStatus.PREREQUISITE_STATUS_PRESENT)))
    )
    _ = reports.forget("d2")
    assert_equal(len(prerequisite_failures(fleet, reports)), 0)


# Proves: a failed report kept for a host that left the fleet (retired), or whose daemon no longer announces `prerequisites-v1` (rolled
# back), raises none, while the same report of a host that announces it raises its alert.
# Catches: an alert kept standing by a report the coordinator still holds for a host that can no longer clear it.
def test_prerequisite_failed_is_raised_only_for_a_host_of_the_fleet_that_announces_the_feature() raises:
    var failing = _report(_states(_failed("xcode-command-line-tools", 1, UNIX + 60, "it broke")))
    var reports = HostMap[PrerequisitesReport]()
    reports.put("d1", failing.copy())
    reports.put("d2", failing.copy())
    reports.put("gone", failing^)
    var silent = List[String]()
    silent.append("d2")
    var alerts = prerequisite_failures(_fleet(silent), reports)
    var hosts = List[String]()
    for i in range(len(alerts)):
        assert_true(alerts[i].subject.kind == Kind.PREREQUISITE_FAILED)
        hosts.append(alerts[i].subject.host)
    assert_equal(hosts, ["d1"])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
