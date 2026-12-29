# =============================================================================
# test_records_conformance.mojo -- the records port's conformance suite on the fake, the suite's own negative cases, and what
# only the fake's all-or-nothing commit and its places give.
# =============================================================================
#
# Ports crates/hostkeeper-enrollment/tests/records.rs: `the_records_conformance_suite_passes_on_the_files_and_the_fake` (the
# fake's half), `the_records_suite_fails_against_records_that_break_each_clause`, `each_record_is_named_where_it_is_kept`
# (the fake's places and its debug text), `a_failed_commit_on_the_fake_leaves_every_record_as_it_was` and
# `a_deny_whose_request_cannot_be_read_still_denies_the_host` (over the fake). The Postgres store's half of the suite is
# test_pg_records.mojo.
#
# Not ported, and why:
#   records.rs `the_conformance_suite_passes_on_the_files_and_the_fake`' files half, `each_record_is_named_where_it_is_kept`'
#     file paths, `an_approval_and_its_nonce_land_together`' files half, `the_files_let_a_nonce_mark_fail_quietly_only_after_
#     its_own_approval` and `one_certificate_and_one_serial_per_request_and_round_over_the_files_and_the_fake`' files half:
#     they are about FileRecords (Decision D5: the Mojo coordinator serves Postgres only). The fake's half of the last two
#     is test_store_nonce.mojo's and test_store_issue.mojo's.
# The suite reports the first failing clause (`run_all`), and the Rust test lists every failing clause; here each clause is
# run on its own with `run_clause`, which is the same list.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower

from hostkeeper_enrollment.conformance import clause_names, run_all, run_clause
from hostkeeper_enrollment.conformance_flawed import (
    Backwards,
    Defect,
    DropsUnknown,
    FirstWins,
    Flawed,
    FlawedSubject,
    ForgetsReservation,
    Forgetful,
    Ghost,
    HalfCommit,
    KeepsBeforeUnkeyed,
    LockOnce,
    SameSerial,
    ShortId,
    Unchecked,
    Unsorted,
    WideMark,
    WideRunning,
    WideServing,
    WritesWhenFailing,
    Down,
)
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, Seen
from hostkeeper_enrollment.rows import HostHeld
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import ApproveError, StoreError as EnrollStoreError
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny, retire
from hostkeeper_enrollment.testing import (
    NOW,
    FailingFactory,
    FlawedFactory,
    HostKey,
    MemoryFactory,
    decision,
    host_id,
    new_request,
)
from hostkeeper_enrollment_store.store import Host, Running

comptime Store = EnrollmentStore[MemoryRecords]


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _expected_clauses() -> List[String]:
    var out = List[String]()
    out.append("Empty")
    out.append("RoundTrip")
    out.append("Overwrite")
    out.append("RequestsInOrder")
    out.append("HostIdsSorted")
    out.append("Serial")
    out.append("HostMarks")
    out.append("FailedCommit")
    out.append("Unkeyed")
    out.append("Lock")
    out.append("Checked")
    return out^


# Proves: the suite names its eleven clauses in order, passes every one of them, alone and all together, on the in-memory
# fake: a record loads back field for field, lists are in order and keep an unknown state, a serial is taken once, a mark
# changes no other field, a failed or refused commit writes nothing, a lock can be taken again.
# Catches: the fake breaking a clause of the contract; a suite that skips a clause or reports a clause under another name.
def test_the_records_conformance_suite_passes_on_the_fake() raises:
    var names = clause_names()
    var expected = _expected_clauses()
    assert_equal(len(names), len(expected))
    for i in range(len(names)):
        assert_equal(names[i], expected[i])
    for name in names:
        assert_false(Bool(run_clause(name, MemoryFactory())), name)
    assert_false(Bool(run_all(MemoryFactory())))


def _trips[D: Defect](clause: String, label: String) raises:
    """The suite fails the records with the defect `D` at the clause named, run alone and as a whole."""
    var alone = run_clause(clause, FlawedFactory[D]())
    assert_true(Bool(alone), label)
    assert_equal(alone.value().clause, clause, label)
    assert_true(Bool(run_all(FlawedFactory[D]())), label)


# Proves: against the fake wrong in one way each, the clause that names the fault fails (sixteen defects, each named beside
# its clause), the failure naming the clause and carrying a reason; and against records that are down every one of the eleven
# clauses fails, the first reporting `Empty: a load: no host down was approved`.
# Catches: a suite that passes records wrong in a way it claims to catch, or one that reports the wrong clause, or one that
# turns a store error into a pass.
def test_the_records_suite_fails_against_records_that_break_each_clause() raises:
    _trips[Ghost]("Empty", "Ghost")
    _trips[HalfCommit]("RoundTrip", "HalfCommit")
    _trips[Forgetful]("RoundTrip", "Forgetful")
    _trips[FirstWins]("Overwrite", "FirstWins")
    _trips[Backwards]("RequestsInOrder", "Backwards")
    _trips[DropsUnknown]("RequestsInOrder", "DropsUnknown")
    _trips[Unsorted]("HostIdsSorted", "Unsorted")
    _trips[SameSerial]("Serial", "SameSerial")
    _trips[ForgetsReservation]("Serial", "ForgetsReservation")
    _trips[WideMark]("HostMarks", "WideMark")
    _trips[WideServing]("HostMarks", "WideServing")
    _trips[WideRunning]("HostMarks", "WideRunning")
    _trips[WritesWhenFailing]("FailedCommit", "WritesWhenFailing")
    _trips[KeepsBeforeUnkeyed]("Unkeyed", "KeepsBeforeUnkeyed")
    _trips[LockOnce]("Lock", "LockOnce")
    _trips[Unchecked]("Checked", "Unchecked")

    for name in clause_names():
        var down = run_clause(name, FlawedFactory[Down]())
        assert_true(Bool(down), name)
        assert_equal(down.value().clause, name, name)
    var failure = run_all(FlawedFactory[Down]())
    assert_true(Bool(failure))
    assert_equal(String(failure.value()), "Empty: a load: no host down was approved")


# Proves: the fake names each record where it is kept, by its kind and key (the debug text of the store over it names the
# fake): requests, issued certificates, hosts, deny rows, Mac nonces by the hex of their hash, and the serial counter; a
# record key gives the same place as the fake.
# Catches: an error about a record that does not say where the record is.
def test_each_record_is_named_where_it_is_kept() raises:
    var records = MemoryRecords()
    var id = KeyHash.of_spki(Span(_bytes("a key")))
    var hash = MacNonceHash.of(Span(_bytes("a nonce")))
    var nonce = hex_lower(Span(hash.as_bytes()))
    var web = host_id("web-1")
    var keys = List[RecordKey]()
    keys.append(RecordKey.request(id))
    keys.append(RecordKey.issued(id))
    keys.append(RecordKey.host_key(web))
    keys.append(RecordKey.deny(web))
    keys.append(RecordKey.mac_nonce(hash))
    keys.append(RecordKey.serial())
    var expected = List[String]()
    expected.append("memory/requests/" + String(id))
    expected.append("memory/issued/" + String(id))
    expected.append("memory/hosts/web-1")
    expected.append("memory/deny/web-1")
    expected.append("memory/mac-nonces/" + nonce)
    expected.append("memory/serial")
    for i in range(len(keys)):
        assert_equal(records.place(keys[i]), expected[i])
        assert_equal(keys[i].place(), expected[i])
    assert_equal(String(records), "MemoryRecords")
    assert_equal(String(Store(MemoryRecords())), "EnrollmentStore(MemoryRecords)")


def _try_approve(mut store: Store, id: KeyHash, host: String, replace: Bool) raises -> Optional[ApproveError]:
    try:
        _ = approve(store, id, id, decision(host, replace), NOW)
    except e:
        return Optional[ApproveError](e^)
    return Optional[ApproveError]()


# Proves: an approval that clears a deny row writes the deny row, the host and the request in one commit, so whichever of
# its operations fails, the commit among them, the host id is still denied, no host is enrolled and the request still waits;
# the first run no operation of which fails lands all three; the approval reads at least three times before it commits.
# Catches: the fake's commit writing part of an approval.
def test_a_failed_commit_on_the_fake_leaves_every_record_as_it_was() raises:
    var n = 1
    while True:
        var records = MemoryRecords()
        var store = Store(records.copy())
        var old = HostKey.new()
        var first = post(store, new_request(old, "m-1"), NOW).view.request_id.copy()
        _ = approve(store, first, first, decision("web-1", False), NOW)
        assert_true(deny(store, host_id("web-1")))
        var key = HostKey.new()
        var id = post(store, new_request(key, "m-2"), NOW).view.request_id.copy()
        records.fail_at(records.count() + n)
        var approved = _try_approve(store, id, "web-1", True)
        records.fail_at(0)
        var web = host_id("web-1")
        var label = "operation " + String(n)
        if not approved:
            assert_equal(store.held(web).kind, HostHeld.APPROVED, label)
            break
        assert_true("injected failure at operation" in String(approved.value()), label)
        assert_equal(store.held(web).kind, HostHeld.DENIED, label)
        assert_false(Bool(store.enrolled_host(web)), label)
        var view = store.request(id, NOW)
        assert_true(Bool(view), label)
        assert_equal(view.value().state, "pending", label)
        n += 1
    assert_true(n > 3)


def _orphan(host: String, missing: KeyHash) raises -> Record:
    """A host record whose request was never written."""
    var services = List[String]()
    services.append("api")
    return Record.of_host(
        host_id(host),
        Host(
            UInt32(1),
            String(host),
            missing.as_bytes(),
            String("m-1"),
            String("web"),
            services^,
            False,
            Optional[UInt64](),
            Optional[UInt64](),
            Optional[Running](),
            String(),
            Optional[String](),
            Optional[UInt64](),
        ),
    )


def _call_fails(mut store: Store, call: String, host: HostId) raises -> Optional[EnrollStoreError]:
    try:
        if call == "deny":
            _ = deny(store, host)
        else:
            _ = retire(store, host)
    except e:
        return Optional[EnrollStoreError](e^)
    return Optional[EnrollStoreError]()


def _orphaned(call: String, held: UInt8) raises:
    var missing = KeyHash.of_spki(Span(_bytes("a key whose request is gone")))
    var records = MemoryRecords()
    var writes = List[Record]()
    writes.append(_orphan("web-1", missing))
    records.commit(List[Seen](), writes^)
    var store = Store(records.copy())
    var web = host_id("web-1")
    var refused = _call_fails(store, call, web)
    assert_true(Bool(refused), call)
    assert_equal(refused.value().kind, EnrollStoreError.CORRUPT, call)
    assert_equal(
        String(refused.value()),
        "memory/hosts/web-1 is not a store file this release reads: the host's request is missing",
        call,
    )
    assert_equal(store.held(web).kind, held, call)
    assert_true(store.is_denied(web), call)


# Proves: a deny or a retire of a host whose request cannot be read is refused naming the host record and the missing
# request, and the host is denied all the same (denied after a deny, retired after a retire).
# Catches: a deny or a retire that, when the host's request cannot be read, writes nothing and so leaves the host enrolled.
def test_a_deny_whose_request_cannot_be_read_still_denies_the_host() raises:
    _orphaned("deny", HostHeld.DENIED)
    _orphaned("retire", HostHeld.RETIRED)


# The most operations any clause makes on the fake, with room to spare: a run that fails the operation of this number passes.
comptime OPERATIONS = 500


# Proves: whichever operation of the records (or of the subject) fails, the clause that made it fails and no other, naming the
# failure in its reason; every clause fails at its first operation and passes when the failing operation is past its last.
# Catches: a clause that passes records whose operation fails, that reports a failure under another clause's name, or that
# answers a failure of the records with a panic.
def test_a_failing_operation_fails_the_clause_that_makes_it() raises:
    for name in clause_names():
        var failures = 0
        for n in range(1, OPERATIONS):
            var found = run_clause(name, FailingFactory(n))
            if found:
                failures += 1
                assert_equal(found.value().clause, name, name)
                assert_true(found.value().why.byte_length() > 0, name)
        assert_true(failures > 0, name)
        assert_false(Bool(run_clause(name, FailingFactory(OPERATIONS))), name)


# Proves: a clause asked for by a name the suite does not have fails with "there is no clause of this name", and a clause whose
# subject cannot be made fails with the reason the subject gave.
# Catches: a clause named wrongly that passes, or a subject that fails to be made taken for a pass.
def test_a_clause_with_no_name_or_no_subject_fails() raises:
    var missing = run_clause(String("Nope"), MemoryFactory())
    assert_true(Bool(missing))
    assert_equal(String(missing.value()), "Nope: there is no clause of this name")
    var unmade = run_clause(String("Empty"), FailingFactory(0))
    assert_true(Bool(unmade))
    assert_equal(String(unmade.value()), "Empty: a subject could not be made: cannot use memory: no subject")


# Proves: records that take a serial for a request whose id is no key hash, instead of refusing it, fail the `Unkeyed` clause
# with "a serial reserved in an unkeyed request answered Ok".
# Catches: a reservation in a request that cannot be kept that is taken for a serial.
def test_records_that_reserve_a_serial_in_an_unkeyed_request_fail_the_unkeyed_clause() raises:
    var found = run_clause(String("Unkeyed"), FlawedFactory[ForgetsReservation]())
    assert_true(Bool(found))
    assert_equal(String(found.value()), "Unkeyed: a serial reserved in an unkeyed request answered Ok")


# Proves: the store refuses the list of requests as corrupt, at "the requests", when the records list one whose id is not a key
# hash.
# Catches: a request with no key read as one that has a key.
def test_a_list_holding_a_request_with_no_key_hash_is_refused_as_corrupt() raises:
    var subject = FlawedSubject[ShortId]()
    var plain = Store(subject.cell[].inner.copy())
    _ = post(plain, new_request(HostKey.new(), "m-1"), NOW)
    var flawed = EnrollmentStore[Flawed[MemoryRecords, ShortId]](subject.open())
    var refused = Optional[EnrollStoreError]()
    try:
        _ = flawed.all_requests()
    except e:
        refused = Optional[EnrollStoreError](e.copy())
    assert_true(Bool(refused))
    assert_equal(
        String(refused.value()),
        "the requests is not a store file this release reads: the request's key is not the one its id names",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
