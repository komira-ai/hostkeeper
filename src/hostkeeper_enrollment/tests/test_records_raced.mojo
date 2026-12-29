# =============================================================================
# test_records_raced.mojo -- decisions of the store raced by another writer of the same records.
# =============================================================================
#
# Ports the fifteen tests of crates/hostkeeper-enrollment/tests/raced.rs. Two stores over one fake stand for two
# coordinators over one database, and the fake runs the other one's decision between this one's reads and its write: a store
# over `Interleaving[H, MemoryRecords]` is the one raced ("mine"), a store over the plain `MemoryRecords` the other ("theirs"),
# and a hook `H` queued with `Two.between` is the other coordinator's write, run once before the write of the next call that
# writes (one queued hook for each write that checks what its decision read). Each write lands only on what its decision
# read, so the second to write decides again on what the first left and answers as the decision stands after it
# (docs/design/coordinator-multi-instance.md, section 6).
#
# The Rust closure queue holds a closure of any shape; Mojo has no closure that is Copyable, so one small struct per kind of
# write the other coordinator makes (approve, post, issue, reject, expire, deny and retire, move, heartbeat, nonce) holds the
# records handle and the arguments and builds its own store when it runs. What a Rust closure asserted about the other
# coordinator's own answer (that its deny was new, that it expired one request) is asserted by the hook, which fails the write
# it is run before when the answer is not that. Tests that queue hooks of two kinds in one test run each kind on a pair of
# stores of its own over fresh records (the claim of each half is unchanged).
#
# Not ported: nothing; the one change of shape is that the certificate the other coordinator issued is read back from the
# records (`MemoryRecords.issued`) instead of from the closure's answer, and that "exactly one serial was taken" is asserted by
# the next serial being the one after.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment.memory_records import Interleave, Interleaving, MemoryRecords
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash
from hostkeeper_enrollment.records import FIRST_SERIAL, Records
from hostkeeper_enrollment.store_approve import ApprovalRecord, approve, approve_recorded
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import (
    ApproveError,
    RejectError,
    StoreError as EnrollStoreError,
)
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_nonce import issue_mac_nonce
from hostkeeper_enrollment.store_post import allocate_serial, post, renewal_serial
from hostkeeper_enrollment.store_reject import deny, expire, reject, retire
from hostkeeper_enrollment.store_running import (
    RunningReport,
    ServiceReport,
    note_heartbeat,
    note_running,
    note_serving,
    report_live,
    set_membership,
)
from hostkeeper_enrollment.testing import (
    NOW,
    HostKey,
    SettableClock,
    decision,
    fixture_ca,
    host_id,
    new_request,
)

comptime Plain = EnrollmentStore[MemoryRecords]

# The request time-to-live the expiry tests use.
comptime TTL = UInt64(600)


def _other[E: Writable](e: E) -> EnrollStoreError:
    """The failure of a write the other coordinator was to make."""
    return EnrollStoreError.io(String("the other coordinator"), String(e))


# The other coordinator approves request `id` as `host`, recorded by `approver` unless that is empty.
@fieldwise_init
struct ApproveHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var id: KeyHash
    var host: String
    var approver: String

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        try:
            if self.approver.byte_length() == 0:
                _ = approve(store, self.id, self.id, decision(self.host, False), NOW)
            else:
                var record = ApprovalRecord(
                    self.approver.copy(), NOW + 10, String("racing"), Optional[MacNonceHash](), Optional[UInt64]()
                )
                _ = approve_recorded(store, self.id, self.id, decision(self.host, False), record^)
        except e:
            raise _other(e)


# The other coordinator posts `key`'s request from `machine` at `at`.
@fieldwise_init
struct PostHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var key: HostKey
    var machine: String
    var at: UInt64

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        try:
            _ = post(store, new_request(self.key, self.machine), self.at)
        except e:
            raise _other(e)


# The other coordinator issues request `id` (a hook that is not `active` does nothing).
@fieldwise_init
struct IssueHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var id: KeyHash
    var active: Bool

    def run(mut self) raises EnrollStoreError:
        if not self.active:
            return
        var store = Plain(self.records.copy())
        var clock = SettableClock(NOW)
        try:
            var ca = fixture_ca(clock)
            _ = issue(store, ca, self.id)
        except e:
            raise _other(e)


# The other coordinator rejects request `id`.
@fieldwise_init
struct RejectHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var id: KeyHash

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        try:
            _ = reject(store, self.id, NOW)
        except e:
            raise _other(e)


# The other coordinator sweeps at `now` under `ttl`, and must expire exactly `want` requests.
@fieldwise_init
struct ExpireHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var now: UInt64
    var ttl: UInt64
    var want: Int

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        var swept = expire(store, self.now, self.ttl)
        if len(swept) != self.want:
            raise EnrollStoreError.io(
                String("the other coordinator"),
                String("expired ") + String(len(swept)) + String(" requests, not ") + String(self.want),
            )


# The other coordinator denies `host`, which must be new, or retires it.
@fieldwise_init
struct DenyHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var host: String
    var retiring: Bool

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        if self.retiring:
            _ = retire(store, host_id(self.host))
        elif not deny(store, host_id(self.host)):
            raise EnrollStoreError.io(String("the other coordinator"), String("its deny was not new"))


# The other coordinator moves `host` into `group`.
@fieldwise_init
struct MoveHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var host: String
    var group: String

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        _ = set_membership(store, host_id(self.host), self.group, Optional[String]())


# The other coordinator notes the first heartbeat of `host` at `at`.
@fieldwise_init
struct HeartbeatHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var host: String
    var at: UInt64

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        note_heartbeat(store, host_id(self.host), self.at)


# The other coordinator issues the Mac nonce `hash` for `serial`, bound to `request`, which must be new.
@fieldwise_init
struct NonceHook(Interleave, Copyable, Movable):
    var records: MemoryRecords
    var hash: MacNonceHash
    var serial: String
    var request: KeyHash

    def run(mut self) raises EnrollStoreError:
        var store = Plain(self.records.copy())
        if not issue_mac_nonce(store, self.hash, self.serial, Optional[KeyHash](self.request.copy()), NOW):
            raise EnrollStoreError.io(String("the other coordinator"), String("its nonce was not new"))


struct Two[H: Interleave](Movable):
    """Two coordinators over one database: this one's store (raced), the other's, and the records they share."""

    var records: MemoryRecords
    var mine: EnrollmentStore[Interleaving[Self.H, MemoryRecords]]
    var theirs: Plain

    def __init__(out self):
        var shared = MemoryRecords()
        self.mine = EnrollmentStore[Interleaving[Self.H, MemoryRecords]](
            Interleaving[Self.H, MemoryRecords](shared.copy())
        )
        self.theirs = Plain(shared.copy())
        self.records = shared^

    def between(self, var hook: Self.H):
        """Runs `hook` (the other coordinator's write) before this one's next write checks what its decision read."""
        self.mine.records.push(hook^)

    def posted(mut self, key: HostKey, machine_id: String) raises -> KeyHash:
        """The pending request of `key`, posted by the other coordinator."""
        return post(self.theirs, new_request(key, machine_id), NOW).view.request_id.copy()

    def enrolled(mut self, host: String) raises -> HostKey:
        """`host` approved for a new key, by the other coordinator: the key."""
        var key = HostKey.new()
        var id = self.posted(key, "machine-of-" + host)
        _ = approve(self.theirs, id, id, decision(host, False), NOW)
        return key^


def _approve_error[R: Records](mut store: EnrollmentStore[R], id: KeyHash, host: String) raises -> ApproveError:
    try:
        _ = approve(store, id, id, decision(host, False), NOW)
    except e:
        return e^
    raise Error("approved, expected a refusal")


def _recorded_error[
    R: Records
](mut store: EnrollmentStore[R], id: KeyHash, host: String, approver: String) raises -> ApproveError:
    var record = ApprovalRecord(approver.copy(), NOW + 10, String("racing"), Optional[MacNonceHash](), Optional[UInt64]())
    try:
        _ = approve_recorded(store, id, id, decision(host, False), record^)
    except e:
        return e^
    raise Error("approved, expected a refusal")


def _reject_error[R: Records](mut store: EnrollmentStore[R], id: KeyHash) raises -> RejectError:
    try:
        _ = reject(store, id, NOW)
    except e:
        return e^
    raise Error("rejected, expected a refusal")


def _group_error[R: Records](mut store: EnrollmentStore[R], host: String, group: String) raises -> EnrollStoreError:
    try:
        _ = set_membership(store, host_id(host), group, Optional[String]())
    except e:
        return e^
    raise Error("moved, expected a refusal")


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _assert_group[R: Records](mut store: EnrollmentStore[R], host: String, group: String) raises:
    var got = store.membership(host_id(host))
    assert_true(Bool(got), group)
    assert_equal(got.value().host_group, group)
    assert_false(Bool(got.value().moving_from), group)


# Proves: of two approvals of one request, the one whose write comes second answers `not_pending` (Approved), as the request
# stands after the first, and writes nothing: the host id it named is not taken, and the request is approved as the first said.
# Catches: an approval that writes over another coordinator's approval of the same request because both read it pending (two
# host rows, or the first operator told of an approval the second replaced).
def test_an_approval_raced_by_another_approval_of_the_request_answers_not_pending() raises:
    var two = Two[ApproveHook]()
    var id = two.posted(HostKey.new(), "m-1")
    two.between(ApproveHook(two.records.copy(), id.copy(), String("web-1"), String()))
    var refused = _approve_error(two.mine, id, "web-2")
    assert_equal(refused.kind, ApproveError.NOT_PENDING)
    assert_equal(String(refused), "not_pending: the request is Approved")
    assert_true(Bool(two.mine.enrolled_host(host_id("web-1"))))
    assert_false(Bool(two.mine.enrolled_host(host_id("web-2"))))
    var request = two.mine.request(id, NOW)
    assert_true(Bool(request))
    assert_true(Bool(request.value().host_id))
    assert_equal(request.value().host_id.value().as_str(), "web-1")


# Proves: the same for an approval recorded with its approver: one recorded approval, the first's, and the second approver told
# `not_pending`.
# Catches: two `enroll_approve` audit entries for one request, one per coordinator.
def test_a_recorded_approval_raced_by_another_is_recorded_once() raises:
    var two = Two[ApproveHook]()
    var id = two.posted(HostKey.new(), "m-1")
    two.between(ApproveHook(two.records.copy(), id.copy(), String("web-1"), String("first")))
    var refused = _recorded_error(two.mine, id, "web-1", "second")
    assert_equal(refused.kind, ApproveError.NOT_PENDING)
    assert_equal(String(refused), "not_pending: the request is Approved")
    var recorded = two.mine.recorded_approvals()
    assert_equal(len(recorded), 1)
    assert_equal(recorded[0].approver, "first")


# Proves: of two approvals of two requests for one new host id, the second to write answers `host_id_taken`, and the host id
# is the first key's, the second request still waiting.
# Catches: a host row written where the decision read none, over the one another coordinator wrote in between (two keys
# approved for one host id).
def test_two_approvals_for_one_new_host_id_raced_admit_one() raises:
    var two = Two[ApproveHook]()
    var first = HostKey.new()
    var second = HostKey.new()
    var a = two.posted(first, "m-1")
    var b = two.posted(second, "m-2")
    two.between(ApproveHook(two.records.copy(), b.copy(), String("web-1"), String()))
    var refused = _approve_error(two.mine, a, "web-1")
    assert_equal(refused.kind, ApproveError.HOST_ID_TAKEN)
    assert_equal(String(refused), "host_id_taken: another key holds this host id")
    assert_true(Bool(two.mine.host_role_for(host_id("web-1"), second.key_hash())))
    var view = two.mine.request(a, NOW)
    assert_true(Bool(view))
    assert_equal(view.value().state, "pending")


# Proves: a key posted on two coordinators at once is one request: the second post finds the first's and answers it as a
# repost, the pending list holds it once, and the time kept is the first post's.
# Catches: a request written where the post read none, over the one the other wrote.
def test_a_key_posted_by_two_at_once_is_one_request() raises:
    var two = Two[PostHook]()
    var key = HostKey.new()
    two.between(PostHook(two.records.copy(), key.copy(), String("m-1"), NOW))
    var mine = post(two.mine, new_request(key, "m-1"), NOW + 1)
    assert_true(mine.reposted)
    assert_equal(len(two.mine.pending(NOW + 1)), 1)
    var posted = two.mine.request(mine.view.request_id, NOW + 1)
    assert_true(Bool(posted))
    assert_equal(posted.value().posted_unix, NOW, "the first post's")


# Proves: when another coordinator issues a request between this one's read of it and its reservation of a serial, this one
# returns the certificate the other recorded, the same bytes and serial, does not say it is the first, and no second serial is
# taken.
# Catches: a second serial reserved, or a second certificate recorded, for one request and round.
def test_an_issue_raced_at_its_reservation_returns_the_certificate_recorded() raises:
    var two = Two[IssueHook]()
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var id = two.posted(HostKey.new(), "m-1")
    _ = approve(two.theirs, id, id, decision("web-1", False), NOW)
    two.between(IssueHook(two.records.copy(), id.copy(), True))
    var mine = issue(two.mine, ca, id)
    var theirs = two.records.issued(id)
    assert_true(Bool(theirs), "the other issued")
    assert_false(mine.first)
    assert_true(_same(mine.certificate_der, theirs.value().certificate_der))
    assert_equal(mine.serial, theirs.value().serial)
    assert_equal(mine.serial, FIRST_SERIAL)
    assert_equal(allocate_serial(two.theirs), FIRST_SERIAL + 1, "one serial was taken")


# Proves: when another coordinator records the certificate of a request between this one's reservation and its own record,
# this one returns the other's: one certificate is ever recorded and returned for the request and round, whichever was signed
# first.
# Catches: a certificate recorded over another coordinator's, so two hosts' daemons hold two certificates of one round.
def test_an_issue_raced_at_its_record_returns_the_certificate_recorded() raises:
    var two = Two[IssueHook]()
    var clock = SettableClock(NOW)
    var ca = fixture_ca(clock)
    var id = two.posted(HostKey.new(), "m-1")
    _ = approve(two.theirs, id, id, decision("web-1", False), NOW)
    # The first write of the issue, the reservation of the serial, is not raced; the second, the record, is.
    two.between(IssueHook(two.records.copy(), id.copy(), False))
    two.between(IssueHook(two.records.copy(), id.copy(), True))
    var mine = issue(two.mine, ca, id)
    var theirs = two.records.issued(id)
    assert_true(Bool(theirs), "the other issued")
    assert_false(mine.first)
    assert_true(_same(mine.certificate_der, theirs.value().certificate_der))
    var again = issue(two.mine, ca, id)
    assert_true(_same(again.certificate_der, theirs.value().certificate_der))


# Proves: a rejection raced by an approval of the request answers `not_pending` (Approved) and leaves the approval; an
# approval raced by a rejection answers `not_pending` (Denied) and enrolls no host.
# Catches: a rejection written over an approval (a host row whose request is denied), or an approval written over a rejection.
def test_a_rejection_and_an_approval_of_one_request_decide_once() raises:
    var approving = Two[ApproveHook]()
    var id = approving.posted(HostKey.new(), "m-1")
    approving.between(ApproveHook(approving.records.copy(), id.copy(), String("web-1"), String()))
    var rejected = _reject_error(approving.mine, id)
    assert_equal(rejected.kind, RejectError.NOT_PENDING)
    assert_equal(String(rejected), "not_pending: the request is Approved")
    assert_true(Bool(approving.mine.enrolled_host(host_id("web-1"))), "the approval stands")

    var rejecting = Two[RejectHook]()
    var other = rejecting.posted(HostKey.new(), "m-2")
    rejecting.between(RejectHook(rejecting.records.copy(), other.copy()))
    var approved = _approve_error(rejecting.mine, other, "web-2")
    assert_equal(approved.kind, ApproveError.NOT_PENDING)
    assert_equal(String(approved), "not_pending: the request is Denied")
    assert_false(Bool(rejecting.mine.enrolled_host(host_id("web-2"))))


# Proves: an expiry raced by an approval of one of the requests it expires expires the others only; an expiry raced by another
# expiry expires nothing more, so each request is expired, and answered expired, once.
# Catches: an approval undone by an expiry that read the request pending, or one request returned as expired by two
# coordinators (two `request_expired` audit entries).
def test_an_expiry_raced_by_an_approval_or_an_expiry_expires_each_request_once() raises:
    var approving = Two[ApproveHook]()
    var a = approving.posted(HostKey.new(), "m-1")
    var b = approving.posted(HostKey.new(), "m-2")
    approving.between(ApproveHook(approving.records.copy(), a.copy(), String("web-1"), String()))
    var expired = expire(approving.mine, NOW + TTL + 1, TTL)
    assert_equal(len(expired), 1)
    assert_equal(String(expired[0].request_id), String(b))
    var view = approving.mine.request(a, NOW + TTL + 1)
    assert_true(Bool(view))
    assert_equal(view.value().state, "approved")

    var sweeping = Two[ExpireHook]()
    var c = sweeping.posted(HostKey.new(), "m-3")
    sweeping.between(ExpireHook(sweeping.records.copy(), NOW + TTL + 2, TTL, 1))
    var again = expire(sweeping.mine, NOW + TTL + 2, TTL)
    assert_equal(len(again), 0)
    var swept = sweeping.mine.request(c, NOW + TTL + 2)
    assert_true(Bool(swept))
    assert_equal(swept.value().state, "expired")


# Proves: of two denials of one host at once, exactly one says the deny row is new (the other coordinator's, which the hook
# insists on; this one's answers false); a retirement raced by another leaves the row retired.
# Catches: two coordinators both told the deny is new (two `host_retire` audit entries).
def test_two_denials_of_one_host_at_once_are_new_once() raises:
    var two = Two[DenyHook]()
    _ = two.enrolled("web-1")
    var host = host_id("web-1")
    two.between(DenyHook(two.records.copy(), String("web-1"), False))
    assert_false(deny(two.mine, host))

    two.between(DenyHook(two.records.copy(), String("web-1"), True))
    _ = retire(two.mine, host)
    assert_true(two.mine.is_denied(host))
    assert_false(two.mine.is_retiring(host))


def _running() -> RunningReport:
    var services = List[ServiceReport]()
    services.append(ServiceReport(String("api"), String("2.0"), String("deb"), Optional[String]()))
    return RunningReport(String("hostkeeper"), String("1.0"), services^)


# Proves: a heartbeat's first-heartbeat, first-serving and running records, and the duplicate mark, written over a host record
# another coordinator changed since it was read, are written on the record as that coordinator left it: the group it moved the
# host to stays, and each of the four marks lands.
# Catches: a stale host record written back whole by a heartbeat, undoing another coordinator's change of the host (its group,
# its key, its role).
def test_a_heartbeat_mark_raced_by_a_change_of_the_host_keeps_the_change() raises:
    var two = Two[MoveHook]()
    _ = two.enrolled("web-1")
    var host = host_id("web-1")
    two.between(MoveHook(two.records.copy(), String("web-1"), String("a")))
    note_heartbeat(two.mine, host, NOW + 1)
    two.between(MoveHook(two.records.copy(), String("web-1"), String("b")))
    note_serving(two.mine, host, NOW + 2)
    two.between(MoveHook(two.records.copy(), String("web-1"), String("c")))
    note_running(two.mine, host, _running(), NOW + 3)
    assert_false(report_live(two.mine, host, "m-1", NOW + 4))
    two.between(MoveHook(two.records.copy(), String("web-1"), String("d")))
    assert_true(report_live(two.mine, host, "m-2", NOW + 5))

    var held = two.mine.enrolled_host(host)
    assert_true(Bool(held))
    assert_equal(held.value().host_group, "d")
    assert_equal(held.value().first_heartbeat_unix.value(), NOW + 1)
    assert_equal(held.value().first_serving_unix.value(), NOW + 2)
    assert_true(Bool(held.value().running))
    assert_equal(held.value().running.value().agent_version, "1.0")
    assert_equal(len(held.value().running.value().services), 1)
    assert_equal(held.value().running.value().services[0].service, "api")
    assert_true(two.mine.is_duplicate(host, NOW + 5))


# Proves: a heartbeat raced by another coordinator's record of the same first heartbeat keeps the first one's time.
# Catches: a first heartbeat written twice, the later time over the earlier.
def test_a_first_heartbeat_raced_by_another_keeps_the_first() raises:
    var two = Two[HeartbeatHook]()
    _ = two.enrolled("web-1")
    var host = host_id("web-1")
    two.between(HeartbeatHook(two.records.copy(), String("web-1"), NOW + 1))
    note_heartbeat(two.mine, host, NOW + 2)
    var held = two.mine.enrolled_host(host)
    assert_true(Bool(held))
    assert_equal(held.value().first_heartbeat_unix.value(), NOW + 1)


# Proves: a move of a host raced by another answers the membership the other left, which the caller writes back should its own
# other write fail, and the group is then this one's.
# Catches: a move that answers the membership it read before the other's move, so a caller's undo writes back a group the
# host had already left.
def test_a_move_raced_by_another_answers_the_membership_the_other_left() raises:
    var two = Two[MoveHook]()
    _ = two.enrolled("web-1")
    var host = host_id("web-1")
    two.between(MoveHook(two.records.copy(), String("web-1"), String("db")))
    var before = set_membership(two.mine, host, "web", Optional[String]())
    assert_true(Bool(before))
    assert_equal(before.value().host_group, "db")
    assert_false(Bool(before.value().moving_from))
    _assert_group(two.mine, "web-1", "web")


# Proves: a Mac nonce issued by another coordinator between this one's read and write is not issued again: this one answers
# that it exists, and the other's record (its request) stays.
# Catches: a nonce record written over another's (its request or serial replaced).
def test_a_mac_nonce_raced_by_the_same_nonce_is_issued_once() raises:
    var two = Two[NonceHook]()
    var hash = MacNonceHash.of(String("a nonce of sixteen bytes or more").as_bytes())
    var first = KeyHash.of_spki(String("first").as_bytes())
    var second = KeyHash.of_spki(String("second").as_bytes())
    two.between(NonceHook(two.records.copy(), hash.copy(), String("C02"), first.copy()))
    var mine = issue_mac_nonce(two.mine, hash, "C02", Optional[KeyHash](second.copy()), NOW + 1)
    assert_false(mine)
    var held = two.records.mac_nonce(hash)
    assert_true(Bool(held))
    assert_true(_same(held.value().request_id, first.as_bytes()))
    assert_equal(held.value().issued_unix, NOW)


# Proves: a renewal's serial is taken only while the host holds the key and is not denied, in the same write: a deny another
# coordinator records in between refuses it and takes no serial; another key is refused; the host's own key, with nothing in
# between, takes the next serial, which is the first.
# Catches: a certificate signed for a host denied between the renewal's check and its serial.
def test_a_renewal_raced_by_a_deny_takes_no_serial() raises:
    var two = Two[DenyHook]()
    var denied_key = two.enrolled("web-1")
    var renewing_key = two.enrolled("web-2")
    var denied = host_id("web-1")
    var renewing = host_id("web-2")
    two.between(DenyHook(two.records.copy(), String("web-1"), False))
    var refused = renewal_serial(two.mine, denied, denied_key.key_hash())
    assert_false(Bool(refused), "a denied host does not renew")
    var other = renewal_serial(two.mine, renewing, denied_key.key_hash())
    assert_false(Bool(other), "another key may not renew")
    var serial = renewal_serial(two.mine, renewing, renewing_key.key_hash())
    assert_true(Bool(serial))
    assert_equal(serial.value(), FIRST_SERIAL, "the refused renewals took no serial")


# Proves: a decision raced on two runs lands on its third, answered as the two writers before it left the records; one raced
# on each of its three runs is refused, with nothing written, and the refusal names the record another writer changed.
# Catches: a decision retried until it lands however often the records change under it, a refusal answered as if the write had
# landed, or one returned while a run that would land is left.
def test_a_decision_raced_on_every_run_is_refused_and_writes_nothing() raises:
    var two = Two[MoveHook]()
    _ = two.enrolled("web-1")
    var host = host_id("web-1")
    two.between(MoveHook(two.records.copy(), String("web-1"), String("a")))
    two.between(MoveHook(two.records.copy(), String("web-1"), String("b")))
    var before = set_membership(two.mine, host, "web", Optional[String]())
    assert_true(Bool(before), "moved on the third run")
    assert_equal(before.value().host_group, "b")
    assert_false(Bool(before.value().moving_from))

    two.between(MoveHook(two.records.copy(), String("web-1"), String("c")))
    two.between(MoveHook(two.records.copy(), String("web-1"), String("d")))
    two.between(MoveHook(two.records.copy(), String("web-1"), String("e")))
    var refused = _group_error(two.mine, "web-1", "web")
    assert_equal(refused.kind, EnrollStoreError.RACED)
    assert_equal(
        String(refused),
        "memory/hosts/web-1 was changed by another writer since it was read: nothing is written",
    )
    _assert_group(two.mine, "web-1", "e")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
