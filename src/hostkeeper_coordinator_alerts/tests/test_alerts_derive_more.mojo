# =============================================================================
# test_alerts_derive_more.mojo -- `derive`: the order of the alerts, the trusted roots, the prerequisites, the database lost, and whom a
# duplicate claim collides with (derive.mojo, derivations.mojo, collides.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_tests.rs: alerts_come_by_kind_then_service_and_host (its order; the log tokens, wire
# values and severities of the kinds are test_alerts_kind.mojo's), trusted_root_names_each_host_whose_root_needs_attention,
# a_duplicate_claim_collides_with_the_host_whose_identity_it_shares, and the two `prerequisite_failed_*` tests (ported over
# `prerequisite_failures` in test_alerts_groups.mojo) as one derive-level test. The other tests of that file are test_alerts_derive.mojo's.
#
# New: `test_derive_runs_the_prerequisite_failures_over_the_facts`, `test_the_database_lost_is_an_alert_and_a_kind_of_no_host`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.testing import LEGACY, beat, id, version
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.rows import RecordedApproval, RequestView, STATE_DUPLICATE_CLAIM
from hostkeeper_enrollment.testing import claims as claims_of
from hostkeeper_enrollment.testing import host_id as enrolled_id
from hostkeeper_enrollment_store.store import Claims
from hostkeeper_proto.agent import PrerequisiteState, PrerequisiteStatus, PrerequisitesRefusal, PrerequisitesReport
from hostkeeper_proto.agent import TrustedRootReason
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import UpdateResult

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_groups.prerequisites import FEATURE
from hostkeeper_coordinator_store.halts import Halt, HaltOrigin
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.collides import collides_with
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_derive import UNIX, derived, fleet_of, marked, names, node, quiet_store, shown, subject


def _marks_bad(*versions: String) raises -> ServiceOps:
    var marks = ServiceOps()
    for v in versions:
        marks.bad.append(version(v))
    return marks^


# Proves: alerts of several kinds come in the order of their kinds, then by service and host, whatever order the derivations found them
# in.
# Catches: an answer whose order moves from one call to the next.
def test_alerts_come_by_kind_then_service_and_host() raises:
    var fleet = fleet_of(names("d2", "d1"), 0)
    fleet.note_failed_canary(String(LEGACY), version("2.0"), "d2")
    var marks = _marks_bad("2.0")
    marks.halt = Optional[Halt](Halt("d2", "disk_full", version("2.0"), Optional[UpdateResult](), HaltOrigin.HOOK))
    var ops = marked(marks^)
    var store = quiet_store()
    _ = store.duplicates.add("d2")
    _ = store.duplicates.add("d1")
    var found = derived(fleet, ops, store)
    var kinds = List[String]()
    for i in range(len(found)):
        kinds.append(String(found[i].subject.kind.log_token()) + " " + found[i].subject.host)
    assert_equal(
        kinds,
        ["halt d2", "duplicate d1", "duplicate d2", "canary_failed d2", "silent_host d1", "silent_host d2"],
    )


def _root(mut fleet: FleetState, host: String, age: Optional[UInt64], reason: Int) raises:
    fleet.note_node(id(host), node(990))
    fleet.note_cert(id(host), beat("1.0"), TrustedRootSaid(age.copy(), TrustedRootReason(reason)), UNIX)


# Proves: of five live hosts, the stale, missing and unparseable ones each raise one warning naming the host, the reason and the age it
# said (none for the missing one), in host order, and the hosts whose root needs no attention or said nothing of it raise none.
# Catches: a `trusted_root` alert for a host whose root needs no attention or is unknown, one that does not name its host, its reason or
# its age, and one host's reason put on another.
def test_trusted_root_names_each_host_whose_root_needs_attention() raises:
    var fleet = FleetState(0, QUIET_START)
    _root(fleet, "d1", Optional[UInt64](91 * 86_400), TrustedRootReason.TRUSTED_ROOT_REASON_STALE)
    _root(fleet, "d2", Optional[UInt64](60), TrustedRootReason.TRUSTED_ROOT_REASON_NONE)
    _root(fleet, "d3", Optional[UInt64](), TrustedRootReason.TRUSTED_ROOT_REASON_MISSING)
    _root(fleet, "d4", Optional[UInt64](), TrustedRootReason.TRUSTED_ROOT_REASON_UNSPECIFIED)
    _root(fleet, "d5", Optional[UInt64](0), TrustedRootReason.TRUSTED_ROOT_REASON_UNPARSEABLE)
    var found = derived(fleet, OpsState(), quiet_store())
    var then = String("update hostkeeper on it, or copy a current root to it")
    var want = List[Alert]()
    want.append(
        Alert(
            subject(Kind.TRUSTED_ROOT, "", "d1", ""),
            "d1 reports its Sigstore trusted root stale (7862400 s old): its package checks go on, and refuse every package signed"
            " after a Sigstore key rotation the root does not hold; "
            + then,
            Said(),
        )
    )
    want.append(
        Alert(
            subject(Kind.TRUSTED_ROOT, "", "d3", ""),
            "d3 reports its Sigstore trusted root missing (no age): its package checks fail; " + then,
            Said(),
        )
    )
    want.append(
        Alert(
            subject(Kind.TRUSTED_ROOT, "", "d5", ""),
            "d5 reports its Sigstore trusted root unparseable (0 s old): its package checks fail; " + then,
            Said(),
        )
    )
    assert_equal(shown(found), shown(want))
    for i in range(len(found)):
        assert_true(found[i].subject.kind.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))


# Proves: a host of the fleet that announces `prerequisites-v1` and whose last report holds a failed state raises `prerequisite_failed`
# through `derive`, and a report kept for a host the fleet does not hold, or whose daemon announces no such feature, raises none.
# Catches: a derivation that leaves the prerequisites of the facts out, or reads them for a host that cannot clear them.
def test_derive_runs_the_prerequisite_failures_over_the_facts() raises:
    var fleet = FleetState(0, QUIET_START)
    for host in names("d1", "d2"):
        var heard = node(990)
        if host == "d1":
            heard.features.append(String(FEATURE))
        fleet.note_node(id(String(host)), heard^)
        fleet.record_named_in(String(LEGACY), id(String(host)), "daemon", beat("1.0"), 990)
    var failed = PrerequisiteState(
        "xcode-command-line-tools",
        PrerequisiteStatus(PrerequisiteStatus.PREREQUISITE_STATUS_FAILED),
        "it broke",
        String(),
        1,
        UNIX + 60,
        0,
    )
    var states = List[PrerequisiteState]()
    states.append(failed^)
    var report = PrerequisitesReport(String(), Optional[PrerequisitesRefusal](), states^)
    var store = quiet_store()
    for host in names("d1", "d2", "gone"):
        store.prerequisites.put(String(host), report.copy())
    var found = derived(fleet, OpsState(), store)
    assert_equal(len(found), 1)
    assert_true(found[0].subject == Subject.of(Kind.PREREQUISITE_FAILED, host="d1"))


# Proves: the database lost is the alert `store_unreachable`, critical and about no host, while the fleet says it is lost, and none
# otherwise.
# Catches: a lost database that no one is told of, and one told when it is back.
def test_the_database_lost_is_an_alert_and_a_kind_of_no_host() raises:
    var fleet = fleet_of(List[String](), 0)
    assert_equal(len(derived(fleet, OpsState(), quiet_store())), 0)
    fleet.fleet.store_lost = True
    var found = derived(fleet, OpsState(), quiet_store())
    assert_equal(len(found), 1)
    assert_true(found[0].subject == Subject.of(Kind.STORE_UNREACHABLE))
    assert_equal(
        found[0].message,
        "the session with the database is lost: nothing is ordered, a change that lowers protection is refused, and one that raises"
        " it stands in memory until the session is back",
    )
    assert_true(found[0].subject.kind.severity() == AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))


def _request(byte: String, var claims: Claims, renewal_of: Optional[String] = Optional[String]()) raises -> RequestView:
    var renews = Optional[HostId]()
    if renewal_of:
        renews = Optional[HostId](enrolled_id(renewal_of.value()))
    var key = KeyHash.from_hex(byte * 32)
    return RequestView(key.take(), STATE_DUPLICATE_CLAIM, claims^, String(), UNIX, renews^, 0, Optional[HostId](), False, 0, 0)


def _approved(byte: String, host: String, var claims: Claims) raises -> RecordedApproval:
    var key = KeyHash.from_hex(byte * 32)
    return RecordedApproval(
        key.take(), host.copy(), "storage", String(), List[String](), False, "operator", UNIX, "racked", claims^, False
    )


def _claims(machine_id: String, *macs: String) -> Claims:
    var out = claims_of(machine_id)
    for mac in macs:
        out.addresses.append(String(mac))
    return out^


# Proves: a duplicate claim collides with the host it renews; else with the host of a recorded approval that has its machine id, or one
# of its universally administered MACs; an approval of the request itself, an empty machine id and a locally administered MAC match
# nothing.
# Catches: a duplicate claim that names a host it does not share an identity with, or none when it does.
def test_a_duplicate_claim_collides_with_the_host_whose_identity_it_shares() raises:
    var approvals = List[RecordedApproval]()
    approvals.append(_approved("01", "own", _claims("m-0")))
    approvals.append(_approved("02", "db-1", _claims("m-1", "0c:c4:7a:00:00:02")))
    approvals.append(_approved("03", "db-2", _claims("", "02:00:00:00:00:01")))
    var renewal = _request("09", _claims("m-9"), Optional[String]("db-7"))
    assert_equal(collides_with(renewal, approvals).value(), "db-7")
    assert_equal(collides_with(_request("09", _claims("m-1")), approvals).value(), "db-1")
    assert_equal(collides_with(_request("09", _claims("m-9", "0c-c4-7a-00-00-02")), approvals).value(), "db-1")
    assert_true(not collides_with(_request("01", _claims("m-0")), approvals))
    assert_true(not collides_with(_request("09", _claims("", "02:00:00:00:00:01")), approvals))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
