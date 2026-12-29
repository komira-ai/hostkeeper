# =============================================================================
# test_pg_races.mojo -- enrollment on two coordinators over one database: two enrollment stores, each over a `PgRecords` of a
# store of its own, with no lock between them in the process. A decision's write lands only on the records it read; a deny
# row and a host row are read fresh.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/enrollment_races.rs (`one_request_is_approved_once`,
# `denied_host_is_refused_by_the_other_task`, `one_certificate_is_issued_per_round_by_two_tasks`, `expiry_on_two_tasks_
# expires_each_request_once`, `an_approval_and_a_rejection_on_two_tasks_decide_once`, `two_tasks_denying_one_host_see_it_new_
# once`, `a_move_on_one_task_is_kept_by_a_heartbeat_on_the_other`, `a_record_seen_absent_and_written_meanwhile_is_refused_not_
# overwritten`).
#
# Differences from the Rust tests:
# - Where two decisions race, Rust makes both read, then lets both write at once at a barrier and lets the database decide
#   which lands. Here the decision of the first coordinator (`a`) reads, and the other coordinator's whole operation (`b`)
#   then lands before `a`'s write checks what `a` saw: the wrapper `Interleaving` over `a`'s `PgRecords` runs `b`'s operation
#   (the `Hook`) once, before `a`'s next write. So `a` is always the one whose write is refused as raced; it decides again on
#   the records as `b` left them (`DECISION_RUNS`), which is what the loser of the Rust race does. Each test that has a
#   winner and a loser of either order is run with the roles of both orders when the outcome differs by order.
# - The coordinator's layer is not here (this package does not depend on hostkeeper_coordinator_enrollment): the Rust tests
#   `one_request_is_approved_once` and `denied_host_is_refused_by_the_other_task` run `Enrollment.approve`, `deny_host` and
#   `admission`, with the audit log. Here they run the enrollment store's `approve`, `deny`, `retire`, `is_denied` and
#   `is_retiring` (`Admission` is `Admitted` for a host not denied, `Retiring` for one denied and retiring, `Denied` for one
#   denied and not retiring); the audit lines of an approval and of a refused one are asserted in the tests of
#   hostkeeper_coordinator_enrollment (test_approve.mojo, test_audit.mojo).
# - The CA of the issue test is made by the test (`Ca.make`, as Rust's `Ca::init`).
# - `a_record_seen_absent_and_written_meanwhile_is_refused_not_overwritten` runs on two `fork_join` threads: one writes and
#   waits for the record's lock, which a session of the test holds; the other sees the write waiting in `pg_locks` (polled,
#   bounded by a count of looks, no pause), then writes the record in a transaction and releases the lock. A second test of it
#   (`..._without_a_lock_wait`) does the same without a lock held: the record is written by the other coordinator between the
#   read and the write, on the one thread.
# - `a_token_id_spent_on_one_task_is_refused_as_spent_on_the_other` is the spent ids of the store, ported with H8
#   (test_pg_queue_seq.mojo / test_pg_edits.mojo), not here.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from db_postgres.wire.pg_types import PgValue
from fork_join import ForkJoinBody, fork_join

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.memory_records import Interleave, Interleaving
from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.store_approve import approve
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment.store_issue import issue
from hostkeeper_enrollment.store_post import post
from hostkeeper_enrollment.store_reject import deny, expire, reject, retire
from hostkeeper_enrollment.store_running import RunningReport, ServiceReport, note_running, set_membership
from hostkeeper_enrollment.testing import HostKey, NOW, SettableClock as EnrollClock, decision, new_request
from hostkeeper_enrollment_store.store import Host

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS, Timeouts
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.pg_records import PgRecords, RECORD_LOCK_CLASS
from hostkeeper_coordinator_store.postgres import Postgres, open_store, open_store_with
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, Session, StatementCount, text_at

comptime _TRIES = 20000
comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime Pg = PgRecords[SettableClock]

comptime APPROVE = 0
comptime REJECT = 1
comptime ISSUE = 2
comptime EXPIRE = 3
comptime DENY = 4
comptime RUN = 5
comptime MOVE = 6


def _dsn(server: TestServer, db: String) raises -> Dsn:
    return Dsn.parse(
        "host=127.0.0.1 port="
        + String(Int(server.port))
        + " user="
        + String(USER)
        + " password="
        + String(PASSWORD)
        + " dbname="
        + db
        + " sslmode=disable application_name="
        + db
    )


def _options() -> Options:
    return Options(
        4, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _clone(server: TestServer, db: String) raises:
    """The database `db`, a copy of the migrated template, with the store's schema first on its search path."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')


def _two_tasks(server: TestServer, db: String) raises -> Tuple[Postgres[SettableClock], Postgres[SettableClock]]:
    """Two coordinators started on a copy of the template named `db`, each with its own sessions and its own instance row."""
    _clone(server, db)
    var first = open_store(_dsn(server, db), _options(), "first", AT, SettableClock(SPENT_NOW))
    var second = open_store(_dsn(server, db), _options(), "second", AT, SettableClock(SPENT_NOW))
    return (first.store.copy(), second.store.copy())


def _runs() -> RunningReport:
    return RunningReport(agent_name="hostkeeper", agent_version="1.0", services=List[ServiceReport]())


def _filled_hex(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


struct Answer(Movable):
    """What the hook's operation answered, for the test to read."""

    var ran: Int
    var ok: Bool
    var text: String
    var flag: Bool
    var ids: List[String]
    var der: List[UInt8]
    var serial: UInt64

    def __init__(out self):
        self.ran = 0
        self.ok = False
        self.text = String()
        self.flag = False
        self.ids = List[String]()
        self.der = List[UInt8]()
        self.serial = 0


struct Hook(Interleave, Copyable, Movable):
    """The other coordinator's operation, run once between `a`'s read and `a`'s write."""

    var store: EnrollmentStore[Pg]
    var action: Int
    var answer: ArcPointer[Answer]
    var id: KeyHash
    var host: HostId
    var group: String
    var ca: Optional[ArcPointer[Ca[EnrollClock]]]
    var now: UInt64
    var ttl: UInt64

    def __init__(
        out self,
        var store: EnrollmentStore[Pg],
        action: Int,
        var answer: ArcPointer[Answer],
        id: KeyHash,
        host: HostId,
    ):
        self.store = store^
        self.action = action
        self.answer = answer^
        self.id = id.copy()
        self.host = host.copy()
        self.group = String("db")
        self.ca = Optional[ArcPointer[Ca[EnrollClock]]]()
        self.now = NOW
        self.ttl = 600

    def run(mut self) raises EnrollStoreError:
        self.answer[].ran += 1
        if self.action == APPROVE:
            try:
                _ = approve(self.store, self.id, self.id, decision(self.host.as_str(), False), self.now)
                self.answer[].ok = True
            except e:
                self.answer[].text = String(e)
        elif self.action == REJECT:
            try:
                _ = reject(self.store, self.id, self.now)
                self.answer[].ok = True
            except e:
                self.answer[].text = String(e)
        elif self.action == ISSUE:
            try:
                var issued = issue(self.store, self.ca.value()[], self.id)
                self.answer[].ok = True
                self.answer[].flag = issued.first
                self.answer[].der = issued.certificate_der.copy()
                self.answer[].serial = issued.serial
            except e:
                self.answer[].text = String(e)
        elif self.action == EXPIRE:
            try:
                var expired = expire(self.store, self.now, self.ttl)
                self.answer[].ok = True
                for view in expired:
                    self.answer[].ids.append(view.request_id.to_hex())
            except e:
                self.answer[].text = String(e)
        elif self.action == DENY:
            try:
                self.answer[].flag = deny(self.store, self.host)
                self.answer[].ok = True
            except e:
                self.answer[].text = String(e)
        elif self.action == RUN:
            try:
                note_running(self.store, self.host, _runs(), self.now)
                self.answer[].ok = True
            except e:
                self.answer[].text = String(e)
        else:
            try:
                _ = set_membership(self.store, self.host, self.group, Optional[String]())
                self.answer[].ok = True
            except e:
                self.answer[].text = String(e)


comptime Inter = Interleaving[Hook, Pg]


struct Rig(Movable):
    """Two coordinators' enrollment stores over one database: `a` over the first coordinator's records wrapped to run a
    hook before its next write, `b` over the second's."""

    var first: Postgres[SettableClock]
    var second: Postgres[SettableClock]
    var inter: Inter
    var a: EnrollmentStore[Inter]
    var b: EnrollmentStore[Pg]
    var answer: ArcPointer[Answer]

    def __init__(out self, var first: Postgres[SettableClock], var second: Postgres[SettableClock]):
        var inter = Inter(Pg.over(first))
        self.a = EnrollmentStore[Inter](inter.copy())
        self.b = EnrollmentStore[Pg](Pg.over(second))
        self.inter = inter^
        self.first = first^
        self.second = second^
        self.answer = ArcPointer[Answer](Answer())

    def posted(mut self, machine_id: String) raises -> KeyHash:
        """A pending request of a new key, posted on the second coordinator; its id is the key's hash."""
        var key = HostKey.new()
        return post(self.b, new_request(key, machine_id), NOW).view.request_id.copy()

    def hook(self, action: Int, id: KeyHash, host: String) raises -> Hook:
        """The other coordinator's operation `action` on the request `id` and the host `host`."""
        return Hook(self.b.copy(), action, self.answer.copy(), id, HostId.parse(host))

    def stop(self):
        self.first.stop()
        self.second.stop()


def _rig(server: TestServer, db: String) raises -> Rig:
    var tasks = _two_tasks(server, db)
    return Rig(tasks[0].copy(), tasks[1].copy())


def _approve_text(mut rig: Rig, id: KeyHash, host: String) raises -> String:
    """The refusal of an approval of `id` as `host` on the first coordinator, empty when it is made."""
    try:
        _ = approve(rig.a, id, id, decision(host, False), NOW)
    except e:
        return String(e)
    return String()


# Proves: two approvals of one request on two coordinators, each having read it pending, approve it once: the second
# coordinator's lands first, and the first's, refused as raced, decides again and is answered `not_pending`, as the request
# stands after the other's; the request is the other's approval, and the host id the first named was not taken.
# Catches: an approval written over the other coordinator's because both read the request pending (two hosts enrolled for one
# request, the first operator told of an approval that was replaced).
def test_one_request_is_approved_once(server: TestServer) raises:
    var rig = _rig(server, "race_approve")
    var id = rig.posted("m-1")
    var hook = rig.hook(APPROVE, id, "web-2")
    rig.inter.push(hook^)
    var refused = _approve_text(rig, id, "web-1")
    assert_equal(refused, "not_pending: the request is Approved")
    assert_equal(rig.answer[].ran, 1)
    assert_true(rig.answer[].ok, rig.answer[].text)
    var view = rig.a.request(id, NOW).value().copy()
    assert_equal(view.state, "approved")
    assert_equal(view.host_id.value().as_str(), "web-2")
    assert_true(Bool(rig.a.enrolled_host(HostId.parse("web-2"))), "the other's host is enrolled")
    assert_false(Bool(rig.a.enrolled_host(HostId.parse("web-1"))), "the host the refused approval named is not")
    rig.stop()


# Proves: a host approved on one coordinator is enrolled on the other at its next read, and a host denied on one is refused
# by the other's next read, then retired there too, with no restart: the deny row is read fresh and nothing of it is kept in
# one coordinator's memory.
# Catches: a host or deny row served from one coordinator's memory, so the other refuses a host approved elsewhere, or keeps
# admitting one retired elsewhere.
def test_denied_host_is_refused_by_the_other_task(server: TestServer) raises:
    var rig = _rig(server, "race_denied")
    var host = HostId.parse("web-1")
    assert_false(rig.b.is_denied(host), "never approved: admitted")
    var id = rig.posted("m-1")
    _ = approve(rig.b, id, id, decision("web-1", False), NOW)
    assert_true(Bool(rig.a.enrolled_host(host)), "approved on the other")
    assert_false(rig.a.is_denied(host))

    assert_true(deny(rig.a, host), "the deny row is new")
    assert_true(rig.b.is_denied(host), "denied on the other")
    assert_true(rig.b.is_retiring(host), "retiring on the other")
    assert_false(deny(rig.b, host), "denied already")
    _ = retire(rig.a, host)
    assert_true(rig.b.is_denied(host))
    assert_false(rig.b.is_retiring(host), "retired on the other")
    rig.stop()


# Proves: two coordinators issuing one approved request at once return the same certificate, with one serial, and exactly one
# of them says it issued it: the second coordinator's issue lands first, and the first's write, refused as raced, finds the
# certificate and answers it as already issued; a third issue reads it back.
# Catches: two serials reserved, or two certificates recorded, for one request and round (two `enroll_issued` audit entries,
# and a daemon holding a certificate the store does not).
def test_one_certificate_is_issued_per_round_by_two_tasks(server: TestServer) raises:
    var rig = _rig(server, "race_issue")
    var shared = ArcPointer[Ca[EnrollClock]](Ca[EnrollClock].make(EnrollClock(NOW)))
    var id = rig.posted("m-1")
    _ = approve(rig.a, id, id, decision("web-1", False), NOW)
    var hook = rig.hook(ISSUE, id, "web-1")
    hook.ca = Optional[ArcPointer[Ca[EnrollClock]]](shared.copy())
    rig.inter.push(hook^)
    var mine = issue(rig.a, shared[], id)
    assert_equal(rig.answer[].ran, 1)
    assert_true(rig.answer[].ok, rig.answer[].text)
    assert_true(rig.answer[].der == mine.certificate_der)
    assert_equal(rig.answer[].serial, mine.serial)
    assert_true(rig.answer[].flag != mine.first, "one says it was first")
    var again = issue(rig.b, shared[], id)
    assert_true(again.certificate_der == mine.certificate_der)
    assert_false(again.first)
    rig.stop()


def _count_of(ids: List[String], wanted: String) -> Int:
    var n = 0
    for id in ids:
        if id == wanted:
            n += 1
    return n


# Proves: two coordinators expiring the same requests at once expire each once: between them they answer every request that
# waited too long, and no request twice.
# Catches: one request expired, and audited `request_expired`, by both coordinators.
def test_expiry_on_two_tasks_expires_each_request_once(server: TestServer) raises:
    var rig = _rig(server, "race_expire")
    var posted = List[KeyHash]()
    posted.append(rig.posted("m-1"))
    posted.append(rig.posted("m-2"))
    posted.append(rig.posted("m-3"))
    var now = NOW + 601
    var hook = rig.hook(EXPIRE, posted[0], "web-1")
    hook.now = now
    hook.ttl = 600
    rig.inter.push(hook^)
    var mine = expire(rig.a, now, 600)
    assert_equal(rig.answer[].ran, 1)
    assert_true(rig.answer[].ok, rig.answer[].text)
    var expired = rig.answer[].ids.copy()
    for view in mine:
        expired.append(view.request_id.to_hex())
    assert_equal(len(expired), 3)
    for i in range(len(posted)):
        assert_equal(_count_of(expired, posted[i].to_hex()), 1, "answered once: " + posted[i].to_hex())
        assert_equal(rig.a.request(posted[i], now).value().state, "expired")
    rig.stop()


# Proves: an approval and a rejection of one request on two coordinators at once decide it once, whichever lands first: the
# one that lands second is answered `not_pending` as the request stands, and the request and the host row are as the first
# left them.
# Catches: a rejection written over an approval (a host enrolled whose request is denied), or the reverse.
def test_an_approval_and_a_rejection_on_two_tasks_decide_once(server: TestServer) raises:
    var rig = _rig(server, "race_decide")
    var id = rig.posted("m-1")
    var hook = rig.hook(REJECT, id, "web-1")
    rig.inter.push(hook^)
    assert_equal(_approve_text(rig, id, "web-1"), "not_pending: the request is Denied")
    assert_true(rig.answer[].ok, rig.answer[].text)
    assert_equal(rig.a.request(id, NOW).value().state, "denied")
    assert_false(Bool(rig.a.enrolled_host(HostId.parse("web-1"))))
    rig.stop()

    var other = _rig(server, "race_decide_other")
    var second = other.posted("m-1")
    var approving = other.hook(APPROVE, second, "web-1")
    other.inter.push(approving^)
    var refused = String()
    try:
        _ = reject(other.a, second, NOW)
    except e:
        refused = String(e)
    assert_equal(refused, "not_pending: the request is Approved")
    assert_true(other.answer[].ok, other.answer[].text)
    assert_equal(other.a.request(second, NOW).value().state, "approved")
    assert_true(Bool(other.a.enrolled_host(HostId.parse("web-1"))))
    other.stop()


# Proves: two coordinators denying one host at once: exactly one is told the deny row is new.
# Catches: both told it is new (two `host_retire` audit entries for one retirement).
def test_two_tasks_denying_one_host_see_it_new_once(server: TestServer) raises:
    var rig = _rig(server, "race_deny")
    var id = rig.posted("m-1")
    _ = approve(rig.a, id, id, decision("web-1", False), NOW)
    var host = HostId.parse("web-1")
    var hook = rig.hook(DENY, id, "web-1")
    rig.inter.push(hook^)
    var mine = deny(rig.a, host)
    assert_equal(rig.answer[].ran, 1)
    assert_true(rig.answer[].ok, rig.answer[].text)
    assert_true(rig.answer[].flag != mine, "one sees the row new")
    assert_true(rig.a.is_denied(host))
    rig.stop()


def _kept(mut rig: Rig, host: HostId) raises:
    """The host is in the group it was moved to and runs what it said."""
    assert_equal(rig.b.membership(host).value().host_group, "db")
    assert_equal(rig.b.enrolled_host(host).value().running.value().agent_version, "1.0")


# Proves: a heartbeat's record of what a host runs, on one coordinator, and a move of the host to another group, on the other,
# both land, whichever writes first: the host is in the group it was moved to and runs what it said.
# Catches: a host row read before the move and written back whole after it, undoing the move (or the reverse: a move that
# writes over the running record).
def test_a_move_on_one_task_is_kept_by_a_heartbeat_on_the_other(server: TestServer) raises:
    var rig = _rig(server, "race_move")
    var id = rig.posted("m-1")
    _ = approve(rig.a, id, id, decision("web-1", False), NOW)
    var host = HostId.parse("web-1")
    var move = rig.hook(MOVE, id, "web-1")
    rig.inter.push(move^)
    note_running(rig.a, host, _runs(), NOW + 5)
    assert_equal(rig.answer[].ran, 1)
    assert_true(rig.answer[].ok, rig.answer[].text)
    _kept(rig, host)
    rig.stop()

    var other = _rig(server, "race_move_other")
    var second = other.posted("m-1")
    _ = approve(other.a, second, second, decision("web-1", False), NOW)
    var running = other.hook(RUN, second, "web-1")
    running.now = NOW + 5
    other.inter.push(running^)
    _ = set_membership(other.a, host, "db", Optional[String]())
    assert_equal(other.answer[].ran, 1)
    assert_true(other.answer[].ok, other.answer[].text)
    _kept(other, host)
    other.stop()


def _web_host(role: String) -> Host:
    return Host(
        schema=UInt32(1),
        host_id="web-1",
        key_hash=_filled(9, 32),
        machine_id="m-1",
        role=role.copy(),
        services=List[String](),
        duplicate=False,
        first_heartbeat_unix=Optional[UInt64](),
        first_serving_unix=Optional[UInt64](),
        running=None,
        host_group="",
        moving_from=Optional[String](),
        facts_generation=Optional[UInt64](),
    )


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


comptime RACED = "database:enrollment_hosts/web-1 was changed by another writer since it was read: nothing is written"


def _absent_commit(records: Pg, host: HostId) raises -> String:
    """The text of the refusal of a write of `host` that its decision saw absent, empty when it is made."""
    var seen = List[Seen]()
    seen.append(Seen.absent(RecordKey.host_key(host)))
    var writes = List[Record]()
    writes.append(Record.of_host(host, _web_host("mine")))
    try:
        records.commit(seen, writes)
    except e:
        return String(e)
    return String()


# Proves: a write of a record its decision saw absent is refused as raced, by the record's name, and writes nothing, when the
# other coordinator wrote the record in between: the whole of the record is compared, an absent record included.
# Catches: a record seen absent written over one another coordinator wrote in between (two keys approved for one new host id).
def test_a_record_seen_absent_and_written_meanwhile_is_refused_not_overwritten_without_a_lock_wait(
    server: TestServer,
) raises:
    var tasks = _two_tasks(server, "race_absent")
    var mine = Pg.over(tasks[0])
    var theirs = Pg.over(tasks[1])
    var host = HostId.parse("web-1")
    var writes = List[Record]()
    writes.append(Record.of_host(host, _web_host("other")))
    theirs.commit(List[Seen](), writes)
    assert_equal(_absent_commit(mine, host), RACED)
    assert_equal(mine.host(host).value().role, "other")
    tasks[0].stop()
    tasks[1].stop()


struct _Cell(Movable):
    """What the two threads of the lock test share."""

    var records: Pg
    var other: Session
    var monitor: Session
    var host: HostId
    var lock: String
    var waiting: String
    var answer: String
    var failure: String

    def __init__(
        out self,
        var records: Pg,
        var other: Session,
        var monitor: Session,
        var host: HostId,
        lock: String,
        waiting: String,
    ):
        self.records = records^
        self.other = other^
        self.monitor = monitor^
        self.host = host^
        self.lock = lock.copy()
        self.waiting = waiting.copy()
        self.answer = String()
        self.failure = String()


struct _Behind(ForkJoinBody):
    """Thread 0 writes a record its decision saw absent and waits for the record's lock; thread 1 sees the write wait,
    writes the record in a transaction of its own and releases the lock."""

    var cell: ArcPointer[_Cell]

    def __init__(out self, var cell: ArcPointer[_Cell]):
        self.cell = cell^

    def run(self, tid: Int) raises:
        if tid == 0:
            self.cell[].answer = _absent_commit(self.cell[].records, self.cell[].host)
            return
        var seen = False
        for _ in range(_TRIES):
            var count = text_at(self.cell[].monitor.query_one(self.cell[].waiting, List[PgValue]()), 0, 0)
            if count == "1":
                seen = True
                break
        if not seen:
            self.cell[].failure = "the write never waited for the record's lock"
        self.cell[].other.batch("BEGIN")
        self.cell[].other.batch(
            "INSERT INTO hostkeeper.enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate) VALUES"
            " ('web-1', '\\x"
            + _filled_hex("07", 32)
            + "', 'm-2', 'other', '{}', false)"
        )
        self.cell[].other.batch("COMMIT")
        self.cell[].other.batch("SELECT pg_advisory_unlock(" + self.cell[].lock + ")")


# Proves: a write of a record its decision saw absent waits for another session that holds that record's lock (as another
# coordinator's write does), and when that session wrote the record meanwhile, the write is refused as raced by the record's
# name and writes nothing: a row that is not there yet is locked too.
# Catches: a record seen absent written over one another coordinator wrote in between (two keys approved for one new host id),
# which a row lock alone does not stop.
def test_a_record_seen_absent_and_written_meanwhile_is_refused_not_overwritten(server: TestServer) raises:
    var db = String("race_lock")
    _clone(server, db)
    # Waits far longer than the test takes, so the write's wait ends by the release alone.
    var patient = Timeouts(connect=5000, statement=600_000, lock=300_000, tcp=5000)
    var started = open_store_with(_dsn(server, db), patient, _options(), "records", AT, SettableClock(SPENT_NOW))
    var store = started.store.copy()
    var records = Pg.over(store)
    var host = HostId.parse("web-1")
    var place = records.place(RecordKey.host_key(host))
    assert_equal(place, "database:enrollment_hosts/web-1")
    var lock = String(Int(RECORD_LOCK_CLASS)) + ", hashtext('" + place + "')"
    var waiting = (
        "SELECT count(*)::text FROM pg_locks WHERE locktype = 'advisory' AND NOT granted AND classid = "
        + String(Int(RECORD_LOCK_CLASS))
        + " AND objsubid = 2 AND database = (SELECT oid FROM pg_database WHERE datname = current_database())"
    )
    var dial = Dial.of(_dsn(server, db), TIMEOUTS)
    var other = dial.connect(StatementCount(), False)
    other.batch("SELECT pg_advisory_lock(" + lock + ")")
    var monitor = dial.connect(StatementCount(), False)
    var cell = ArcPointer[_Cell](_Cell(records.copy(), other^, monitor^, host.copy(), lock, waiting))
    var body = _Behind(cell.copy())
    fork_join(body, 2)
    assert_equal(cell[].failure, "")
    assert_equal(cell[].answer, RACED)
    assert_equal(records.host(host).value().role, "other")
    store.stop()


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_one_request_is_approved_once(server)
    test_denied_host_is_refused_by_the_other_task(server)
    test_one_certificate_is_issued_per_round_by_two_tasks(server)
    test_expiry_on_two_tasks_expires_each_request_once(server)
    test_an_approval_and_a_rejection_on_two_tasks_decide_once(server)
    test_two_tasks_denying_one_host_see_it_new_once(server)
    test_a_move_on_one_task_is_kept_by_a_heartbeat_on_the_other(server)
    test_a_record_seen_absent_and_written_meanwhile_is_refused_not_overwritten_without_a_lock_wait(server)
    test_a_record_seen_absent_and_written_meanwhile_is_refused_not_overwritten(server)
    server.stop()
