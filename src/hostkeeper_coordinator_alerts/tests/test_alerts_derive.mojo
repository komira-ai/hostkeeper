# =============================================================================
# test_alerts_derive.mojo -- `derive`: each kind's derivation on a state built for it, with the time given (derive.mojo,
# derivations.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_tests.rs: a_healthy_fleet_has_no_alert, a_halted_service_is_a_halt,
# a_halt_says_what_the_hook_said_of_its_check, a_pending_request_waits_for_an_operator, a_host_two_daemons_report_is_a_duplicate,
# a_pending_duplicate_claim_names_both_hosts, a_failed_canary_names_its_host_while_its_version_is_bad,
# a_held_host_on_a_bad_version_is_held_on_bad_version, a_host_abandoned_while_updating_stands_while_excluded,
# a_host_silent_for_the_threshold_is_silent_and_one_just_inside_is_not, a_cert_inside_the_window_is_near_expiry_and_one_outside_is_not.
# The other five tests of that file (the order, the trusted roots, the prerequisites, the collision of a duplicate claim) are
# test_alerts_derive_more.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import LEGACY, beat, id, kbf_services, version
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import Health, Outcome, Platform, UpdateResult

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import OPERATOR_CHECK
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState, ServiceOps

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts
from hostkeeper_coordinator_alerts.derive import derive
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_derive import (
    UNIX,
    at,
    derived,
    fleet_of,
    marked,
    names,
    node,
    quiet_store,
    shown,
    subject,
    waiting,
)
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime HOLDS = (
    "the hosts that reported it are ordered nothing of it, and no host is ordered a version it was reported at, until an operator clears"
    " the halt"
)


def _halt(node_id: String, check: String, origin: HaltOrigin, report: Optional[UpdateResult] = Optional[UpdateResult]()) raises -> Halt:
    return Halt(node_id.copy(), check.copy(), version("2.0"), report.copy(), origin)


def _marks_halted(var halt: Halt) -> ServiceOps:
    var marks = ServiceOps()
    marks.halt = Optional[Halt](halt^)
    return marks^


def _marks_bad(*versions: String) raises -> ServiceOps:
    var marks = ServiceOps()
    for v in versions:
        marks.bad.append(version(v))
    return marks^


# Proves: a fleet of live hosts at a good version, nothing marked, nothing pending and a certificate far from its expiry needs no person:
# the list is empty.
# Catches: an alert raised by a healthy fleet, which an empty list from a derivation that does nothing could not tell apart from this
# one; the other tests of this file each raise one.
def test_a_healthy_fleet_has_no_alert() raises:
    var fleet = fleet_of(names("d1", "d2"), 990)
    assert_equal(len(derived(fleet, OpsState(), quiet_store())), 0)


# Proves: a halt a host raised is `halt` naming the service, the host and the target, with the check; an operator's halt names no host;
# a halt of a service the rollout file does not define, or a service with marks and no halt, is none.
# Catches: a halted fleet the alerts miss, an operator's halt blamed on a host, an alert of a service the coordinator does not manage.
def test_a_halted_service_is_a_halt() raises:
    var fleet = fleet_of(names("d1"), 990)
    var ops = marked(_marks_halted(_halt("d1", "disk_full", HaltOrigin.HOOK)))
    _ = ops.services.insert("gone", _marks_halted(_halt("d9", "disk_full", HaltOrigin.HOOK)))
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.HALT, "kbf", "d1", "2.0"),
            "kbf is halted at 2.0 by d1, check disk_full: " + String(HOLDS),
            Said(),
        )
    )
    assert_equal(shown(derived(fleet, ops, quiet_store())), shown(want))

    var operators = marked(_marks_halted(_halt("", String(OPERATOR_CHECK), HaltOrigin.OPERATOR)))
    var operator_wants = List[Alert]()
    operator_wants.append(
        Alert(
            subject(Kind.HALT, "kbf", "", "2.0"),
            "kbf is halted at 2.0 by an operator: nothing is ordered for it until an operator clears the halt",
            Said(),
        )
    )
    assert_equal(shown(derived(fleet, operators, quiet_store())), shown(operator_wants))

    assert_equal(len(derived(fleet, marked(_marks_bad("0.9")), quiet_store())), 0)


def halted(fleet: FleetState, detail: Optional[String]) raises -> String:
    """The message of the one alert of a halt of `state_invalid` by d1 whose report says `detail`."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.detail = detail.copy()
    var ops = marked(_marks_halted(_halt("d1", "state_invalid", HaltOrigin.HOOK, Optional[UpdateResult](report^))))
    var alerts = derived(fleet, ops, quiet_store())
    assert_equal(len(alerts), 1)
    return alerts[0].message.copy()


# Proves: a halt whose report carries the hook's detail says it after the check, in quotes, a quote or a line break of it escaped; a
# report with an empty detail, or none, gives the message as before.
# Catches: a halt an operator cannot act on because the alert names only the check (`state_invalid`) and not what the hook said of it.
def test_a_halt_says_what_the_hook_said_of_its_check() raises:
    var fleet = fleet_of(names("d1"), 990)
    var head = String("kbf is halted at 2.0 by d1, check state_invalid")
    assert_equal(
        halted(fleet, Optional[String]("state_root: owned by uid 501")),
        head + ' ("state_root: owned by uid 501"): ' + String(HOLDS),
    )
    assert_equal(
        halted(fleet, Optional[String]('owner "js"\nmode 0755')),
        head + ' ("owner \\"js\\"\\nmode 0755"): ' + String(HOLDS),
    )
    var plain = head + ": " + String(HOLDS)
    assert_equal(halted(fleet, Optional[String]("")), plain)
    assert_equal(halted(fleet, Optional[String]()), plain)


# Proves: a pending request that is no duplicate claim is `waiting_for_operator`, naming the request, and a renewal's names the host it
# renews.
# Catches: a host that asked to enroll left with no one told, and a renewal not told apart.
def test_a_pending_request_waits_for_an_operator() raises:
    var store = quiet_store()
    var renewal = waiting("cd", False, Optional[String]())
    renewal.renewal_of = Optional[String]("db-1")
    store.waiting.append(waiting("ab", False, Optional[String]()))
    store.waiting.append(renewal^)
    var found = derived(fleet_of(List[String](), 0), OpsState(), store)
    var first = Subject.of(Kind.WAITING_FOR_OPERATOR, request="ab" * 32)
    var second = Subject.of(Kind.WAITING_FOR_OPERATOR, host="db-1", request="cd" * 32)
    var want = List[Alert]()
    want.append(
        Alert(
            first^,
            "request "
            + "ab" * 32
            + " (a host's enrollment, received at unix "
            + String(UNIX + 10)
            + ") waits for an operator's approval",
            Said(),
        )
    )
    want.append(
        Alert(
            second^,
            "request "
            + "cd" * 32
            + " (the renewal of db-1, received at unix "
            + String(UNIX + 10)
            + ") waits for an operator's approval",
            Said(),
        )
    )
    assert_equal(shown(found), shown(want))


# Proves: a host the enrollment store marks duplicate is `duplicate`, critical.
# Catches: a cloned disk ordered nothing with no one told.
def test_a_host_two_daemons_report_is_a_duplicate() raises:
    var store = quiet_store()
    _ = store.duplicates.add("d1")
    var found = derived(fleet_of(names("d1"), 990), OpsState(), store)
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.DUPLICATE, "", "d1", ""),
            "two live daemons report the identity of d1 (a cloned disk): it is ordered nothing until a new key replaces it",
            Said(),
        )
    )
    assert_equal(shown(found), shown(want))
    assert_true(found[0].subject.kind.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))


# Proves: a pending duplicate claim is `duplicate_claim_pending` and not also `waiting_for_operator`; it names the request and the
# enrolled host whose identity it claims, and says "another host or request" when no enrolled host is known.
# Catches: a claim that would take over a host's identity listed as an ordinary request, or listed twice, and a claim that names the
# wrong host.
def test_a_pending_duplicate_claim_names_both_hosts() raises:
    var store = quiet_store()
    store.waiting.append(waiting("ab", True, Optional[String]("db-1")))
    store.waiting.append(waiting("cd", True, Optional[String]()))
    var found = derived(fleet_of(List[String](), 0), OpsState(), store)
    var want = List[Alert]()
    want.append(
        Alert(
            Subject.of(Kind.DUPLICATE_CLAIM_PENDING, request="ab" * 32, other_host="db-1"),
            "request " + "ab" * 32 + " claims an identity db-1 has: approve it only with replace, or leave it",
            Said(),
        )
    )
    want.append(
        Alert(
            Subject.of(Kind.DUPLICATE_CLAIM_PENDING, request="cd" * 32),
            "request " + "cd" * 32 + " claims an identity another host or request has: approve it only with replace, or leave it",
            Said(),
        )
    )
    assert_equal(shown(found), shown(want))


# Proves: a canary failure the reconcile noted is `failed_canary` naming the canary host, the service and the version, while the
# version is marked bad; unmarked, or with no marks of the service at all, it is none.
# Catches: a failed canary missing from the alerts (the gap the Fleet page had), one named without its host, and one that outlives the
# operator's unmark.
def test_a_failed_canary_names_its_host_while_its_version_is_bad() raises:
    var fleet = fleet_of(names("d1", "d2"), 990)
    fleet.note_failed_canary(String(LEGACY), version("2.0"), "d1")
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.FAILED_CANARY, "kbf", "d1", "2.0"),
            "d1, a canary of kbf, failed 2.0: it is marked bad and rolled back",
            Said(),
        )
    )
    assert_equal(shown(derived(fleet, marked(_marks_bad("2.0")), quiet_store())), shown(want))
    assert_equal(len(derived(fleet, marked(ServiceOps()), quiet_store())), 0)
    assert_equal(len(derived(fleet, OpsState(), quiet_store())), 0)


# Proves: a held host that runs a version marked bad is `held_on_bad_version` naming the host, the service and the version; an unheld
# host on it, and a held host on a good version, are none.
# Catches: a hold that keeps a host on a bad version with no one told, and an alert for a host the rollout moves off it anyway.
def test_a_held_host_on_a_bad_version_is_held_on_bad_version() raises:
    var fleet = FleetState(0, QUIET_START)
    var running = List[String]()
    running.append("2.0")
    running.append("2.0")
    running.append("1.0")
    var hosts = names("d1", "d2", "d3")
    for i in range(3):
        fleet.note_node(id(hosts[i]), node(990))
        fleet.record_named_in(String(LEGACY), id(hosts[i]), "daemon", beat(running[i]), 990)
    var ops = marked(_marks_bad("2.0"))
    for held in names("d1", "d3"):
        ops.holds.append(
            HoldMark(String(LEGACY), HoldScope(HoldScope.HOST, String(held)), "disk swap", "operator", UNIX)
        )
    fleet.fleet.set_marks(marks_of(ops))
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.HELD_ON_BAD_VERSION, "kbf", "d1", "2.0"),
            "an operator holds d1 on kbf 2.0, which is marked bad: it is not ordered off it until the hold is released",
            Said(),
        )
    )
    assert_equal(shown(derived(fleet, ops, quiet_store())), shown(want))


def _abandon(service: Optional[String], node: Optional[String], reason: Optional[String]) -> AuditEntry:
    """An `exclude_abandon` audit entry of `service` and `node`, with `reason`."""
    var entry = AuditEntry.new("operator", "exclude_abandon")
    entry.service = service.copy()
    entry.node_id = node.copy()
    entry.reason = reason.copy()
    return entry^


def _plain(action: String, node: String) -> AuditEntry:
    """A change of `action` (`include`, `exclude`) of kbf on `node`."""
    var entry = AuditEntry.new("operator", action)
    entry.service = Optional[String](String(LEGACY))
    entry.node_id = Optional[String](node.copy())
    return entry^


def _some(text: String) -> Optional[String]:
    return Optional[String](text.copy())


# Proves: an `exclude_abandon` the ops state keeps is `abandoned_while_updating` while its host stays excluded, with the operator's
# reason; once the host is included again it is none; an abandon followed by an include and then a plain exclude of the pair is none
# (the host is excluded, but not because it was abandoned); and so are an entry of another action, of a service the coordinator does
# not manage, and an entry that names no service or no host.
# Catches: a host abandoned mid-update with no one told, an alert that stands after the operator took the host back, and a later plain
# exclusion reported as an abandon.
def test_a_host_abandoned_while_updating_stands_while_excluded() raises:
    var fleet = fleet_of(List[String](), 0)
    var ops = OpsState()
    ops.audit.append(AuditEntry.new("operator", "exclude"))
    ops.audit.append(_abandon(_some("kbf"), _some("d1"), _some("host gone; possibly_mid_update")))
    ops.audit.append(_abandon(_some("kbf"), _some("d2"), Optional[String]()))
    ops.audit.append(_abandon(_some("gone"), _some("d1"), Optional[String]()))
    ops.audit.append(_abandon(Optional[String](), _some("d1"), Optional[String]()))
    ops.audit.append(_abandon(_some("kbf"), Optional[String](), Optional[String]()))
    ops.audit.append(_abandon(_some("kbf"), _some("d3"), Optional[String]()))
    ops.audit.append(_abandon(_some("kbf"), _some("d4"), Optional[String]()))
    ops.audit.append(_plain("include", "d4"))
    ops.audit.append(_plain("exclude", "d4"))
    for host in names("d1", "d2", "d4"):
        ops.excluded.append(Exclusion(String(LEGACY), String(host), "host gone"))
    ops.excluded.append(Exclusion("gone", "d1", "host gone"))
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.ABANDONED_WHILE_UPDATING, "kbf", "d1", ""),
            "an operator abandoned d1 while it may have been updating kbf (host gone; possibly_mid_update): its update slot was freed,"
            " and it stays excluded until included",
            Said(),
        )
    )
    want.append(
        Alert(
            subject(Kind.ABANDONED_WHILE_UPDATING, "kbf", "d2", ""),
            "an operator abandoned d2 while it may have been updating kbf (no reason): its update slot was freed, and it stays"
            " excluded until included",
            Said(),
        )
    )
    assert_equal(shown(derived(fleet, ops, quiet_store())), shown(want))
    ops.excluded.clear()
    assert_equal(len(derived(fleet, ops, quiet_store())), 0)


# Proves: by the clock given, a host whose last heartbeat is exactly the silent threshold old is `silent_host`, and one heard a second
# later is none.
# Catches: a host gone quiet with no one told, a threshold off by one, and a silence measured by any clock but the one given.
def test_a_host_silent_for_the_threshold_is_silent_and_one_just_inside_is_not() raises:
    var thresholds = Thresholds()
    thresholds.silent_after = 300
    var fleet = fleet_of(names("d1"), 700)
    fleet.note_node(id("d2"), node(701))
    var found = derive(fleet, OpsState(), kbf_services(), quiet_store(), at(1_000), thresholds)
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.SILENT_HOST, "", "d1", ""),
            "d1 has not heartbeated for 300 s (the threshold is 300 s)",
            Said(),
        )
    )
    assert_equal(shown(found), shown(want))
    var earlier = derive(fleet, OpsState(), kbf_services(), quiet_store(), at(999), thresholds)
    assert_equal(len(earlier), 0)


def _cert_alerts(not_after: Optional[UInt64]) raises -> List[Alert]:
    """The alerts of a certificate that expires at `not_after`, at 1000, with a window of 600 s."""
    var store = EnrollmentFacts()
    store.server_not_after = not_after.copy()
    var thresholds = Thresholds()
    thresholds.cert_window_secs = 600
    return derive(fleet_of(List[String](), 0), OpsState(), Services(), store, at(1_000), thresholds)


def _cert_alert(message: String) -> List[Alert]:
    var out = List[Alert]()
    out.append(
        Alert(
            Subject.of(Kind.CERT_NEAR_EXPIRY),
            "the certificate the coordinator serves its hosts " + message + ": its renewal is failing (see the coordinator's log)",
            Said(),
        )
    )
    return out^


# Proves: the certificate the coordinator serves its hosts is `cert_near_expiry` when it expires inside the window (one second inside),
# and once it has expired; at the window's edge, and with no enrollment store, it is none.
# Catches: a renewal failing unseen until the hosts are refused, and a window off by one.
def test_a_cert_inside_the_window_is_near_expiry_and_one_outside_is_not() raises:
    var now = UNIX + 1_000
    assert_equal(
        shown(_cert_alerts(Optional[UInt64](now + 599))),
        shown(_cert_alert("expires at unix " + String(now + 599) + ", in 599 s")),
    )
    assert_equal(len(_cert_alerts(Optional[UInt64](now + 600))), 0)
    assert_equal(shown(_cert_alerts(Optional[UInt64](now))), shown(_cert_alert("expired at unix " + String(now))))
    assert_equal(len(_cert_alerts(Optional[UInt64]())), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
