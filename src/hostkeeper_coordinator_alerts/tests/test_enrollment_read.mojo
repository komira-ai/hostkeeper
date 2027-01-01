# =============================================================================
# test_enrollment_read.mojo -- what the alerts read of the enrollment (enrollment_read.mojo): the requests waiting, the approvals read
# only for a duplicate claim, the hosts the store marks duplicate, the certificate's expiry; nothing without an enrollment; and the
# coordinator's own `Enrollment` read through `StoredEnrollment`.
# =============================================================================
#
# Ports the reading half of `Coordinator::enrollment_facts` (alerts.rs), which crates/hostkeeper-coordinator/src/alerts_coordinator_tests.rs
# `the_enrollment_store_alerts_read_the_store` proves through a whole coordinator and a real enrollment store: the waiting request
# names its request and its renewal, a duplicate claim names the enrolled host it collides with, and a host the store marks duplicate
# is in the facts.
#
# New: all of them (the Rust reads its store through a file system the test runs in).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_enrollment.testing import enroll_request
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId as EnrolledId
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.rows import RecordedApproval, RequestView, STATE_DUPLICATE_CLAIM, STATE_PENDING
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.testing import HostKey, SettableClock, fixture_ca
from hostkeeper_enrollment.testing import claims as claims_of
from hostkeeper_enrollment.testing import host_id as enrolled_id
from hostkeeper_wire import HostId

from hostkeeper_coordinator_alerts.enrollment_read import NoEnrollment, StoredEnrollment, enrollment_facts
from hostkeeper_coordinator_alerts.testing_observe import FakeEnrollment

comptime UNIX: UInt64 = 1_800_000_000


def _view(byte: String, state: Int, renewal_of: Optional[String] = Optional[String]()) raises -> RequestView:
    var renews = Optional[EnrolledId]()
    if renewal_of:
        renews = Optional[EnrolledId](enrolled_id(renewal_of.value()))
    var key = KeyHash.from_hex(byte * 32)
    return RequestView(key.take(), state, claims_of("machine-1"), String(), UNIX, renews^, 0, Optional[EnrolledId](), False, 0, 0)


def _heard(*names: String) raises -> List[HostId]:
    var out = List[HostId]()
    for name in names:
        out.append(HostId.parse(name))
    return out^


# Proves: a coordinator with no enrollment store has no facts of one: nothing waits, no host is duplicate, no certificate expires.
# Catches: facts invented for a coordinator without `--enrollment-dir`, whose certificate would then be near its expiry at once.
def test_no_enrollment_makes_no_facts() raises:
    var none = NoEnrollment()
    var facts = enrollment_facts(none, _heard("d1"))
    assert_equal(len(facts.waiting), 0)
    assert_equal(len(facts.duplicates), 0)
    assert_false(Bool(facts.server_not_after))
    assert_equal(len(none.pending()), 0)
    assert_equal(len(none.recorded_approvals()), 0)
    assert_false(none.is_duplicate(HostId.parse("d1")))
    assert_equal(none.server_not_after(), 0)


# Proves: a pending request is a waiting request naming its id in hex, the time it was posted and the host it renews; the approvals
# are not read while no duplicate claim waits; the hosts heard that the store marks duplicate are in the facts, and the expiry of the
# certificate is the store's.
# Catches: the approvals read at every observation, a renewal left out, a host the store does not mark in the duplicates, and an expiry
# of another certificate.
def test_the_facts_of_a_store_name_each_request_and_the_hosts_it_marks_duplicate() raises:
    var store = FakeEnrollment()
    store.present = True
    store.views.append(_view("0a", STATE_PENDING, Optional[String]("db-7")))
    store.duplicates.append("d2")
    store.not_after = UNIX + 99
    var facts = enrollment_facts(store, _heard("d1", "d2"))
    assert_equal(len(facts.waiting), 1)
    assert_equal(facts.waiting[0].request_id, "0a" * 32)
    assert_equal(facts.waiting[0].posted_unix, UNIX)
    assert_equal(facts.waiting[0].renewal_of.value(), "db-7")
    assert_false(facts.waiting[0].duplicate_claim)
    assert_false(Bool(facts.waiting[0].other_host))
    assert_equal(store.approvals_read, 0)
    assert_false(facts.duplicates.contains("d1"))
    assert_true(facts.duplicates.contains("d2"))
    assert_equal(facts.server_not_after.value(), UNIX + 99)


# Proves: a duplicate claim names the enrolled host it collides with (the host of a recorded approval that has its machine id), and the
# approvals are read once for any number of duplicate claims.
# Catches: a duplicate claim that names no host, and the approvals read once for each claim.
def test_a_duplicate_claim_names_the_host_it_collides_with() raises:
    var store = FakeEnrollment()
    store.present = True
    store.views.append(_view("0a", STATE_DUPLICATE_CLAIM))
    store.views.append(_view("0b", STATE_DUPLICATE_CLAIM))
    store.views.append(_view("0c", STATE_PENDING))
    var key = KeyHash.from_hex("01" * 32)
    store.approvals.append(
        RecordedApproval(
            key.take(), "s1", "storage", String(), List[String](), False, "operator", UNIX, "racked", claims_of("machine-1"), False
        )
    )
    var facts = enrollment_facts(store, _heard("s1"))
    assert_equal(len(facts.waiting), 3)
    assert_true(facts.waiting[0].duplicate_claim)
    assert_equal(facts.waiting[0].other_host.value(), "s1")
    assert_equal(facts.waiting[1].other_host.value(), "s1")
    assert_false(facts.waiting[2].duplicate_claim)
    assert_false(Bool(facts.waiting[2].other_host))
    assert_equal(store.approvals_read, 1)


# Proves: the coordinator's own enrollment is read as it holds it: a posted request waits, as of the time its clock reads, with no
# approvals and no host duplicate, and the certificate expires when the listener's says.
# Catches: the requests read from a store that is not the coordinator's, and a certificate expiry that is not passed through.
def test_the_coordinators_own_enrollment_is_read_through_its_store() raises:
    var clock = SettableClock(UNIX)
    var enrollment = Enrollment[MemoryRecords, SettableClock, MemoryOps, FixedRandom](
        EnrollmentStore[MemoryRecords](MemoryRecords()), fixture_ca(clock), clock.copy(), MemoryOps(), FixedRandom()
    )
    var key = HostKey.new()
    _ = enrollment.enroll(enroll_request(key, "machine-1"))
    var stored = StoredEnrollment[MemoryRecords, SettableClock, MemoryOps, FixedRandom](enrollment^, UNIX + 5)
    assert_true(stored.held())
    var facts = enrollment_facts(stored, _heard("d1"))
    assert_equal(len(facts.waiting), 1)
    assert_equal(facts.waiting[0].request_id, key.key_hash().to_hex())
    assert_false(facts.waiting[0].duplicate_claim)
    assert_equal(len(facts.duplicates), 0)
    assert_equal(facts.server_not_after.value(), UNIX + 5)
    assert_equal(len(stored.recorded_approvals()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
