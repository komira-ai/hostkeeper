# =============================================================================
# test_store_nonce.mojo -- the Mac nonce: issued once, approved with once, bound to its request, and consumed in the
# approval's own write.
# =============================================================================
#
# Ports, over `MemoryRecords`, these tests of crates/hostkeeper-enrollment/tests/:
#   recorded.rs    `a_mac_nonce_approves_once_within_an_hour_for_its_serial`, `a_nonce_file_marked_consumed_is_used`
#   mac_binding.rs `a_nonce_approves_only_the_request_it_was_bound_to`, `a_nonce_without_a_request_id_is_judged_as_before`,
#                  `a_mac_takes_its_own_host_id_over_only_after_a_new_enrollment`, `an_approval_asked_to_replace_still_replaces`
#   records.rs     `an_approval_and_its_nonce_land_together` (the fake's half)
#
# Not ported, and why:
#   recorded.rs    `a_nonce_is_consumed_with_the_approval_across_a_restart`: it restarts a store over files (FaultFs, the
#                  store directory); the in-memory fake has no restart and the Postgres store's own tests cover it.
#   records.rs     the files' half of `an_approval_and_its_nonce_land_together` and
#                  `the_files_let_a_nonce_mark_fail_quietly_only_after_its_own_approval`: both are about FileRecords'
#                  write order (Decision D5: the Mojo coordinator serves Postgres only).
#   mac_binding.rs the `PreviousMacNonce` file surgery is done at message level: the nonce this release writes is the
#                  previous release's message plus exactly field 6 (tag 0x32, 32 bytes), compared by encoded bytes.
#   recorded.rs    the cap and recorded-approval tests of that file belong to test_store_post.mojo and
#                  test_store_approve.mojo.
# The Rust "RequestGone" row deletes a request file; here `forget_request` of the testing module removes the old key's
# request record from the fake.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, Seen
from hostkeeper_enrollment.records import MAC_NONCE_VALID_SECS, Records
from hostkeeper_enrollment.store_approve import ApprovalRecord, approve, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import ApproveError
from hostkeeper_enrollment.store_nonce import issue_mac_nonce
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import (
    NOW,
    HostKey,
    decision,
    forget_request,
    host_id,
    mac_request,
    new_request,
)
from hostkeeper_enrollment_store.store import MacNonce

# The serial number of the Mac in these tests.
comptime SERIAL = "C02XK1ABJG5J"

# The host id the Mac is approved as.
comptime MAC_HOST = "mac-c02xk1abjg5j"

# The approver and reason of an approval by nonce.
comptime BY = "mdm-nonce"
comptime WHY = "approved by its MDM nonce"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _contains(haystack: List[UInt8], needle: List[UInt8]) -> Bool:
    """Whether `needle` is a run of `haystack`."""
    var last = len(haystack) - len(needle)
    for start in range(last + 1):
        var same = True
        for i in range(len(needle)):
            if haystack[start + i] != needle[i]:
                same = False
                break
        if same:
            return True
    return False


def _store() -> EnrollmentStore[MemoryRecords]:
    return EnrollmentStore[MemoryRecords](MemoryRecords())


def _post_mac[
    R: Records
](mut store: EnrollmentStore[R], key: HostKey, machine_id: String, serial: String) raises -> KeyHash:
    """Posts `key`'s Mac request from `machine_id` claiming `serial`, which presented a nonce: its id."""
    return post(store, mac_request(key, machine_id, serial), NOW).view.request_id.copy()


def _by_nonce[
    R: Records
](
    mut store: EnrollmentStore[R],
    id: KeyHash,
    host: String,
    nonce: Optional[MacNonceHash],
    at: UInt64,
    since: Optional[UInt64],
) raises -> Optional[ApproveError]:
    """Approves request `id` as `host` by `nonce` at `at`: the refusal, or none when it was approved."""
    try:
        var record = ApprovalRecord(String(BY), at, String(WHY), nonce.copy(), since.copy())
        _ = approve_recorded(store, id, id, decision(host, False), record^)
    except e:
        return Optional[ApproveError](e^)
    return Optional[ApproveError]()


def _expect_refused(refusal: Optional[ApproveError], token: String) raises:
    if not refusal:
        raise Error("approved, expected " + token)
    assert_equal(refusal.value().token(), token)


# Proves: a nonce is approved with once, within an hour of its issue and for the serial it was issued for: unknown, expired
# (one second past the hour), used and wrong-serial nonces are each refused with their own token and text, the last second
# of the hour approves, a second approval by the same nonce is `nonce_used`, a nonce is never issued twice, its hash writes
# as `MacNonceHash(..)`, and the records hold the hash and never the nonce.
# Catches: a nonce that approves when unknown, expired, used or issued for another serial; an hour read as shorter or longer
# by a second; a nonce issued twice over the first; a hash that prints; a nonce kept in the clear.
def test_a_mac_nonce_approves_once_within_an_hour_for_its_serial() raises:
    var store = _store()
    var nonce = MacNonceHash.of(Span(_bytes("nonce-one-0123456789abcdef012345")))
    # The key the nonce is issued for: the one that approves at the last second of the hour.
    var bound = HostKey.new()
    var for_bound = bound.key_hash()
    assert_true(issue_mac_nonce(store, nonce, SERIAL, Optional[KeyHash](for_bound.copy()), NOW))
    assert_false(issue_mac_nonce(store, nonce, SERIAL, Optional[KeyHash](for_bound.copy()), NOW))
    assert_equal(String(nonce), "MacNonceHash(..)")

    var unknown = MacNonceHash.of(Span(_bytes("never issued")))
    var key1 = HostKey.new()
    var id1 = _post_mac(store, key1, "mac-1", SERIAL)
    var refused = _by_nonce(store, id1, "mac-1", Optional[MacNonceHash](unknown.copy()), NOW, Optional[UInt64]())
    _expect_refused(refused, "nonce_unknown")
    assert_equal(String(refused.value()), "nonce_unknown: no nonce of this hash was issued")

    var late = NOW + MAC_NONCE_VALID_SECS + 1
    var key2 = HostKey.new()
    var id2 = _post_mac(store, key2, "mac-2", SERIAL)
    refused = _by_nonce(store, id2, "mac-3", Optional[MacNonceHash](nonce.copy()), late, Optional[UInt64]())
    _expect_refused(refused, "nonce_expired")
    assert_equal(String(refused.value()), "nonce_expired: the nonce is older than one hour")

    var other = HostKey.new()
    var wrong_id = _post_mac(store, other, "m-x", "OTHERSERIAL1")
    refused = _by_nonce(store, wrong_id, "mac-3", Optional[MacNonceHash](nonce.copy()), NOW, Optional[UInt64]())
    _expect_refused(refused, "nonce_wrong_serial")
    assert_equal(
        String(refused.value()), "nonce_wrong_serial: the nonce was issued for another serial"
    )

    # The last second of the hour approves; the nonce is then used.
    var at = NOW + MAC_NONCE_VALID_SECS
    var bound_id = _post_mac(store, bound, "mac-4", SERIAL)
    var none = _by_nonce(store, bound_id, "mac-4", Optional[MacNonceHash](nonce.copy()), at, Optional[UInt64]())
    assert_false(Bool(none))
    var view = store.request(bound_id, at)
    assert_true(Bool(view))
    assert_equal(view.value().state, "approved")
    var again_key = HostKey.new()
    var again_id = _post_mac(store, again_key, "mac-5", SERIAL)
    refused = _by_nonce(store, again_id, "mac-5", Optional[MacNonceHash](nonce.copy()), at, Optional[UInt64]())
    _expect_refused(refused, "nonce_used")
    assert_equal(String(refused.value()), "nonce_used: an approval consumed the nonce already")

    var recorded = store.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_true(recorded[0].mac_nonce)

    # The records hold the hash, never the nonce.
    var clear = _bytes("nonce-one-012345")
    var held = store.records.mac_nonce(nonce)
    assert_true(Bool(held))
    assert_false(_contains(encode_proto(held.value()), clear))
    for request in store.records.requests():
        assert_false(_contains(encode_proto(request), clear))


# Proves: a nonce record that says it was consumed is used, though no approval in the store names it.
# Catches: a nonce taken as unused because no request approval names it, when its own record says an approval consumed it.
def test_a_nonce_record_marked_consumed_is_used() raises:
    var store = _store()
    var nonce = MacNonceHash.of(Span(_bytes("nonce-marked-0123456789abcdef012")))
    var key = HostKey.new()
    assert_true(issue_mac_nonce(store, nonce, SERIAL, Optional[KeyHash](key.key_hash()), NOW))
    var held = store.records.mac_nonce(nonce).value().copy()
    # Field 5, `consumed_by`, one byte long.
    var one = List[UInt8]()
    one.append(1)
    held.consumed_by = one^
    var records = List[Record]()
    records.append(Record.of_mac_nonce(nonce, held^))
    store.records.commit(List[Seen](), records^)
    var id = _post_mac(store, key, "mac-1", SERIAL)
    var refused = _by_nonce(store, id, "mac-1", Optional[MacNonceHash](nonce.copy()), NOW, Optional[UInt64]())
    _expect_refused(refused, "nonce_used")


# Proves: a nonce issued for one request refuses another request with `nonce_wrong_request` (token and text) and stays
# unused, then approves the request it is bound to; the binding is checked after the serial, so a nonce of another serial
# and another request is `nonce_wrong_serial`; the first approval of an unheld host id replaces nothing.
# Catches: a nonce that approves a request other than the one it was issued for; the binding checked before the serial; a
# refused approval that consumes the nonce; a host id taken for granted as a replacement.
def test_a_nonce_approves_only_the_request_it_was_bound_to() raises:
    var store = _store()
    var daemon = HostKey.new()
    var local = HostKey.new()
    var hash = MacNonceHash.of(Span(_bytes("bound-nonce-0123456789abcdef0123")))
    assert_true(issue_mac_nonce(store, hash, SERIAL, Optional[KeyHash](daemon.key_hash()), NOW))
    var theirs = _post_mac(store, local, "machine-local", SERIAL)
    var wrong = _by_nonce(store, theirs, MAC_HOST, Optional[MacNonceHash](hash.copy()), NOW, Optional[UInt64]())
    _expect_refused(wrong, "nonce_wrong_request")
    assert_equal(
        String(wrong.value()), "nonce_wrong_request: the nonce was issued for another request"
    )
    var ours = _post_mac(store, daemon, "machine-daemon", SERIAL)
    var record = ApprovalRecord(
        String(BY), NOW, String(WHY), Optional[MacNonceHash](hash.copy()), Optional[UInt64](NOW - 1)
    )
    var approval = approve_recorded(store, ours, ours, decision(MAC_HOST, False), record^)
    # A host id no key held is taken by the first approval, which replaces nothing.
    assert_false(approval.replace)

    var elsewhere = MacNonceHash.of(Span(_bytes("elsewhere-nonce-0123456789abcdef")))
    assert_true(
        issue_mac_nonce(store, elsewhere, "C02OTHER0001", Optional[KeyHash](daemon.key_hash()), NOW)
    )
    var third_key = HostKey.new()
    var third = _post_mac(store, third_key, "machine-third", SERIAL)
    var refused = _by_nonce(
        store, third, "mac-third", Optional[MacNonceHash](elsewhere.copy()), NOW, Optional[UInt64]()
    )
    _expect_refused(refused, "nonce_wrong_serial")


# Proves: a nonce record written before the request field existed (no field 6) approves any request claiming its serial; the
# record this release writes is exactly that older message plus field 6 (tag 0x32, length 0x20, the 32 bytes of the key
# hash) and nothing else; a request field that is not 32 bytes approves no request (`nonce_wrong_request`).
# Catches: the request field read as required, or as part of an older record; a record that adds more than the one field; a
# field naming no key read as no binding.
def test_a_nonce_without_a_request_id_is_judged_as_before() raises:
    var store = _store()

    # Written by the release before the field.
    var old = MacNonceHash.of(Span(_bytes("old-nonce-0123456789abcdef012345")))
    var previous = MacNonce(UInt32(1), old.as_bytes(), String(SERIAL), NOW, List[UInt8](), List[UInt8]())
    var records = List[Record]()
    records.append(Record.of_mac_nonce(old, previous.copy()))
    store.records.commit(List[Seen](), records^)
    var key = HostKey.new()
    var id = _post_mac(store, key, "machine-old", SERIAL)
    var approved = _by_nonce(store, id, MAC_HOST, Optional[MacNonceHash](old.copy()), NOW + 10, Optional[UInt64]())
    assert_false(Bool(approved))

    # Written by this release, read by the release before it.
    var new = MacNonceHash.of(Span(_bytes("new-nonce-0123456789abcdef012345")))
    var bound = HostKey.new().key_hash()
    assert_true(issue_mac_nonce(store, new, SERIAL, Optional[KeyHash](bound.copy()), NOW))
    var written = encode_proto(store.records.mac_nonce(new).value())
    var before = MacNonce(UInt32(1), new.as_bytes(), String(SERIAL), NOW, List[UInt8](), List[UInt8]())
    var expected = encode_proto(before)
    # komira's binary encoder writes the empty field 6 (tag 0x32, length 0) that the release before did not know; take it off.
    assert_equal(expected[len(expected) - 2], UInt8(0x32))
    assert_equal(expected[len(expected) - 1], UInt8(0))
    _ = expected.pop()
    _ = expected.pop()
    # The added field, field 6, holds the request id and nothing else was added.
    expected.append(0x32)
    expected.append(0x20)
    for b in bound.as_bytes():
        expected.append(b)
    assert_equal(len(written), len(expected))
    for i in range(len(written)):
        assert_equal(written[i], expected[i])

    # A request field that is no key hash binds to no request.
    var odd = MacNonceHash.of(Span(_bytes("odd-nonce-0123456789abcdef012345")))
    var short = List[UInt8]()
    short.append(1)
    short.append(2)
    short.append(3)
    var malformed = MacNonce(UInt32(1), odd.as_bytes(), String(SERIAL), NOW, List[UInt8](), short^)
    var odd_records = List[Record]()
    odd_records.append(Record.of_mac_nonce(odd, malformed^))
    store.records.commit(List[Seen](), odd_records^)
    var other_key = HostKey.new()
    var other = _post_mac(store, other_key, "machine-odd", SERIAL)
    var refused = _by_nonce(store, other, "mac-odd", Optional[MacNonceHash](odd.copy()), NOW, Optional[UInt64]())
    _expect_refused(refused, "nonce_wrong_request")


# One way the takeover of a Mac's own host id is asked for: what it changes from the case where every condition holds.
comptime HOLDS = 0  # the enrollment began one second after the old key's approval
comptime SAME_SECOND = 1  # the enrollment began in the second of the old key's approval
comptime UNKNOWN = 2  # the gate does not know when the enrollment began
comptime NO_NONCE = 3  # the approval names the enrollment time but no nonce
comptime OTHER_SERIAL = 4  # the old key's request claimed another serial
comptime UNTIMED = 5  # the old key's approval was recorded without a time
comptime REQUEST_GONE = 6  # the old key's request is not there
comptime DENIED = 7  # the host id is denied
comptime DUPLICATE = 8  # the new request is flagged a duplicate claim
comptime NO_SERIAL = 9  # the Mac has no serial, nor had the old key's request


def _holds[R: Records](mut store: EnrollmentStore[R], key: HostKey) raises -> Bool:
    return Bool(store.host_role_for(host_id(MAC_HOST), key.key_hash()))


def _takeover_row(n: Int, row: Int, refusal: String) raises:
    """One row: only the row that changes no condition takes the host id over."""
    var records = MemoryRecords()
    var store = EnrollmentStore[MemoryRecords](records.copy())
    var serial = String(SERIAL)
    if row == NO_SERIAL:
        serial = String()
    var held_serial = serial.copy()
    if row == OTHER_SERIAL:
        held_serial = String("C02OTHER0001")
    var old = HostKey.new()
    var approved_at = NOW + 100
    var old_id = _post_mac(store, old, "machine-old", held_serial)
    if row == UNTIMED:
        _ = approve(store, old_id, old_id, decision(MAC_HOST, False), 0)
    else:
        var record = ApprovalRecord(
            String(BY), approved_at, String(WHY), Optional[MacNonceHash](), Optional[UInt64]()
        )
        _ = approve_recorded(store, old_id, old_id, decision(MAC_HOST, False), record^)
    if row == REQUEST_GONE:
        forget_request(records, old_id)
    if row == DENIED:
        _ = deny(store, host_id(MAC_HOST))
    var since = Optional[UInt64](approved_at + 1)
    if row == SAME_SECOND:
        since = Optional[UInt64](approved_at)
    elif row == UNKNOWN:
        since = Optional[UInt64]()
    var new = HostKey.new()
    var machine = String("machine-new")
    if row == DUPLICATE:
        machine = String("machine-old")
    var id = _post_mac(store, new, machine, serial)
    var hash = MacNonceHash.of(Span(_bytes("takeover-" + String(n) + "-0123456789abcdef")))
    assert_true(issue_mac_nonce(store, hash, serial, Optional[KeyHash](id.copy()), NOW))
    var nonce = Optional[MacNonceHash](hash.copy())
    if row == NO_NONCE:
        nonce = Optional[MacNonceHash]()
    var at = NOW + 200
    var label = "row " + String(row)
    if refusal == "":
        var record = ApprovalRecord(String(BY), at, String(WHY), nonce^, since^)
        var approval = approve_recorded(store, id, id, decision(MAC_HOST, False), record^)
        assert_true(approval.replace, label)
        assert_false(approval.cleared_deny, label)
        assert_true(_holds(store, new), label)
        assert_false(_holds(store, old), label)
        var found = False
        for recorded in store.recorded_approvals():
            if recorded.request_id == id:
                found = True
                assert_true(recorded.replace, label)
                assert_true(recorded.mac_nonce, label)
        assert_true(found, label)
        var role = store.host_role_for(host_id(MAC_HOST), new.key_hash())
        assert_true(Bool(role), label)
        assert_equal(role.value().as_str(), "web", label)
    else:
        var refused = _by_nonce(store, id, MAC_HOST, nonce^, at, since^)
        if not refused:
            raise Error(label + ": approved, expected " + refusal)
        assert_equal(refused.value().token(), refusal, label)
        assert_false(_holds(store, new), label)


# Proves: a Mac's new key takes its host id over from the key it held before a new MDM enrollment only when every condition
# holds (a nonce, the enrollment time after the old approval, the old request found with the same non-empty serial, a timed
# approval); each of the other nine rows changes one condition and is refused as an approval of a taken (`host_id_taken`),
# denied (`denied`) or duplicate (`duplicate_claim`) host id is, and the takeover that does happen is recorded as replacing,
# consuming the nonce, leaving the old key without the host id.
# Catches: a host id taken over from a key that is not the same Mac's earlier one, before the new enrollment, from a denied
# host, over a duplicate claim or without a nonce; a takeover not recorded as replacing.
def test_a_mac_takes_its_own_host_id_over_only_after_a_new_enrollment() raises:
    _takeover_row(0, HOLDS, "")
    _takeover_row(1, SAME_SECOND, "host_id_taken")
    _takeover_row(2, UNKNOWN, "host_id_taken")
    _takeover_row(3, NO_NONCE, "host_id_taken")
    _takeover_row(4, OTHER_SERIAL, "host_id_taken")
    _takeover_row(5, UNTIMED, "host_id_taken")
    _takeover_row(6, REQUEST_GONE, "host_id_taken")
    _takeover_row(7, DENIED, "denied")
    _takeover_row(8, DUPLICATE, "duplicate_claim")
    _takeover_row(9, NO_SERIAL, "host_id_taken")


# Proves: an approval asked to `replace`, with a nonce and an enrollment time that alone would not take the host id over, is
# recorded replacing, as it was before the takeover rule.
# Catches: a takeover rule that ignores an operator's own `replace`.
def test_an_approval_asked_to_replace_still_replaces() raises:
    var store = _store()
    var old = HostKey.new()
    var old_id = _post_mac(store, old, "machine-old", "C02OTHER0001")
    _ = approve(store, old_id, old_id, decision(MAC_HOST, False), NOW)
    var new = HostKey.new()
    var id = _post_mac(store, new, "machine-new", SERIAL)
    var hash = MacNonceHash.of(Span(_bytes("asked-nonce-0123456789abcdef0123")))
    assert_true(issue_mac_nonce(store, hash, SERIAL, Optional[KeyHash](id.copy()), NOW))
    var record = ApprovalRecord(
        String(BY), NOW, String(WHY), Optional[MacNonceHash](hash.copy()), Optional[UInt64](NOW)
    )
    var approval = approve_recorded(store, id, id, decision(MAC_HOST, True), record^)
    assert_true(approval.replace)
    assert_true(_holds(store, new))
    assert_false(_holds(store, old))


@fieldwise_init
struct _Landed(Copyable, Movable):
    """What an approval by nonce committed: the request approved, the nonce used."""

    var approved: Bool
    var used: Bool


def _landed[R: Records](mut store: EnrollmentStore[R], id: KeyHash, hash: MacNonceHash) raises -> _Landed:
    """Whether request `id` is approved and whether the nonce `hash` is used, as `store` reads them: what an approval by nonce
    commits together. The nonce is probed by approving a request of another key with it: used, or wrong request (still
    unused).
    """
    var view = store.request(id, NOW)
    var approved = Bool(view) and view.value().state == "approved"
    var other = HostKey.new()
    var machine = "m-probe-" + String(other.key_hash())
    var probe = post(store, mac_request(other, machine, SERIAL), NOW).view.request_id.copy()
    var answer = _by_nonce(store, probe, "mac-probe", Optional[MacNonceHash](hash.copy()), NOW, Optional[UInt64]())
    if not answer:
        raise Error("the probe was approved")
    var token = answer.value().token()
    if token == "nonce_used":
        return _Landed(approved, True)
    if token == "nonce_wrong_request":
        return _Landed(approved, False)
    raise Error("the probe answered " + String(answer.value()))


# Proves: an approval by Mac nonce lands with its nonce consumed or not at all: failing each operation of the approval in turn
# (the fake counts every call), the request is still unapproved and the nonce unused, the retry lands both, and the first run
# that does not fail lands both; the approval reads at least three times before it commits.
# Catches: an approval landing without its nonce consumed, or the nonce consumed without the approval.
def test_an_approval_and_its_nonce_land_together() raises:
    var hash = MacNonceHash.of(Span(_bytes("records-nonce-0123456789abcdef01")))
    var n = 1
    while True:
        var records = MemoryRecords()
        var store = EnrollmentStore[MemoryRecords](records.copy())
        var key = HostKey.new()
        var id = _post_mac(store, key, "m-mac", SERIAL)
        assert_true(issue_mac_nonce(store, hash, SERIAL, Optional[KeyHash](id.copy()), NOW))
        records.fail_at(records.count() + n)
        var approved = _by_nonce(store, id, "mac-1", Optional[MacNonceHash](hash.copy()), NOW, Optional[UInt64]())
        records.fail_at(0)
        var landed = _landed(store, id, hash)
        var label = "operation " + String(n)
        if not approved:
            assert_true(landed.approved, label)
            assert_true(landed.used, label)
            break
        assert_false(landed.approved, label)
        assert_false(landed.used, label)
        var retry = _by_nonce(store, id, "mac-1", Optional[MacNonceHash](hash.copy()), NOW, Optional[UInt64]())
        assert_false(Bool(retry), "retry " + String(n))
        var after = _landed(store, id, hash)
        assert_true(after.approved, "retry " + String(n))
        assert_true(after.used, "retry " + String(n))
        n += 1
    assert_true(n > 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
