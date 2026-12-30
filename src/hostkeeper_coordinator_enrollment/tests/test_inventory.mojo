# =============================================================================
# test_inventory.mojo -- `Enrollment.List` over the enrollment store and the host inventory, and `Enrollment.Approve` of a
# request by the inventory: each pending request is shown with the one record it matches, none, or every candidate; a match
# against a record whose window is closed approves nothing; a MAC bound to an enrolled host is a duplicate claim; a request
# that matches exactly one record is approved as that record's host id (an empty host id is it; another needs `replace`), and
# a request that matches no record or several, or is a renewal, is approved as the host id named.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/enrollment/tests/inventory.rs (`the_pending_view_shows_the_one_matching_record_
# none_or_every_candidate`, `a_request_that_claims_no_mac_is_unmatched_and_still_approved_by_hand`, `a_matched_request_still_
# refuses_another_key`, `a_mac_bound_to_an_enrolled_host_shows_as_a_duplicate_claim_with_an_alert`) and inventory_approve.rs
# (all five: `a_matched_request_approved_without_a_host_id_is_approved_as_the_records`, `a_host_id_other_than_the_matched_
# records_is_refused_unless_the_approval_replaces`, `an_unmatched_request_is_approved_as_the_host_id_named_and_needs_one`,
# `an_ambiguous_match_or_a_renewal_is_approved_as_the_host_id_named`, `a_record_whose_host_id_breaks_its_rule_names_no_host`).
# The records are the ops port's; their windows are closed (they ended long before the enrollment's clock), so a matching
# request waits for an operator. The contested records are in test_inventory_contested.mojo.
#
# Differences: the record removed in the first test is left out of the list the call is given (the ops port has no
# `RemoveRecord`, which is an operator service, step H11); the log assertion of the last test of inventory.rs (the alert
# `duplicate enrollment claim`) is not made (the log has no capture sink): the duplicate claim itself is asserted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.testing import NOW, HostKey, host_id
from hostkeeper_proto.agent import Claims, EnrollState
from hostkeeper_proto.enrollment import InventoryMatch, ListPendingRequest, PendingEnrollment

from hostkeeper_coordinator_enrollment.approve import ApproveInput, approve, token_of
from hostkeeper_coordinator_enrollment.pending_list import list_pending
from hostkeeper_coordinator_enrollment.testing import LONG_BEFORE, Rig, approval, enroll_request, enrolled

comptime DB1_DATA = "0c:c4:7a:00:00:02"
comptime DB1_BMC = "0c:c4:7a:00:00:01"
comptime DB2_DATA = "0c:c4:7a:00:00:12"
comptime DAY: UInt64 = 86_400


def _text(value: Optional[String]) -> String:
    if value:
        return String("some:") + value.value()
    return String("none")


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


def _none() -> Optional[HostGroups]:
    return Optional[HostGroups]()


def _closed(host: String, data: List[String], bmc: String) -> InventoryRecord:
    """A storage record of `host` whose window ended long before the enrollment's clock."""
    return InventoryRecord(
        host,
        "storage",
        "",
        data.copy(),
        bmc,
        "",
        "",
        "operator",
        LONG_BEFORE,
        LONG_BEFORE + DAY,
        Optional[RecordUse](),
        Optional[Platform](),
    )


def _record(mut rig: Rig[MemoryRecords], host: String, data: List[String], bmc: String) raises:
    rig.ops.add_record(_closed(host, data, bmc))


def _post(mut rig: Rig[MemoryRecords], key: HostKey, machine: String, addresses: List[String], bmc: String) raises -> EnrollState:
    """Posts the request of `key` from `machine` claiming `addresses` and the BMC MAC `bmc` (empty for none)."""
    var request = enroll_request(key, machine)
    request.claims = Optional[Claims](Claims(machine, "", "", addresses.copy(), "", "", bmc))
    return rig.enrollment.enroll(request).state


def _listed(mut rig: Rig[MemoryRecords], records: List[InventoryRecord]) raises -> List[PendingEnrollment]:
    var response = list_pending(rig.enrollment, ListPendingRequest(0, "", False), records, rig.clock.now_unix())
    return response.requests.copy()


def _shown(mut rig: Rig[MemoryRecords], key: HostKey, records: List[InventoryRecord]) raises -> PendingEnrollment:
    """The one pending request of `key`."""
    var hex = key.key_hash().to_hex()
    var found = Optional[PendingEnrollment]()
    var all = _listed(rig, records)
    for i in range(len(all)):
        if all[i].request_id == hex:
            assert_false(Bool(found), "listed twice")
            found = Optional[PendingEnrollment](all[i].copy())
    assert_true(Bool(found), String("request ") + hex + " is not listed")
    return found.take()


def _state(rig: Rig[MemoryRecords], key: HostKey) raises -> String:
    return rig.enrollment.store.request(key.key_hash(), NOW).value().state


def _host(rig: Rig[MemoryRecords], key: HostKey) raises -> String:
    var view = rig.enrollment.store.request(key.key_hash(), NOW).value().copy()
    if view.host_id:
        return view.host_id.value().as_str()
    return String()


def _approval(key: HostKey, host: String, replace: Bool) raises -> ApproveInput:
    """The approval of `key`'s request as `host` (empty for none named), a storage host."""
    var input = approval(key, host)
    input.services = List[String]()
    input.replace = replace
    input.reason = "built today"
    return input^


def _tried(mut rig: Rig[MemoryRecords], input: ApproveInput) raises -> String:
    """The token the approval is refused with, or the host id it approved."""
    try:
        return approve(rig.enrollment, input, _none(), "operator").host_id.as_str()
    except refusal:
        return token_of(refusal)


def _after(rig: Rig[MemoryRecords], skip: Int) raises -> List[AuditEntry]:
    var all = rig.ops.entries()
    var out = List[AuditEntry]()
    for i in range(skip, len(all)):
        out.append(all[i].copy())
    return out^


# Proves: a pending request is shown with the record it matches: the one record (its host id and role, the key hash, the
# claims with the BMC MAC as they were made, in any spelling of the MAC, and a missing BMC claim not a mismatch), none (a
# stranger: unmatched, no host id or role) or every candidate (ambiguous, both host ids in order); and a record left out of
# the inventory is not matched any more.
# Catches: a pending request shown without its match, a match filled in from the wrong record, a BMC MAC lost on the way from
# the request to the view, a missing BMC claim taken as a mismatch, several matching records reduced to one, and a removed
# record still matched.
def test_the_pending_view_shows_the_one_matching_record_none_or_every_candidate() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), DB1_BMC)
    _record(rig, "db-2", _strings(DB2_DATA), "0c:c4:7a:00:00:11")
    var both_records = rig.ops.records()

    var exact = HostKey.new()
    _ = _post(rig, exact, "m-exact", _strings("0C-C4-7A-00-00-02"), "0C:C4:7A:00:00:01")
    var view = _shown(rig, exact, both_records)
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(view.record_host_id, "db-1")
    assert_equal(view.record_role, "storage")
    assert_equal(len(view.candidate_host_ids), 0)
    assert_equal(view.key_sha256, exact.key_hash().to_hex())
    assert_equal(view.claims.value().bmc_mac, "0C:C4:7A:00:00:01")
    assert_false(view.duplicate_claim)

    var no_bmc = HostKey.new()
    _ = _post(rig, no_bmc, "m-no-bmc", _strings("0c:c4:7a:00:00:12"), "")
    view = _shown(rig, no_bmc, both_records)
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)
    assert_equal(view.record_host_id, "db-2")

    var stranger = HostKey.new()
    _ = _post(rig, stranger, "m-stranger", _strings("0c:c4:7a:00:00:99"), "")
    view = _shown(rig, stranger, both_records)
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED)
    assert_equal(view.record_host_id, "")
    assert_equal(view.record_role, "")

    var both = HostKey.new()
    _ = _post(rig, both, "m-both", _strings("0c:c4:7a:00:00:02", "0c:c4:7a:00:00:12"), "")
    view = _shown(rig, both, both_records)
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_AMBIGUOUS)
    assert_equal(view.record_host_id, "")
    assert_equal(len(view.candidate_host_ids), 2)
    assert_equal(view.candidate_host_ids[0], "db-1")
    assert_equal(view.candidate_host_ids[1], "db-2")

    # db-1 is gone from the inventory.
    var without = List[InventoryRecord]()
    without.append(_closed("db-2", _strings(DB2_DATA), "0c:c4:7a:00:00:11"))
    assert_equal(
        _shown(rig, exact, without).inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED
    )
    assert_equal(_shown(rig, both, without).inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)


# Proves: a request from a daemon that claims no address and no BMC MAC (a daemon of a release before the claims were sent, or
# a host with no NIC the daemon can read) enrolls as it always did: it is shown as unmatched against every record, and an
# operator approves it by hand under the host id they give, after which it is an enrolled host.
# Catches: a request without MACs matching a record, being refused, or being left out of the pending list because it cannot be
# matched.
def test_a_request_that_claims_no_mac_is_unmatched_and_still_approved_by_hand() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), "")
    var key = HostKey.new()
    _ = _post(rig, key, "m-old", List[String](), "")
    var view = _shown(rig, key, rig.ops.records())
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_UNMATCHED)
    assert_equal(view.record_host_id, "")

    assert_equal(_tried(rig, _approval(key, "by-hand-1", False)), "by-hand-1")

    var hosts = rig.enrollment.store.enrolled_hosts()
    var found = False
    for i in range(len(hosts)):
        if hosts[i].host_id.as_str() == "by-hand-1":
            found = True
    assert_true(found)


# Proves: a match against an operator's record does not approve and does not let an approval through for a key other than the
# request's: the record fills in the host id, and the approval still names the key hash: another key's hash is refused
# `key_mismatch`, the request stays pending and matched, and its own key hash approves it as the record's host id, after which
# nothing is pending.
# Catches: a match against an operator's record that approves, or lets an approval through for a key other than the request's.
def test_a_matched_request_still_refuses_another_key() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), DB1_BMC)
    var key = HostKey.new()
    var posted = _post(rig, key, "m-1", _strings(DB1_DATA), DB1_BMC)
    assert_equal(posted.value, EnrollState.ENROLL_STATE_PENDING)
    var view = _shown(rig, key, rig.ops.records())
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)

    var other = HostKey.new()
    var crossed = _approval(key, view.record_host_id, False)
    crossed.role = view.record_role
    crossed.key_sha256 = other.key_hash().to_hex()
    assert_equal(_tried(rig, crossed), "key_mismatch")
    assert_equal(_state(rig, key), "pending")
    assert_equal(_shown(rig, key, rig.ops.records()).inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)

    var own = _approval(key, view.record_host_id, False)
    own.role = view.record_role
    assert_equal(_tried(rig, own), "db-1")
    assert_equal(len(_listed(rig, rig.ops.records())), 0)


# Proves: a second machine claiming a MAC of an enrolled host is a duplicate claim whatever record it matches: the answer to
# its Enroll says so, it is listed as a duplicate claim, and still matched to the record.
# Catches: a second machine claiming a MAC of an enrolled host shown as an ordinary pending request.
def test_a_mac_bound_to_an_enrolled_host_shows_as_a_duplicate_claim() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), DB1_BMC)
    var first = HostKey.new()
    _ = _post(rig, first, "m-1", _strings(DB1_DATA), DB1_BMC)
    assert_equal(_tried(rig, _approval(first, "db-1", False)), "db-1")

    var second = HostKey.new()
    var posted = _post(rig, second, "m-2", _strings("0c-c4-7a-00-00-02"), "")

    assert_equal(posted.value, EnrollState.ENROLL_STATE_DUPLICATE_CLAIM)
    var view = _shown(rig, second, rig.ops.records())
    assert_true(view.duplicate_claim)
    assert_equal(view.inventory_match.value, InventoryMatch.INVENTORY_MATCH_MATCHED)


# Proves: a request that matches one record, approved with no host id, is approved as the record's host id: the answer
# names it, the request is approved as it, and the audit holds one `enroll_approve` entry about it.
# Catches: an empty host id refused (or approved as anything but the record's) for a request that matches one record, the
# defaulted host id missing from the answer, and the approval or its audit entry naming another host id.
def test_a_matched_request_approved_without_a_host_id_is_approved_as_the_records() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), "")
    var key = HostKey.new()
    _ = _post(rig, key, "m-1", _strings(DB1_DATA), "")
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, _approval(key, "", False)), "db-1")

    assert_equal(_state(rig, key), "approved")
    assert_equal(_host(rig, key), "db-1")
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "enroll_approve")
    assert_equal(_text(lines[0].node_id), "some:db-1")


# Proves: a matched request approved under a host id other than its record's is refused `record_mismatch` unless the approval
# replaces: the refusal changes nothing and is audited with the host id named; with `replace` the host id named goes through,
# audited `enroll_replace`.
# Catches: a matched request approved under another host id without `replace`, a refused one that changes the request or is
# not audited `record_mismatch`, and `replace` not letting the operator's host id through.
def test_a_host_id_other_than_the_matched_records_is_refused_unless_the_approval_replaces() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), "")
    var key = HostKey.new()
    _ = _post(rig, key, "m-1", _strings(DB1_DATA), "")
    var before = len(rig.ops.entries())

    assert_equal(_tried(rig, _approval(key, "db-9", False)), "record_mismatch")

    assert_equal(_state(rig, key), "pending")
    assert_equal(_host(rig, key), "")
    assert_false(Bool(rig.enrollment.store.enrolled_host(host_id("db-9"))))
    var lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].by, "operator")
    assert_equal(lines[0].action, "enroll_approve_refused")
    assert_equal(_text(lines[0].node_id), "some:db-9")
    assert_equal(_text(lines[0].reason), String("some:record_mismatch; request ") + key.key_hash().to_hex())

    before = len(rig.ops.entries())
    assert_equal(_tried(rig, _approval(key, "db-9", True)), "db-9")
    assert_equal(_state(rig, key), "approved")
    assert_equal(_host(rig, key), "db-9")
    lines = _after(rig, before)
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "enroll_replace")
    assert_equal(_text(lines[0].node_id), "some:db-9")


# Proves: an unmatched request is approved as the host id named and needs one: with no record it is `invalid_host_id` for an
# empty host id and still pending; with a record that does not match it, the host id named approves it.
# Catches: an unmatched request held to the inventory (refused, or given a host id), and an empty host id for it approved as
# anything at all.
def test_an_unmatched_request_is_approved_as_the_host_id_named_and_needs_one() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = _post(rig, key, "m-1", _strings(DB1_DATA), "")

    assert_equal(_tried(rig, _approval(key, "", False)), "invalid_host_id")
    assert_equal(_state(rig, key), "pending")

    _record(rig, "db-2", _strings(DB2_DATA), "")
    assert_equal(_tried(rig, _approval(key, "web-1", False)), "web-1")
    assert_equal(_state(rig, key), "approved")
    assert_equal(_host(rig, key), "web-1")


# Proves: an ambiguous match is approved as the host id the operator names among its candidates (an empty host id is
# `invalid_host_id`, none of the candidates is picked), and a renewal that matches a record is approved as the host it
# renews (an empty host id is `invalid_host_id` too).
# Catches: an ambiguous match that picks one of its candidates for an empty host id, or that refuses the host id the operator
# chose; and a renewal held to a record it matches rather than to the host id it renews.
def test_an_ambiguous_match_or_a_renewal_is_approved_as_the_host_id_named() raises:
    var rig = Rig[MemoryRecords].memory()
    _record(rig, "db-1", _strings(DB1_DATA), "")
    _record(rig, "db-2", _strings(DB2_DATA), "")
    var both = HostKey.new()
    _ = _post(rig, both, "m-both", _strings(DB1_DATA, DB2_DATA), "")

    assert_equal(_tried(rig, _approval(both, "", False)), "invalid_host_id")
    assert_equal(_tried(rig, _approval(both, "db-2", False)), "db-2")

    var renewing = HostKey.new()
    _ = enrolled(rig, renewing, "m-renew", "s6")
    var renewal = enroll_request(renewing, "m-renew")
    renewal.renewal_of = "s6"
    renewal.claims = Optional[Claims](Claims("m-renew", "", "", _strings(DB2_DATA), "", "", ""))
    _ = rig.enrollment.enroll(renewal)
    # The renewal matches db-2's record alone, and is approved as the host it renews.
    assert_equal(_tried(rig, _approval(renewing, "", False)), "invalid_host_id")
    assert_equal(_tried(rig, _approval(renewing, "s6", False)), "s6")


# Proves: a record whose host id breaks the grammar (an ops file edited by hand) names no host: an approval with no host id
# is `invalid_host_id`, a key mismatch is still found, and a `replace` that names a host id goes through.
# Catches: a record whose host id breaks its rule approved under it, or answered as anything but `invalid_host_id`; and a key
# mismatch hidden behind the record's check.
def test_a_record_whose_host_id_breaks_its_rule_names_no_host() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = _post(rig, key, "m-1", _strings(DB1_DATA), "")
    var bad = _closed("Not_A_Host", _strings(DB1_DATA), "")
    bad.role = ""
    bad.at_unix = 0
    bad.approve_until_unix = 0
    rig.ops.add_record(bad^)

    assert_equal(_tried(rig, _approval(key, "", False)), "invalid_host_id")
    var other = HostKey.new()
    var crossed = _approval(key, "db-9", False)
    crossed.key_sha256 = other.key_hash().to_hex()
    assert_equal(_tried(rig, crossed), "key_mismatch")
    assert_equal(_state(rig, key), "pending")
    assert_equal(_tried(rig, _approval(key, "db-9", True)), "db-9")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
