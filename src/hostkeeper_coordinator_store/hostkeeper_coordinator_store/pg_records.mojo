# =============================================================================
# pg_records.mojo -- the enrollment store's records in the database: `PgRecords`, the `Records` port over the Postgres store.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/records.rs (section 3.6): one table per kind of record, one
# column per field of its message, so an export writes the same messages back (the rows and statements are `pg_records_rows.mojo`).
#
# Every read goes to the read-only session, fresh: a host's row and its deny row too, so a deny or an approval another
# coordinator committed is seen at the next read, with no copy kept in memory (docs/design/coordinator-multi-instance.md,
# section 6 and decision 4 of section 19).
#
# Every write is one transaction of a writing session, and takes no lock in the process (`RecordsLock(exclusive=False)`):
# several coordinators decide side by side on one database. A write carries what its decision read (`Seen`), and in its
# transaction, before it writes anything:
#
# 1. takes a transaction-scoped advisory lock (`RECORD_LOCK_CLASS`) on every record it saw or writes, in the order of their
#    keys, so two writes of one record, or a write and a decision that read the record, run one after the other, and a
#    record that is not there yet is locked too (a row lock cannot hold a row that does not exist);
# 2. reads every record it saw again, `FOR UPDATE`, and compares it with what was seen: when one differs (another writer
#    committed it in between) it writes nothing and is refused `Raced`, after the transaction commits;
# 3. writes its records.
#
# Every writer of these tables takes the lock of each record it writes, so the read of step 2 is what the next write of that
# record will overwrite: the decision and its write are one step for every other writer.
#
# Differences from the Rust code:
# - `PgRecords` is generic over the clock of the `Postgres` store it is made over (`PgRecords[C].over(store)`), as the store
#   is; it holds the store's shared state (`ArcPointer[Core]`), where Rust holds a clone of the store.
# - A write is a struct that keeps its answer in its fields (`_Body`, a `TxWork`, run by `_WriteJob` on a writer of the
#   pool), and a read a struct that keeps its rows (`_Fetch`, a `ReadJob`): the rows are turned into messages after the
#   session is given back.
# - The keys and the seen records are sorted by an insertion sort on `RecordKey.__lt__` (the order of Rust's derived `Ord`).
# - `read_all` and `writes` (an export and the seeding of a test database) are not ported: the Mojo coordinator has no export
#   (Decision D5).
# - The `Records` methods that mark a host take the host as the store loaded it and the new value, as the Rust trait does
#   (`set_first_heartbeat(host, at)`, `set_first_serving(host, at)`, `set_running(host, running)`, `set_duplicate(host)`).
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue
from hostkeeper_oidc.spent import Clock

from hostkeeper_enrollment.names import HostId, KeyHash
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, RecordsLock, Seen
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment_store.store import Deny, Host, Issued, MacNonce, Request, Running

from hostkeeper_coordinator_store.on_writer import on_writer
from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.pg_records_rows import (
    DENY_READ,
    HOST_FROM,
    HOST_READ,
    ISSUED_READ,
    NONCE_READ,
    REQUEST_READ,
    at,
    bytes_param,
    deny_of,
    failed,
    host_of,
    issued_of,
    nonce_of,
    now_held,
    place_of,
    request_of,
    statements,
    unsigned,
    upsert,
)
from hostkeeper_coordinator_store.pool import WriterJob
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.rows import Stmt
from hostkeeper_coordinator_store.session import Session, int8_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork, Writer as StoreWriter
from hostkeeper_coordinator_store.writer_types import Halt, WriteFail


comptime RECORD_LOCK_CLASS: Int32 = 0x686B6572
"""The class of the transaction-scoped advisory locks a write takes on the records it saw or writes
(`pg_advisory_xact_lock(class, hashtext(place))`): a class of its own, so no record's lock is the coordinator's store lock or
its migrations'."""

comptime _LOCK_SQL: StaticString = (
    "SELECT pg_advisory_xact_lock($1, hashtext(place)) FROM unnest($2::text[]) WITH ORDINALITY AS keys (place, n) ORDER BY n"
)


# =============================================================================
# The jobs.
# =============================================================================


struct _Fetch(ReadJob):
    """One query on the reading session: its rows, or why it failed."""

    var sql: String
    var params: List[PgValue]
    var rows: Optional[PgRows]
    var fail: Optional[String]

    def __init__(out self, var sql: String, var params: List[PgValue]):
        self.sql = sql^
        self.params = params^
        self.rows = Optional[PgRows]()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        try:
            self.rows = Optional[PgRows](session.query(self.sql, self.params))
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        return True


struct _Body(TxWork):
    """A write: the locks, the check of what was seen, the statements, and for a serial the counter."""

    var locks: List[String]
    var seen: List[Seen]
    var places: List[String]
    var statements: List[Stmt]
    var take: Bool
    var reserved: Optional[Stmt]
    var reserved_id: List[UInt8]
    var raced: Optional[String]
    """The place of the first record seen otherwise than it is: nothing is written."""
    var corrupt: Optional[EnrollStoreError]
    """A running record that does not decode: nothing is written."""
    var taken: Int64

    def __init__(
        out self,
        var locks: List[String],
        var seen: List[Seen],
        var places: List[String],
        var statements: List[Stmt],
        take: Bool,
        var reserved: Optional[Stmt],
        var reserved_id: List[UInt8],
    ):
        self.locks = locks^
        self.seen = seen^
        self.places = places^
        self.statements = statements^
        self.take = take
        self.reserved = reserved^
        self.reserved_id = reserved_id^
        self.raced = Optional[String]()
        self.corrupt = Optional[EnrollStoreError]()
        self.taken = 0

    def run(mut self, mut tx: Tx) raises Halt:
        # One statement takes them all, in the order of the keys. Two keys whose places hash alike share a lock: that only
        # serializes them, and the server breaks the deadlock such a pair could make by refusing one write.
        var lock = List[PgValue]()
        lock.append(PgValue.int4(RECORD_LOCK_CLASS))
        lock.append(PgValue.text_array(self.locks))
        _ = tx.execute(String(_LOCK_SQL), lock^)
        for i in range(len(self.seen)):
            var corrupt = Optional[EnrollStoreError]()
            var held = now_held(tx, self.seen[i], corrupt)
            if corrupt:
                self.corrupt = corrupt^
                return
            if not self.seen[i].holds(held):
                self.raced = Optional[String](self.places[i].copy())
                return
        for i in range(len(self.statements)):
            _ = tx.execute(self.statements[i].sql, self.statements[i].params.copy())
        if self.take:
            var rows = tx.query_one("UPDATE enrollment_serial SET next = next + 1 RETURNING next - 1", List[PgValue]())
            try:
                self.taken = int8_at(rows, 0, 0)
            except fail:
                raise Halt.pg(fail)
            if self.reserved:
                var write = self.reserved.take()
                _ = tx.execute(write.sql, write.params.copy())
                var params = List[PgValue]()
                params.append(PgValue.int8(self.taken))
                params.append(bytes_param(self.reserved_id))
                _ = tx.execute("UPDATE enrollment_requests SET serial = $1 WHERE request_id = $2", params^)


struct _Done(Movable):
    """What a write found: the place of a record seen otherwise, a running record that does not decode, the serial taken."""

    var raced: Optional[String]
    var corrupt: Optional[EnrollStoreError]
    var taken: Int64

    def __init__(out self, var raced: Optional[String], var corrupt: Optional[EnrollStoreError], taken: Int64):
        self.raced = raced^
        self.corrupt = corrupt^
        self.taken = taken


struct _WriteJob(WriterJob):
    var body: _Body
    var fail: Optional[WriteFail]

    def __init__(out self, var body: _Body):
        self.body = body^
        self.fail = Optional[WriteFail]()

    def run(mut self, mut writer: StoreWriter):
        try:
            writer.transact(Optional[UInt64](), self.body)
        except e:
            self.fail = Optional[WriteFail](e^)


# =============================================================================
# Sorting.
# =============================================================================


def _sorted_keys(var keys: List[RecordKey]) -> List[RecordKey]:
    """The keys in order, each once."""
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            keys.swap_elements(j, j - 1)
            j -= 1
    var out = List[RecordKey]()
    for i in range(len(keys)):
        if len(out) == 0 or not (out[len(out) - 1] == keys[i]):
            out.append(keys[i].copy())
    return out^


def _sorted_seen(seen: List[Seen]) -> List[Seen]:
    """The records seen in the order of their keys (equal keys keep their order)."""
    var order = List[Int]()
    for i in range(len(seen)):
        order.append(i)
    for i in range(1, len(order)):
        var j = i
        while j > 0 and seen[order[j]].key < seen[order[j - 1]].key:
            order.swap_elements(j, j - 1)
            j -= 1
    var out = List[Seen]()
    for i in range(len(order)):
        out.append(seen[order[i]].copy())
    return out^


# =============================================================================
# The records.
# =============================================================================


struct PgRecords[C: Clock & Copyable](Records, Copyable, Movable, Writable):
    """The enrollment store's records in the database."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over(store: Postgres[Self.C]) -> Self:
        """The records of `store`: they share its sessions."""
        return Self(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgRecords")

    # ---- reads -----------------------------------------------------------------------------------------------------

    def _fetch(self, place: String, sql: String, var params: List[PgValue]) raises EnrollStoreError -> PgRows:
        """The rows of `sql` on the read-only session; a failure is refused as `Io` at `place`."""
        var job = _Fetch(sql.copy(), params^)
        var unread = read_on(self.core, job)
        if unread:
            raise failed(place, unread.value())
        if job.fail:
            raise failed(place, job.fail.value())
        return job.rows.take()

    def lock(self) raises EnrollStoreError -> RecordsLock:
        return RecordsLock(exclusive=False)

    def place(self, key: RecordKey) -> String:
        return place_of(key)

    def request(self, id: KeyHash) raises EnrollStoreError -> Optional[Request]:
        var place = self.place(RecordKey.request(id))
        var params = List[PgValue]()
        params.append(bytes_param(id.as_bytes()))
        var rows = self._fetch(
            place, String("SELECT ") + String(REQUEST_READ) + " FROM enrollment_requests WHERE request_id = $1", params^
        )
        if rows.__len__() == 0:
            return Optional[Request]()
        try:
            return Optional[Request](request_of(rows, 0))
        except fail:
            raise failed(place, String(fail))

    def requests(self) raises EnrollStoreError -> List[Request]:
        var place = at("enrollment_requests")
        var rows = self._fetch(
            place,
            String("SELECT ") + String(REQUEST_READ) + " FROM enrollment_requests ORDER BY request_id",
            List[PgValue](),
        )
        var out = List[Request]()
        try:
            for i in range(rows.__len__()):
                out.append(request_of(rows, i))
        except fail:
            raise failed(place, String(fail))
        for i in range(len(out)):
            if not KeyHash.from_bytes(Span(out[i].request_id)):
                raise EnrollStoreError.unkeyed(String("request"))
        return out^

    def issued(self, id: KeyHash) raises EnrollStoreError -> Optional[Issued]:
        var place = self.place(RecordKey.issued(id))
        var params = List[PgValue]()
        params.append(bytes_param(id.as_bytes()))
        var rows = self._fetch(
            place, String("SELECT ") + String(ISSUED_READ) + " FROM enrollment_issued WHERE request_id = $1", params^
        )
        if rows.__len__() == 0:
            return Optional[Issued]()
        try:
            return Optional[Issued](issued_of(rows, 0))
        except fail:
            raise failed(place, String(fail))

    def host(self, host: HostId) raises EnrollStoreError -> Optional[Host]:
        var place = self.place(RecordKey.host_key(host))
        var params = List[PgValue]()
        params.append(PgValue.text(host.as_str()))
        var rows = self._fetch(
            place,
            String("SELECT ") + String(HOST_READ) + " FROM " + String(HOST_FROM) + " WHERE host_id = $1",
            params^,
        )
        if rows.__len__() == 0:
            return Optional[Host]()
        var corrupt = Optional[EnrollStoreError]()
        var read: Host
        try:
            read = host_of(rows, 0, corrupt)
        except fail:
            raise failed(place, String(fail))
        if corrupt:
            raise corrupt.take()
        return Optional[Host](read^)

    def host_ids(self) raises EnrollStoreError -> List[HostId]:
        # A host id's order is its bytes', as the files list them, whatever the collation.
        var place = at("enrollment_hosts")
        var rows = self._fetch(
            place, String('SELECT host_id FROM enrollment_hosts ORDER BY host_id COLLATE "C"'), List[PgValue]()
        )
        var texts = List[String]()
        try:
            for i in range(rows.__len__()):
                texts.append(rows.row(i).get_text(0))
        except:
            raise failed(place, String("the database answered a cell that is not a text"))
        var out = List[HostId]()
        for i in range(len(texts)):
            try:
                out.append(HostId.parse(texts[i]))
            except:
                raise EnrollStoreError.unkeyed(String("host"))
        return out^

    def deny(self, host: HostId) raises EnrollStoreError -> Optional[Deny]:
        var place = self.place(RecordKey.deny(host))
        var params = List[PgValue]()
        params.append(PgValue.text(host.as_str()))
        var rows = self._fetch(
            place, String("SELECT ") + String(DENY_READ) + " FROM enrollment_deny WHERE host_id = $1", params^
        )
        if rows.__len__() == 0:
            return Optional[Deny]()
        try:
            return Optional[Deny](deny_of(rows, 0))
        except fail:
            raise failed(place, String(fail))

    def mac_nonce(self, hash: MacNonceHash) raises EnrollStoreError -> Optional[MacNonce]:
        var place = self.place(RecordKey.mac_nonce(hash))
        var params = List[PgValue]()
        params.append(bytes_param(hash.as_bytes()))
        var rows = self._fetch(
            place, String("SELECT ") + String(NONCE_READ) + " FROM mac_nonces WHERE nonce_sha256 = $1", params^
        )
        if rows.__len__() == 0:
            return Optional[MacNonce]()
        try:
            return Optional[MacNonce](nonce_of(rows, 0))
        except fail:
            raise failed(place, String(fail))

    # ---- writes ----------------------------------------------------------------------------------------------------

    def _write(
        self, seen: List[Seen], records: List[Record], take: Bool, reserved: Optional[Stmt], reserved_id: List[UInt8]
    ) raises EnrollStoreError -> _Done:
        """Runs, in one transaction: the locks of every record of `seen` and `records`, in the order of their keys; the
        check that every record of `seen` is as seen; the statements of `records`; and the serial's. A record seen
        otherwise writes nothing and is answered in the body (`raced`, `corrupt`)."""
        var writes = List[Stmt]()
        var keys = List[RecordKey]()
        for i in range(len(records)):
            keys.append(records[i].key())
            var made = statements(records[i])
            for j in range(len(made)):
                writes.append(made[j].copy())
        for i in range(len(seen)):
            keys.append(seen[i].key.copy())
        var ordered = _sorted_keys(keys^)
        var locks = List[String]()
        for i in range(len(ordered)):
            locks.append(self.place(ordered[i]))
        var place = self.place(RecordKey.serial())
        if len(ordered) > 0:
            place = self.place(ordered[0])
        var sorted_seen = _sorted_seen(seen)
        var places = List[String]()
        for i in range(len(sorted_seen)):
            places.append(self.place(sorted_seen[i].key))
        var job = _WriteJob(_Body(locks^, sorted_seen^, places^, writes^, take, reserved.copy(), reserved_id.copy()))
        try:
            on_writer(self.core[].pool, self.core[].link, job)
        except fail:
            raise failed(place, fail.why)
        if job.fail:
            raise failed(place, job.fail.value().why)
        return _Done(job.body.raced.copy(), job.body.corrupt.copy(), job.body.taken)

    def _check(self, body: _Done) raises EnrollStoreError:
        """Refuses what the write found: a running record that does not decode, or a record seen otherwise."""
        if body.corrupt:
            raise body.corrupt.value().copy()
        if body.raced:
            raise EnrollStoreError.raced(body.raced.value())

    def commit(self, seen: List[Seen], records: List[Record]) raises EnrollStoreError:
        var body = self._write(seen, records, False, Optional[Stmt](), List[UInt8]())
        self._check(body)

    def take_serial(self, seen: List[Seen], reserving: Optional[Request]) raises EnrollStoreError -> UInt64:
        # The request is written whole, then given the serial taken, in the same transaction.
        var reserved = Optional[Stmt]()
        var reserved_id = List[UInt8]()
        if reserving:
            var record = Record.of_request(reserving.value().copy())
            _ = record.key()
            reserved = Optional[Stmt](upsert(record))
            reserved_id = reserving.value().request_id.copy()
        var body = self._write(seen, List[Record](), True, reserved, reserved_id)
        self._check(body)
        return unsigned(body.taken)

    def _mark(self, host: Host, var changed: Host) raises EnrollStoreError:
        """Writes `host`, which the store loaded, as `changed` makes it, when it is still as loaded."""
        var id: HostId
        try:
            id = HostId.parse(host.host_id)
        except:
            raise EnrollStoreError.unkeyed(String("host"))
        var seen = List[Seen]()
        seen.append(Seen.of(RecordKey.host_key(id), Record.of_host(id, host.copy())))
        var writes = List[Record]()
        writes.append(Record.of_host(id, changed^))
        self.commit(seen, writes)

    def set_first_heartbeat(self, host: Host, at_unix: UInt64) raises EnrollStoreError:
        var changed = host.copy()
        changed.first_heartbeat_unix = Optional[UInt64](at_unix)
        self._mark(host, changed^)

    def set_first_serving(self, host: Host, at_unix: UInt64) raises EnrollStoreError:
        var changed = host.copy()
        changed.first_serving_unix = Optional[UInt64](at_unix)
        self._mark(host, changed^)

    def set_running(self, host: Host, running: Running) raises EnrollStoreError:
        var changed = host.copy()
        changed.running = Optional[Running](running.copy())
        self._mark(host, changed^)

    def set_duplicate(self, host: Host) raises EnrollStoreError:
        var changed = host.copy()
        changed.duplicate = True
        self._mark(host, changed^)
