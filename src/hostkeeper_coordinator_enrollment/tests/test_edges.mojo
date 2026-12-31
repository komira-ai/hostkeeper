# =============================================================================
# test_edges.mojo -- the failures and boundaries of the coordinator's enrollment that the tests of each area leave out: a store
# that fails in the middle of a renewal, a CA that refuses a host certificate, an inventory or an audit file that cannot be read or
# written, the text of an error, the actor of an audit entry, a record index over records that share a MAC, and a server
# certificate file made from nothing.
# =============================================================================
#
# Not in the Rust tests as such: the Rust `enrollment` module has no test of its own for these; each test says what it holds. The
# failing store is the in-memory records with `fail_at`, the failing inventory and marks are `MemoryOps.fail_records` and
# `MemoryOps.fail_mark_used`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from encoding import pem_encode

from hostkeeper_config.ip import IpAddr
from hostkeeper_config.platform import Platform
from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup, HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_enrollment.issue import HOST_VALIDITY_SECS
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.names import Role, ServiceName
from hostkeeper_enrollment.rows import RequestView
from hostkeeper_enrollment.store_approve import Decision, approve as store_approve
from hostkeeper_enrollment.store_reject import deny
from hostkeeper_enrollment.testing import NOW, HostKey, host_id
from hostkeeper_enrollment_store.store import Claims as StoreClaims
from hostkeeper_proto.agent import Claims, CoordinatorRefusal, EnrollRequest, EnrollState, PollRequest, RenewRequest
from hostkeeper_proto.entry import Actor
from hostkeeper_proto.enrollment import EnrollmentRefusal, InventoryMatch, ListPendingRequest, RejectRequest

from hostkeeper_coordinator_enrollment.approve import approve, token_of
from hostkeeper_coordinator_enrollment.approve_parts import Refused
from hostkeeper_coordinator_enrollment.by_record import ByRecord, Waits, approve_by_record
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission, identity_of
from hostkeeper_coordinator_enrollment.inventory_match import RecordIndex, contests
from hostkeeper_coordinator_enrollment.pending_list import list_pending
from hostkeeper_coordinator_enrollment.reject import DEFAULT_REQUEST_TTL_SECS, expire_requests, reject
from hostkeeper_coordinator_enrollment.server_file import ServerFile
from hostkeeper_coordinator_enrollment.testing import Rig, SERVER_NAME, approval, enroll_request, enrolled

comptime DAY: UInt64 = 86_400
comptime DATA_A = "0c:c4:7a:00:00:02"
comptime DATA_B = "0c:c4:7a:00:00:12"


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _held(*names: String) raises -> Optional[HostGroups]:
    """The groups a coordinator holds: one group of that name for each."""
    var groups = HostGroups()
    for name in names:
        var group = HostGroup(_strings("hostkeeper"), Policy(), 1, "operator", 1800000000, OrderedMap[GroupDesired]())
        _ = groups.groups.insert(String(name), group^)
    return Optional[HostGroups](groups^)


def _record(host: String, data: List[String]) -> InventoryRecord:
    """A storage host's record of `host` with the data MACs `data`, open for a day from NOW, used by no approval."""
    return InventoryRecord(
        host,
        "storage",
        "",
        data.copy(),
        "",
        "",
        "",
        "operator",
        NOW,
        NOW + DAY,
        Optional[RecordUse](),
        Optional[Platform](),
    )


def _claiming(key: HostKey, machine: String, data: String) raises -> EnrollRequest:
    var request = enroll_request(key, machine)
    request.claims = Optional[Claims](Claims(machine, "", "", _strings(data), "", "", ""))
    return request^


def _renew_refusal(mut rig: Rig[MemoryRecords], peer: List[UInt8], csr: List[UInt8]) raises -> RpcError:
    var caught = Optional[RpcError]()
    try:
        _ = rig.enrollment.renew(Span(peer), RenewRequest(csr.copy()))
    except e:
        caught = Optional[RpcError](e)
    if not caught:
        raise Error("the Renew was answered")
    return caught.take()


def _kind(mut rig: Rig[MemoryRecords], der: List[UInt8]) raises -> Int:
    return Int(identity_of(rig.enrollment, Span(der)).kind)


def _used(rig: Rig[MemoryRecords]) raises -> Bool:
    return Bool(rig.ops.records()[0].used)


# Proves: a store that fails at any one of the operations of a `Renew` (the deny row, the duplicate mark, the serial) refuses it
# with `internal` and nothing is issued, and each failure leaves the host able to renew once the store reads again.
# Catches: a failure of the store while a renewal is checked answered as a refusal or as a certificate.
def test_a_renewal_whose_store_fails_at_any_step_is_internal() raises:
    var counting = Rig[MemoryRecords].memory()
    var counted = HostKey.new()
    var certificate = enrolled(counting, counted, "machine-1", "s1")
    counting.enrollment.store.records.reset_count()
    _ = counting.enrollment.renew(Span(certificate), RenewRequest(counted.pending_csr()))
    var operations = counting.enrollment.store.records.count()
    assert_true(operations >= 3, String(operations))

    for n in range(1, operations + 1):
        var rig = Rig[MemoryRecords].memory()
        var key = HostKey.new()
        var current = enrolled(rig, key, "machine-1", "s1")
        rig.enrollment.store.records.reset_count()
        rig.enrollment.store.records.fail_at(n)
        assert_equal(_renew_refusal(rig, current, key.pending_csr()), RpcError.internal(), String("operation ") + String(n))
        var renewed = rig.enrollment.renew(Span(current), RenewRequest(key.pending_csr()))
        assert_true(len(renewed.certificate_der) > 0)


# Proves: a store whose host certificate validity is over what the CA signs makes the CA refuse the renewal, and the host is told
# `internal`, not a refusal it could act on; with the validity back at the cap the same renewal is answered.
# Catches: a CA's refusal of a certificate told to a host as a refusal of the host's own, or answered with no certificate.
def test_a_renewal_the_ca_refuses_is_internal() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    var current = enrolled(rig, key, "machine-1", "s1")
    rig.enrollment.store.host_validity_secs = HOST_VALIDITY_SECS + 1
    assert_equal(_renew_refusal(rig, current, key.pending_csr()), RpcError.internal())
    rig.enrollment.store.host_validity_secs = HOST_VALIDITY_SECS
    var renewed = rig.enrollment.renew(Span(current), RenewRequest(key.pending_csr()))
    assert_true(len(renewed.certificate_der) > 0)


# Proves: an error is written as its kind and, for a refusal, its token (`refused: forbidden`, `malformed`, `internal`); a refusal
# whose number is no value of the enum is told as that number; an `EnrollmentRefusal` raised to an operator is written as its token.
# Catches: an error that reaches a log without saying what it was, and a refusal of an unknown number told as an empty token.
def test_an_error_is_written_as_its_kind_and_token() raises:
    var forbidden = RpcError.refused(CoordinatorRefusal(CoordinatorRefusal.COORDINATOR_REFUSAL_FORBIDDEN))
    assert_equal(String(forbidden), "refused: forbidden")
    assert_equal(String(RpcError.malformed()), "malformed")
    assert_equal(String(RpcError.internal()), "internal")
    assert_equal(RpcError.refused(CoordinatorRefusal(99)).message(), "99")
    assert_equal(String(Refused(EnrollmentRefusal(EnrollmentRefusal.ENROLLMENT_REFUSAL_INVALID_ROLE))), "invalid_role")


# Proves: the sweep that expires a request that renews a host audits the expiry about that host; a sweep whose store cannot be
# read or written expires nothing and audits nothing, and the next sweep expires the request.
# Catches: the expiry of a renewal audited about no host, and a failed sweep that audits an expiry that did not happen.
def test_an_expired_renewal_is_audited_about_its_host_and_a_failed_sweep_expires_nothing() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = enrolled(rig, key, "machine-1", "s1")
    var renewal = enroll_request(key, "machine-1")
    renewal.renewal_of = "s1"
    _ = rig.enrollment.enroll(renewal)
    var before = len(rig.ops.entries())
    rig.clock.set(NOW + DEFAULT_REQUEST_TTL_SECS + 1)

    rig.enrollment.store.records.fail_at(rig.enrollment.store.records.count() + 1)
    assert_equal(expire_requests(rig.enrollment), 0)
    assert_equal(len(rig.ops.entries()), before)

    assert_equal(expire_requests(rig.enrollment), 1)
    var entries = rig.ops.entries()
    assert_equal(len(entries), before + 1)
    assert_equal(entries[before].action, "request_expired")
    assert_equal(entries[before].node_id.value(), "s1")


# Proves: a rejection by `coordinator` is answered as an entry of the coordinator, one by `ci` as an entry of CI and one by any other
# name as an entry of an operator; a rejection whose audit entry cannot be written still rejects the request and answers no entry.
# Catches: an entry shown to an operator under the wrong actor, and a rejection undone, or failed, because its audit file is full.
def test_a_rejection_names_its_actor_and_stands_when_its_audit_fails() raises:
    var rig = Rig[MemoryRecords].memory()
    var by = _strings("coordinator", "ci", "operator")
    var actors = List[Int]()
    actors.append(Actor.ACTOR_COORDINATOR)
    actors.append(Actor.ACTOR_CI)
    actors.append(Actor.ACTOR_OPERATOR)
    for i in range(len(by)):
        var key = HostKey.new()
        _ = rig.enrollment.enroll(enroll_request(key, String("machine-") + String(i)))
        var answer = reject(rig.enrollment, RejectRequest(key.key_hash().to_hex(), ""), by[i])
        assert_equal(answer.entry.value().by.value, actors[i], by[i])

    var failing = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(failing, "machine-failing"))
    var before = len(rig.ops.entries())
    rig.ops.fail_at(before + 1)
    var answer = reject(rig.enrollment, RejectRequest(failing.key_hash().to_hex(), ""), "operator")
    assert_false(Bool(answer.entry))
    assert_equal(len(rig.ops.entries()), before)
    assert_equal(rig.enrollment.store.request(failing.key_hash(), NOW).value().state, "denied")


# Proves: a page token whose time is more than a 64-bit number is no token this coordinator gave: `invalid_request`.
# Catches: a token that wraps its time round and names a place in the list that no page ended at.
def test_a_page_token_whose_time_overflows_is_invalid_request() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    var refused = String("listed")
    var listing = ListPendingRequest(0, String("99999999999999999999-") + key.key_hash().to_hex(), False)
    var held = rig.ops.records()
    try:
        _ = list_pending(rig.enrollment, listing, held, NOW)
    except refusal:
        refused = token_of(refusal)
    assert_equal(refused, "invalid_request")


# Proves: an approval made while the inventory cannot be read is refused `store_failed` and audited as a refusal, and the same
# approval is made once the inventory can be read.
# Catches: an approval that goes ahead without the inventory, and so ignores a record that names another host id.
def test_an_approval_with_an_unreadable_inventory_is_store_failed() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var before = len(rig.ops.entries())
    rig.ops.fail_records(True)
    var refused = String("approved")
    var asked = approval(key, "s1")
    var groups = _none()
    try:
        _ = approve(rig.enrollment, asked, groups, "operator")
    except refusal:
        refused = token_of(refusal)
    assert_equal(refused, "store_failed")
    var entries = rig.ops.entries()
    assert_equal(len(entries), before + 1)
    assert_equal(entries[before].action, "enroll_approve_refused")
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")

    rig.ops.fail_records(False)
    _ = approve(rig.enrollment, approval(key, "s1"), _none(), "operator")
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "approved")


# Proves: a request posted while the inventory cannot be read stays pending, whatever record would approve it; posted again once the
# inventory reads, the record approves it (the answer is the one of a request already approved).
# Catches: an unreadable inventory that fails the host's `Enroll`, or approves a request that no record was read for.
def test_a_request_posted_while_the_inventory_cannot_be_read_stays_pending() raises:
    var rig = Rig[MemoryRecords].memory()
    rig.ops.add_record(_record("db-1", _strings(DATA_A)))
    var key = HostKey.new()
    rig.ops.fail_records(True)
    var posted = rig.enrollment.enroll(_claiming(key, "m-1", DATA_A))
    assert_equal(posted.state.value, EnrollState.ENROLL_STATE_PENDING)
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "pending")

    rig.ops.fail_records(False)
    var again = rig.enrollment.enroll(_claiming(key, "m-1", DATA_A))
    assert_equal(again.state.value, EnrollState.ENROLL_STATE_UNSPECIFIED)
    assert_equal(rig.enrollment.store.request(key.key_hash(), NOW).value().state, "approved")


# Proves: when the audit entry of an approval by an inventory record cannot be written, the approval stands and the record is not
# marked used; when only the mark cannot be written, the approval and its entry stand and the record is still unused.
# Catches: an approval undone because its audit failed, and a record marked used by an approval nobody can see in the audit.
def test_an_approval_by_a_record_stands_when_its_audit_or_its_mark_fails() raises:
    var audit = Rig[MemoryRecords].memory()
    var first = HostKey.new()
    _ = audit.enrollment.enroll(_claiming(first, "m-1", DATA_A))
    audit.ops.add_record(_record("db-1", _strings(DATA_A)))
    var before = len(audit.ops.entries())
    audit.ops.fail_at(before + 1)
    var done = approve_by_record(audit.enrollment, first.key_hash(), _none(), audit.ops.records(), NOW)
    assert_equal(Int(done.kind), Int(ByRecord.APPROVED))
    assert_equal(audit.enrollment.store.request(first.key_hash(), NOW).value().state, "approved")
    assert_equal(len(audit.ops.entries()), before)
    assert_false(_used(audit))

    var mark = Rig[MemoryRecords].memory()
    var second = HostKey.new()
    _ = mark.enrollment.enroll(_claiming(second, "m-2", DATA_A))
    mark.ops.add_record(_record("db-1", _strings(DATA_A)))
    var written = len(mark.ops.entries())
    mark.ops.fail_mark_used(True)
    var marked = approve_by_record(mark.enrollment, second.key_hash(), _none(), mark.ops.records(), NOW)
    assert_equal(Int(marked.kind), Int(ByRecord.APPROVED))
    assert_equal(mark.enrollment.store.request(second.key_hash(), NOW).value().state, "approved")
    assert_equal(len(mark.ops.entries()), written + 1)
    assert_equal(mark.ops.entries()[written].action, "enrollment.auto_approved")
    assert_false(_used(mark))


# Proves: a coordinator that holds host groups places a host a record approves in the group the record names (a record that names
# a role names that group), and leaves a request pending, `unknown_host_group`, when no group of that name is held.
# Catches: a host approved by a record into no group on a coordinator that places by group, and into a group that does not exist.
def test_a_record_approves_into_the_group_it_names_when_the_coordinator_holds_groups() raises:
    var known = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = known.enrollment.enroll(_claiming(key, "m-1", DATA_A))
    known.ops.add_record(_record("db-1", _strings(DATA_A)))
    var done = approve_by_record(known.enrollment, key.key_hash(), _held("storage"), known.ops.records(), NOW)
    assert_equal(Int(done.kind), Int(ByRecord.APPROVED))
    assert_equal(done.approved.value().group, "storage")

    var unknown = Rig[MemoryRecords].memory()
    var other = HostKey.new()
    _ = unknown.enrollment.enroll(_claiming(other, "m-2", DATA_A))
    unknown.ops.add_record(_record("db-1", _strings(DATA_A)))
    var waits = approve_by_record(unknown.enrollment, other.key_hash(), _held("web"), unknown.ops.records(), NOW)
    assert_equal(Int(waits.kind), Int(ByRecord.WAITS))
    assert_equal(Int(waits.waits.kind), Int(Waits.UNKNOWN_HOST_GROUP))
    assert_equal(unknown.enrollment.store.request(other.key_hash(), NOW).value().state, "pending")


# Proves: on a coordinator that holds host groups the list shows a matched record's group as its role and its host group, a record
# that names only a role naming that group.
# Catches: a list that shows no group for a record added before groups.
def test_the_list_shows_the_group_of_a_record_that_names_only_a_role() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(_claiming(key, "m-1", DATA_A))
    rig.ops.add_record(_record("db-1", _strings(DATA_A)))
    var listed = list_pending(rig.enrollment, ListPendingRequest(0, "", False), rig.ops.records(), NOW, True)
    assert_equal(len(listed.requests), 1)
    assert_equal(listed.requests[0].inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(listed.requests[0].record_host_id, "db-1")
    assert_equal(listed.requests[0].record_role, "storage")
    assert_equal(listed.requests[0].record_host_group, "storage")


# Proves: records that share a data MAC are all found by it, and the places of the records a request matches come back in the order
# of the records whatever order the request claims its MACs in.
# Catches: a record index that keeps only the last record of a MAC, and matches listed in the order of the claimed MACs.
def test_records_that_share_a_mac_are_found_in_record_order() raises:
    var records = List[InventoryRecord]()
    records.append(_record("db-1", _strings(DATA_A)))
    records.append(_record("db-2", _strings(DATA_A, DATA_B)))
    var index = RecordIndex(records)
    var claims = StoreClaims("m-1", "", "", _strings(DATA_B, DATA_A), "", "", "")
    var places = index.matching(claims)
    assert_equal(len(places), 2)
    assert_equal(places[0], 0)
    assert_equal(places[1], 1)


# Proves: the requests that contest a record are answered in the order of their ids, each with the other, whatever order they are
# given in.
# Catches: contested requests answered in the order they were read, so that two answers differ by the order of the store.
def test_contested_requests_are_answered_in_the_order_of_their_ids() raises:
    var rig = Rig[MemoryRecords].memory()
    var one = HostKey.new()
    var two = HostKey.new()
    _ = rig.enrollment.enroll(_claiming(one, "m-1", DATA_A))
    _ = rig.enrollment.enroll(_claiming(two, "m-2", DATA_A))
    var found = rig.enrollment.store.pending(NOW)
    assert_equal(len(found), 2)
    var descending = List[RequestView]()
    if found[0].request_id.to_hex() > found[1].request_id.to_hex():
        descending.append(found[0].copy())
        descending.append(found[1].copy())
    else:
        descending.append(found[1].copy())
        descending.append(found[0].copy())
    var records = List[InventoryRecord]()
    records.append(_record("db-1", _strings(DATA_A)))

    var answered = contests(descending, records)

    assert_equal(len(answered), 2)
    assert_true(answered[0].request_id < answered[1].request_id)
    assert_equal(len(answered[0].others), 1)
    assert_equal(answered[0].others[0], answered[1].request_id)
    assert_equal(answered[1].others[0], answered[0].request_id)


# Proves: when the store cannot read the host's retiring mark (the third read of the look, after its row and its deny row) a host
# read as not denied is admitted with its identity, as the Rust `admission_of` judges `(Ok(false), _)` first
# (crates/hostkeeper-coordinator/src/enrollment/mod.rs); a denied host whose retiring mark cannot be read is refused `denied`,
# not read for a final report, and still named (the Rust `identity_of` reads only the host's approval); a certificate of a host
# whose role the heartbeat's grammar does not read (a role that starts with a digit) names nobody.
# Catches: an unreadable retiring mark refusing a host that is not denied, a denied host admitted or taken as retiring when its
# mark cannot be read, and a host with a role the heartbeat cannot name identified.
def test_an_unreadable_retiring_mark_admits_a_host_not_denied_and_refuses_a_denied_one() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    var certificate = enrolled(rig, key, "machine-1", "s1")
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(3)
    var kept = identity_of(rig.enrollment, Span(certificate))
    assert_equal(kept.kind, Admission.ADMITTED)
    assert_true(Bool(kept.identity))
    assert_equal(kept.identity.value().host_id.as_str(), "s1")

    assert_true(deny(rig.enrollment.store, host_id("s1")))
    assert_true(rig.enrollment.store.is_denied(host_id("s1")))
    rig.enrollment.store.records.reset_count()
    rig.enrollment.store.records.fail_at(3)
    var refused = identity_of(rig.enrollment, Span(certificate))
    assert_equal(refused.kind, Admission.DENIED)
    assert_false(refused.retiring)
    assert_true(Bool(refused.identity))
    assert_equal(refused.identity.value().host_id.as_str(), "s1")
    assert_equal(_kind(rig, certificate), Int(Admission.DENIED))

    var digit = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(digit, "machine-2"))
    store_approve(
        rig.enrollment.store,
        digit.key_hash(),
        digit.key_hash(),
        Decision(
            host_id=host_id("s2"),
            role=Role(_checked=String("1web")),
            services=List[ServiceName](),
            replace=False,
            host_group=Optional[String](),
        ),
        NOW,
    )
    var id = digit.key_hash()
    var challenge = rig.enrollment.poll(PollRequest(id.to_hex(), List[UInt8](), List[UInt8]()))
    var issued = rig.enrollment.poll(PollRequest(id.to_hex(), challenge.nonce.copy(), digit.sign_poll(id, Span(challenge.nonce))))
    assert_equal(_kind(rig, issued.certificate_der), Int(Admission.UNKNOWN))


# Proves: a server certificate file cannot be made for no name, for an IP address with no DNS name, or for a name that is no DNS
# name: `internal`; a file whose first certificate is a host's (it names a URI, not the coordinator's DNS name) is made again, not
# kept.
# Catches: a certificate with no name, or with an address alone, served as the coordinator's, and a file of another certificate kept
# because its validity is far.
def test_a_server_file_is_not_made_for_no_name_and_a_host_certificate_is_not_kept() raises:
    var rig = Rig[MemoryRecords].memory()
    var none = Optional[List[UInt8]]()
    var no_ips = List[IpAddr]()
    var refused = Optional[RpcError]()
    try:
        _ = ServerFile.keep(none.copy(), List[String](), no_ips, rig.enrollment.ca, rig.enrollment.store, NOW)
    except e:
        refused = Optional[RpcError](e)
    assert_true(Bool(refused))
    assert_equal(refused.value(), RpcError.internal())
    var lan = List[IpAddr]()
    lan.append(IpAddr.v4(192, 0, 2, 7))
    refused = Optional[RpcError]()
    try:
        _ = ServerFile.keep(none.copy(), List[String](), lan, rig.enrollment.ca, rig.enrollment.store, NOW)
    except e:
        refused = Optional[RpcError](e)
    assert_true(Bool(refused))
    assert_equal(refused.value(), RpcError.internal())
    refused = Optional[RpcError]()
    try:
        _ = ServerFile.keep(none.copy(), _strings("not a name"), no_ips, rig.enrollment.ca, rig.enrollment.store, NOW)
    except e:
        refused = Optional[RpcError](e)
    assert_true(Bool(refused))
    assert_equal(refused.value(), RpcError.internal())

    var key = HostKey.new()
    var host = enrolled(rig, key, "machine-1", "s1")
    var text = pem_encode("CERTIFICATE", Span(host))
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    var made = ServerFile.keep(
        Optional[List[UInt8]](bytes^), _strings(SERVER_NAME), no_ips, rig.enrollment.ca, rig.enrollment.store, NOW
    )
    assert_true(made.renewed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
