# =============================================================================
# test_pg_records_errors.mojo -- the enrollment records' refusals on Postgres: what they will not write, and what they say
# when the database cannot be read.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/tests/records_errors.rs (`a_record_the_database_cannot_hold_is_
# refused_whole`, `a_request_without_an_approval_is_read_back_without_one`, `records_that_cannot_read_the_database_say_so_and_
# read_what_a_lost_commit_wrote`).
#
# Differences from the Rust tests:
# - The reads of the last test are one function (`_read`) that takes the kind of read, where Rust holds the five reads as
#   closures in an array.
# - The ending of every session of the database is polled until none is left (a count of looks, no pause), where Rust ends
#   them with `TestDatabase::end_sessions`.
# - The writing session's loss is repaired by `Postgres.revive`, which returns when the sessions are made again; Rust follows
#   it with `settle`, which Mojo has no need of.
# - The fault of the lost answer is set on the writer of the pool by a job (the store of the test has a pool of one writing
#   session), as test_pg_lost.mojo does.
#
# Every Rust test of records_errors.rs is ported.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_oidc.testing import SettableClock
from hostkeeper_testdb import PASSWORD, TestServer, USER

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, Seen
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment_store.store import (
    Approval,
    Deny,
    DenyState,
    Host,
    MacNonce,
    Request,
    RequestState,
)

from hostkeeper_coordinator_store.dsn import Dsn, TIMEOUTS
from hostkeeper_coordinator_store.fleet_rows import Timing
from hostkeeper_coordinator_store.migrate import Retry, apply, checked, shipped
from hostkeeper_coordinator_store.on_writer import STOPPED_TEXT
from hostkeeper_coordinator_store.pg_records import PgRecords
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres, open_store_with
from hostkeeper_coordinator_store.postgres_open import Options
from hostkeeper_coordinator_store.session import Dial, MigrateSession, StatementCount
from hostkeeper_coordinator_store.writer import Writer
from hostkeeper_coordinator_store.writer_types import Fault

comptime _TRIES = 200000
comptime SPENT_NOW: UInt64 = 150
comptime AT: UInt64 = 1_900_000_000
comptime Pg = PgRecords[SettableClock]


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


def _options(pool: Int) -> Options:
    return Options(
        pool, Retry(defaults=True), 3_600_000, "test-release", "heartbeat=127.0.0.1:8443", 30_000, Timing.of(30, 30)
    )


def _template(server: TestServer) raises:
    """The database `tpl` with every migration applied, which each test copies."""
    server.create_database("tpl")
    var session = Dial.of(_dsn(server, "tpl"), TIMEOUTS).connect(StatementCount(), False)
    var runner = MigrateSession(session^)
    _ = apply(runner, checked(shipped()))


def _store(server: TestServer, db: String, pool: Int = 4) raises -> Postgres[SettableClock]:
    """A copy of the template named `db`, with the store's schema first on its search path, and the store opened on it."""
    server.execute("postgres", 'CREATE DATABASE "' + db + '" TEMPLATE "tpl"')
    server.execute("postgres", 'ALTER DATABASE "' + db + '" SET search_path TO hostkeeper')
    var started = open_store_with(_dsn(server, db), TIMEOUTS, _options(pool), "records", AT, SettableClock(SPENT_NOW))
    return started.store.copy()


def _end_sessions(server: TestServer, db: String) raises:
    """Ends every session on `db` but this one, and looks until none is left (no pause between the looks)."""
    server.execute(
        "postgres",
        "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '"
        + db
        + "' AND pid <> pg_backend_pid()",
    )
    for _ in range(_TRIES):
        var left = server.column(
            "postgres",
            "SELECT count(*)::text FROM pg_stat_activity WHERE datname = '" + db + "' AND pid <> pg_backend_pid()",
        )[0]
        if left == "0":
            return
    raise Error("the sessions of " + db + " did not end")


struct _SetFault(WriterJob):
    var fault: Fault

    def __init__(out self, fault: Fault):
        self.fault = fault

    def run(mut self, mut writer: Writer):
        writer.fault.set(self.fault)


def _fault(store: Postgres[SettableClock], fault: Fault) raises:
    var job = _SetFault(fault)
    var core = store.core()
    assert_true(core[].pool.call(job))


def _filled(byte: UInt8, count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(count):
        out.append(byte)
    return out^


def _host_id(text: String) raises -> HostId:
    return HostId.parse(text)


def _host(id: String) -> Host:
    """A host row with only what the row must have: the id, a key hash, a machine id and a role."""
    return Host(
        schema=UInt32(1),
        host_id=id.copy(),
        key_hash=_filled(7, 32),
        machine_id="m",
        role="storage",
        services=List[String](),
        duplicate=False,
        first_heartbeat_unix=Optional[UInt64](),
        first_serving_unix=Optional[UInt64](),
        running=None,
        host_group="",
        moving_from=Optional[String](),
        facts_generation=Optional[UInt64](),
    )


def _request(id: UInt8) -> Request:
    return Request(
        schema=UInt32(1),
        request_id=_filled(id, 32),
        csr_der=List[UInt8](),
        claims=None,
        image="",
        posted_unix=UInt64(0),
        renewal_of="",
        state=RequestState(RequestState.REQUEST_STATE_PENDING),
        approved=None,
        spki_der=List[UInt8](),
        round=UInt32(0),
        serial=UInt64(0),
        mac_nonce_presented=False,
        expired_unix=UInt64(0),
        expired_after_secs=UInt64(0),
    )


def _approval(host_id: String, approved_unix: UInt64) -> Approval:
    return Approval(
        host_id=host_id.copy(),
        role="storage",
        services=List[String](),
        replace=False,
        approver="",
        approved_unix=approved_unix,
        reason="",
        mac_nonce_sha256=List[UInt8](),
        host_group="",
    )


def _nonce(issued_unix: UInt64) -> MacNonce:
    return MacNonce(
        schema=UInt32(1),
        nonce_sha256=_filled(3, 32),
        serial="",
        issued_unix=issued_unix,
        consumed_by=List[UInt8](),
        request_id=List[UInt8](),
    )


def _refused(records: Pg, var writes: List[Record]) raises -> String:
    """The text of the refusal of a commit of `writes` that sees nothing; fails when the commit is made."""
    try:
        records.commit(List[Seen](), writes)
    except e:
        return String(e)
    raise Error("the commit was not refused")


def _pair(first: Record, second: Record) -> List[Record]:
    var out = List[Record]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def _one_record(record: Record) -> List[Record]:
    var out = List[Record]()
    out.append(record.copy())
    return out^


# Proves: a record with a counter above what the database keeps, or a state that does not fit its column, is refused at the
# write with the text that names the table and the counter, and nothing of the commit is written.
# Catches: a counter written wrapped, and a half commit of the records before the refused one.
def test_a_record_the_database_cannot_hold_is_refused_whole(server: TestServer) raises:
    var store = _store(server, "rec_err_whole")
    var records = Pg.over(store)
    var over = String("is above the largest counter the database keeps")
    var first = _host_id("h0")
    var max = UInt64(18446744073709551615)

    var tables = List[String]()
    var cases = List[Record]()

    tables.append("enrollment_requests")
    var expired = _request(1)
    expired.expired_unix = max
    cases.append(Record.of_request(expired^))

    tables.append("enrollment_requests")
    var approved = _request(1)
    approved.approved = Optional[Approval](_approval("", max))
    cases.append(Record.of_request(approved^))

    tables.append("enrollment_hosts")
    var heard = _host("h1")
    heard.first_heartbeat_unix = Optional[UInt64](max)
    cases.append(Record.of_host(_host_id("h1"), heard^))

    tables.append("enrollment_hosts")
    var served = _host("h1")
    served.first_serving_unix = Optional[UInt64](max)
    cases.append(Record.of_host(_host_id("h1"), served^))

    tables.append("mac_nonces")
    cases.append(Record.of_mac_nonce(MacNonceHash.from_bytes(_filled(3, 32)).value(), _nonce(max)))

    for i in range(len(cases)):
        var text = _refused(records, _pair(Record.of_host(first, _host("h0")), cases[i]))
        assert_equal(
            text,
            "database:" + tables[i] + " is not a store file this release reads: " + String(max) + " " + over,
            tables[i],
        )
    assert_false(Bool(records.host(first)), "the host before the refused record was not written")

    var beyond = _request(2)
    beyond.state = RequestState(2147483647)
    var state = _refused(records, _one_record(Record.of_request(beyond^)))
    assert_true(state.startswith("database:enrollment_requests"), state)

    var under = Deny(schema=UInt32(1), host_id="h1", state=DenyState(-40000), cleared_by=List[UInt8]())
    var deny = _refused(records, _one_record(Record.of_deny(_host_id("h1"), under^)))
    assert_true(deny.startswith("database:enrollment_deny"), deny)
    store.stop()


# Proves: a request that is not approved is kept and read back without an approval, one that is is read back with it, and the
# records show nothing of themselves in their text.
# Catches: an approval invented for a request that has none.
def test_a_request_without_an_approval_is_read_back_without_one(server: TestServer) raises:
    var store = _store(server, "rec_err_approval")
    var records = Pg.over(store)
    assert_equal(String(records), "PgRecords")
    var approved = _request(2)
    approved.approved = Optional[Approval](_approval("h1", 5))
    records.commit(List[Seen](), _pair(Record.of_request(_request(1)), Record.of_request(approved^)))
    var first = records.request(KeyHash.from_bytes(_filled(1, 32)).value()).value().copy()
    var second = records.request(KeyHash.from_bytes(_filled(2, 32)).value()).value().copy()
    assert_false(Bool(first.approved))
    assert_true(Bool(second.approved))
    assert_equal(second.approved.value().host_id, "h1")
    assert_equal(second.approved.value().approved_unix, UInt64(5))
    store.stop()


def _read(records: Pg, which: Int, key: KeyHash, host: HostId) raises -> String:
    """The text of the refusal of one read of the records (0 a request, 1 the requests, 2 a host, 3 the host ids, 4 a deny
    row), empty when it is answered."""
    try:
        if which == 0:
            _ = records.request(key)
        elif which == 1:
            _ = records.requests()
        elif which == 2:
            _ = records.host(host)
        elif which == 3:
            _ = records.host_ids()
        else:
            _ = records.deny(host)
    except e:
        return String(e)
    return String()


# Proves: when the database cannot be read, a read of one record of each kind and the lists of requests and hosts each say so
# with the table in the place of the error, and the next read makes the reader again; and a host that a commit of unknown
# outcome wrote is read as the table holds it, with no copy in memory to be reloaded.
# Catches: a read answered from memory a lost commit may have left behind the table, or a failed read whose error names no
# table.
def test_records_that_cannot_read_the_database_say_so_and_read_what_a_lost_commit_wrote(server: TestServer) raises:
    var db = String("rec_err_lost")
    var store = _store(server, db, 1)
    var records = Pg.over(store)
    var h1 = _host_id("h1")
    records.commit(List[Seen](), _one_record(Record.of_host(h1, _host("h1"))))

    var key = KeyHash.from_bytes(_filled(1, 32)).value().copy()
    # The reading session is made at the first read.
    _ = records.request(key)
    var places = List[String]()
    places.append("enrollment_requests/")
    places.append("enrollment_requests: ")
    places.append("enrollment_hosts/h1")
    places.append("enrollment_hosts: ")
    places.append("enrollment_deny/h1")
    for which in range(len(places)):
        _end_sessions(server, db)
        var refused = _read(records, which, key, h1)
        assert_true(refused.startswith("cannot use database:" + places[which]), refused)
        assert_equal(_read(records, which, key, h1), "", "the reader is made again: " + places[which])

    # The writing session was ended too; the first write finds it out, and a revival makes it again.
    var gone = _refused(records, _one_record(Record.of_host(_host_id("h0"), _host("h0"))))
    assert_true(gone.byte_length() > 0)
    store.revive()
    _fault(store, Fault.LOSE_AFTER_COMMIT)
    var lost = _refused(records, _one_record(Record.of_host(_host_id("h2"), _host("h2"))))
    assert_true(lost.byte_length() > 0, "the answer is lost")
    var read = records.host(_host_id("h2"))
    assert_true(Bool(read), "the host the lost commit wrote is read as the table holds it")
    assert_equal(read.value().host_id, "h2")
    var ids = records.host_ids()
    assert_equal(len(ids), 2)
    assert_equal(ids[0].as_str(), "h1")
    assert_equal(ids[1].as_str(), "h2")
    store.stop()


def _commit_refused_seeing(records: Pg, key: RecordKey) raises -> String:
    """The text of the refusal of a commit that writes nothing and saw the record of `key` absent."""
    var seen = List[Seen]()
    seen.append(Seen.absent(key))
    try:
        records.commit(seen, List[Record]())
    except e:
        return String(e)
    raise Error("the commit was not refused")


# Proves: a commit that saw a host or a deny row under an id that is no host id, or a Mac nonce under a key that is not 32
# bytes, is refused as an unkeyed record of that kind and writes nothing; and marking a host whose own text is no host id is
# refused the same way.
# Catches: a key that is looked up in the table as it is, or a seen record of an unparsable key read as absent and written over.
def test_a_record_seen_under_a_key_that_does_not_parse_is_refused_as_unkeyed(server: TestServer) raises:
    var store = _store(server, "rec_err_unkeyed")
    var records = Pg.over(store)
    var host = _commit_refused_seeing(records, RecordKey(RecordKey.HOST, List[UInt8](), "BAD ID"))
    assert_equal(host, "a host record whose key does not parse is not kept")
    var deny = _commit_refused_seeing(records, RecordKey(RecordKey.DENY, List[UInt8](), "BAD ID"))
    assert_equal(deny, "a host record whose key does not parse is not kept")
    var nonce = _commit_refused_seeing(records, RecordKey(RecordKey.MAC_NONCE, _filled(3, 31), String()))
    assert_equal(nonce, "a mac nonce record whose key does not parse is not kept")

    var marked = String()
    try:
        records.set_first_heartbeat(_host("BAD ID"), 5)
    except e:
        marked = String(e)
    assert_equal(marked, "a host record whose key does not parse is not kept")
    store.stop()


# Proves: a request row whose id is not 32 bytes makes the list of requests refuse as an unkeyed request, and a host row
# whose id is no host id makes the list of host ids refuse as an unkeyed host.
# Catches: a list that hands out a request or a host no key can name.
def test_a_row_whose_key_does_not_parse_is_refused_by_the_lists(server: TestServer) raises:
    var db = String("rec_err_rows")
    var store = _store(server, db)
    var records = Pg.over(store)
    server.execute(
        db,
        "SET search_path TO hostkeeper; "
        "INSERT INTO enrollment_requests (request_id, state, posted_unix, round, image, csr_der, spki_der, "
        "mac_nonce_presented, machine_id, dmi_serial, dmi_product_uuid, addresses, mac_serial, mac_platform_uuid, bmc_mac) "
        "VALUES (decode('01', 'hex'), 1, 0, 0, '', ''::bytea, ''::bytea, false, '', '', '', '{}', '', '', '')",
    )
    var requests = String()
    try:
        _ = records.requests()
    except e:
        requests = String(e)
    assert_equal(requests, "a request record whose key does not parse is not kept")

    server.execute(
        db,
        "SET search_path TO hostkeeper; "
        "INSERT INTO enrollment_hosts (host_id, key_hash, machine_id, role, services, duplicate) "
        "VALUES ('BAD ID', ''::bytea, 'm', 'storage', '{}', false)",
    )
    var hosts = String()
    try:
        _ = records.host_ids()
    except e:
        hosts = String(e)
    assert_equal(hosts, "a host record whose key does not parse is not kept")
    store.stop()


# Proves: an approval whose optional columns are NULL is read with the empty text, the empty services and the counter 0 in
# their place, and not refused.
# Catches: a NULL approval column read as a type error, or an approval dropped because one of its columns is NULL.
def test_an_approval_with_null_columns_is_read_with_their_defaults(server: TestServer) raises:
    var db = String("rec_err_nulls")
    var store = _store(server, db)
    var records = Pg.over(store)
    server.execute(
        db,
        "SET search_path TO hostkeeper; "
        "INSERT INTO enrollment_requests (request_id, state, posted_unix, round, image, csr_der, spki_der, "
        "mac_nonce_presented, machine_id, dmi_serial, dmi_product_uuid, addresses, mac_serial, mac_platform_uuid, bmc_mac, "
        "approved_host_id) "
        "VALUES (decode(repeat('01', 32), 'hex'), 1, 0, 0, '', ''::bytea, ''::bytea, false, '', '', '', '{}', '', '', '', "
        "'h1')",
    )
    var read = records.request(KeyHash.from_bytes(_filled(1, 32)).value()).value().copy()
    assert_true(Bool(read.approved))
    var approval = read.approved.value().copy()
    assert_equal(approval.host_id, "h1")
    assert_equal(approval.role, "")
    assert_equal(len(approval.services), 0)
    assert_false(approval.replace)
    assert_equal(approval.approver, "")
    assert_equal(approval.approved_unix, UInt64(0))
    assert_equal(approval.reason, "")
    assert_equal(len(approval.mac_nonce_sha256), 0)
    store.stop()


# Proves: when the database stops accepting sessions and the reading session is ended, a read says the session cannot be
# made, with the table in the place of the error, and reads again once sessions are accepted; and a commit on a stopped
# store is refused with the text of the stop at the place of its first record.
# Catches: a read that answers from a session it no longer has, and a write on a stopped store that waits for a session.
def test_records_say_when_no_session_can_be_made(server: TestServer) raises:
    var db = String("rec_err_nosession")
    var store = _store(server, db, 1)
    var records = Pg.over(store)
    var h1 = _host_id("h1")
    records.commit(List[Seen](), _one_record(Record.of_host(h1, _host("h1"))))
    _ = records.host(h1)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" ALLOW_CONNECTIONS false')
    _end_sessions(server, db)
    var refused = String()
    for _ in range(2):
        refused = String()
        try:
            _ = records.host(h1)
        except e:
            refused = String(e)
        assert_true(refused.startswith("cannot use database:enrollment_hosts/h1: "), refused)
    server.execute("postgres", 'ALTER DATABASE "' + db + '" ALLOW_CONNECTIONS true')
    assert_equal(records.host(h1).value().host_id, "h1")
    store.stop()

    var stopped = _refused(records, _one_record(Record.of_host(_host_id("h0"), _host("h0"))))
    assert_equal(stopped, "cannot use database:enrollment_hosts/h0: " + String(STOPPED_TEXT))


def main() raises:
    var server = TestServer.start()
    _template(server)
    test_a_record_the_database_cannot_hold_is_refused_whole(server)
    test_a_request_without_an_approval_is_read_back_without_one(server)
    test_records_that_cannot_read_the_database_say_so_and_read_what_a_lost_commit_wrote(server)
    test_a_record_seen_under_a_key_that_does_not_parse_is_refused_as_unkeyed(server)
    test_a_row_whose_key_does_not_parse_is_refused_by_the_lists(server)
    test_an_approval_with_null_columns_is_read_with_their_defaults(server)
    test_records_say_when_no_session_can_be_made(server)
    server.stop()
