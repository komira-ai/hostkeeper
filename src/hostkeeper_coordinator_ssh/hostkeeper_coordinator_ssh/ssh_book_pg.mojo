# =============================================================================
# ssh_book_pg.mojo -- the book of the SSH tunnels in the database: `PgBook`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/postgres/ssh_book.rs: the tables of migration 0021, `ssh_host`, `ssh_host_key_pin`
# and `ssh_tunnel`, and the audit chain of migration 0020 that every line the book writes joins (`ssh_ledger_pg.mojo` holds the append
# the ledger and the book share).
#
# Each write is one transaction of the writing session. A write that writes an audit line takes the chain's advisory lock first, so the
# line is the one after the newest whichever coordinator instance wrote that, and the row and its line are both there or neither is.
# Every time is the server's clock. The unique index of `ssh_tunnel` on the operator and the host holds one open tunnel per operator
# per host across instances, because a tunnel's row is deleted when it closes. The statements are the Rust's, word for word.
#
# Differences from the Rust code:
# - A write is a struct that keeps its answer in its fields (a `TxWork` run by `WriteJob`), where Rust passes a closure that returns it.
# - A `bigint[]` parameter is a `text[]` the statement casts (`$1::text[]::bigint[]`): the client's parameter types have no `bigint[]`.
# - `PgBook` is made over the core of a `Postgres[C]` store (`PgBook.over(store)`).
# =============================================================================

from std.memory import ArcPointer

from db_postgres.wire.pg_types import PgRows, PgValue

from hostkeeper_coordinator_store.pg_error import ends_session
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_coordinator_store.session import Session, int8_at, text_at
from hostkeeper_coordinator_store.store_core import Core, ReadJob, read_on
from hostkeeper_coordinator_store.writer import Tx, TxWork
from hostkeeper_coordinator_store.writer_types import Halt
from hostkeeper_oidc.spent import Clock

from hostkeeper_coordinator_ssh.ssh_book import (
    ADDRESS_CHANGED,
    Book,
    BookError,
    COORDINATOR,
    Cause,
    Closing,
    HOSTKEY_CHANGED,
    HOSTKEY_PINNED,
    HostKeys,
    OpenRefused,
    Opened,
    Opening,
    PinRefused,
    Polled,
    TUNNEL_CLOSE,
    TUNNEL_OPEN,
    address_detail,
    close_detail,
    keys_detail,
    open_detail,
    same_set,
)
from hostkeeper_coordinator_ssh.ssh_ledger import LedgerError, Line
from hostkeeper_coordinator_ssh.ssh_ledger_pg import WriteJob, append, begin, clock, lock, run_write, signed, unsigned


def _text(rows: PgRows, row: Int, col: Int) raises Halt -> String:
    try:
        return text_at(rows, row, col)
    except fail:
        raise Halt.pg(fail)


def _int8(rows: PgRows, row: Int, col: Int) raises Halt -> Int64:
    try:
        return int8_at(rows, row, col)
    except fail:
        raise Halt.pg(fail)


def _texts(rows: PgRows, row: Int, col: Int) raises Halt -> List[String]:
    """The list of texts of a cell; a `NULL` is empty."""
    try:
        if rows.row(row).is_null(col):
            return List[String]()
        return rows.row(row).get_text_array(col)
    except:
        raise Halt.refuse(String("the database answered a cell that is not a list of texts"))


def _ids(ids: List[UInt64]) -> PgValue:
    """`ids` as the text array a statement casts to `bigint[]`."""
    var texts = List[String]()
    for i in range(len(ids)):
        texts.append(String(signed(ids[i])))
    return PgValue.text_array(texts)


def _close_line(now: UInt64, var by: String, var host_id: String, var detail: String) -> Line:
    return Line(now, by^, String(TUNNEL_CLOSE), Optional[String](host_id^), detail^)


def _host_param(host_id: String) -> List[PgValue]:
    var params = List[PgValue]()
    params.append(PgValue.text(host_id.copy()))
    return params^


struct _Heard(Movable, TxWork):
    var host_id: String
    var address: String
    var reported: List[String]

    def __init__(out self, host_id: String, address: String, reported: List[String]):
        self.host_id = host_id.copy()
        self.address = address.copy()
        self.reported = reported.copy()

    def run(mut self, mut tx: Tx) raises Halt:
        var before = tx.query_opt(
            "SELECT address, reported FROM ssh_host WHERE host_id = $1 FOR UPDATE", _host_param(self.host_id)
        )
        var was_keys = List[String]()
        # The lines to write, as (action, detail): their time is read after the chain lock, so that line times follow the chain's order.
        var actions = List[String]()
        var details = List[String]()
        if before.__len__() > 0:
            var was = _text(before, 0, 0)
            was_keys = _texts(before, 0, 1)
            if was != self.address:
                actions.append(String(ADDRESS_CHANGED))
                details.append(address_detail(was, self.address))
        if len(self.reported) > 0:
            var found = tx.query_opt(
                "SELECT fingerprints FROM ssh_host_key_pin WHERE host_id = $1", _host_param(self.host_id)
            )
            if found.__len__() > 0:
                var pinned = _texts(found, 0, 0)
                if not same_set(pinned, self.reported) and not same_set(was_keys, self.reported):
                    actions.append(String(HOSTKEY_CHANGED))
                    details.append(keys_detail(pinned, self.reported))
        if len(actions) > 0:
            lock(tx)
        var now = clock(tx)
        var params = List[PgValue]()
        params.append(PgValue.text(self.host_id.copy()))
        params.append(PgValue.text(self.address.copy()))
        params.append(PgValue.int8(signed(now)))
        params.append(PgValue.text_array(self.reported))
        _ = tx.execute(
            "INSERT INTO ssh_host (host_id, address, seen_unix, reported) VALUES ($1, $2, $3, $4) ON CONFLICT (host_id) DO UPDATE SET address = EXCLUDED.address, seen_unix = GREATEST(ssh_host.seen_unix, EXCLUDED.seen_unix), reported = CASE WHEN cardinality(EXCLUDED.reported) = 0 THEN ssh_host.reported ELSE EXCLUDED.reported END",
            params,
        )
        for i in range(len(actions)):
            append(
                tx,
                Line(
                    now,
                    String(COORDINATOR),
                    actions[i].copy(),
                    Optional[String](self.host_id.copy()),
                    details[i].copy(),
                ),
            )


struct _Pin(Movable, TxWork):
    var by: String
    var host_id: String
    var pinned: List[String]
    var accepted: Bool

    def __init__(out self, by: String, host_id: String, pinned: List[String]):
        self.by = by.copy()
        self.host_id = host_id.copy()
        self.pinned = pinned.copy()
        self.accepted = False

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        var found = tx.query_opt("SELECT reported FROM ssh_host WHERE host_id = $1", _host_param(self.host_id))
        var reported = List[String]()
        if found.__len__() > 0:
            reported = _texts(found, 0, 0)
        if len(reported) == 0 or not same_set(reported, self.pinned):
            return
        var params = List[PgValue]()
        params.append(PgValue.text(self.host_id.copy()))
        params.append(PgValue.text_array(self.pinned))
        params.append(PgValue.text(self.by.copy()))
        params.append(PgValue.int8(signed(now)))
        _ = tx.execute(
            "INSERT INTO ssh_host_key_pin (host_id, fingerprints, by_name, at_unix) VALUES ($1, $2, $3, $4) ON CONFLICT (host_id) DO UPDATE SET fingerprints = EXCLUDED.fingerprints, by_name = EXCLUDED.by_name, at_unix = EXCLUDED.at_unix",
            params,
        )
        append(
            tx,
            Line(
                now,
                self.by.copy(),
                String(HOSTKEY_PINNED),
                Optional[String](self.host_id.copy()),
                keys_detail(self.pinned, reported),
            ),
        )
        self.accepted = True


struct _Open(Movable, TxWork):
    var opening: Opening
    var refused: Optional[OpenRefused]
    var opened: Optional[Opened]

    def __init__(out self, opening: Opening):
        self.opening = opening.copy()
        self.refused = Optional[OpenRefused]()
        self.opened = Optional[Opened]()

    def _refuse(mut self, kind: UInt8):
        self.refused = Optional[OpenRefused](OpenRefused(kind, String()))

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        var params = List[PgValue]()
        params.append(PgValue.int8(signed(self.opening.serial)))
        params.append(PgValue.text(self.opening.operator.copy()))
        params.append(PgValue.text(self.opening.host_id.copy()))
        params.append(PgValue.int8(signed(now)))
        var cert = tx.query_opt(
            "SELECT 1 FROM ssh_cert c WHERE c.serial = $1 AND c.operator = $2 AND c.host_id = $3 AND c.expires_unix > $4 AND NOT EXISTS (SELECT 1 FROM ssh_revocation r WHERE r.serial = c.serial)",
            params,
        )
        if cert.__len__() == 0:
            self._refuse(OpenRefused.BAD_SERIAL)
            return
        var host = tx.query_opt(
            "SELECT address, seen_unix FROM ssh_host WHERE host_id = $1", _host_param(self.opening.host_id)
        )
        if host.__len__() == 0:
            self._refuse(OpenRefused.NO_ADDRESS)
            return
        var address = _text(host, 0, 0)
        var seen = unsigned(_int8(host, 0, 1))
        var floor = UInt64(0)
        if now > self.opening.live_secs:
            floor = now - self.opening.live_secs
        if seen < floor:
            self._refuse(OpenRefused.HOST_NOT_LIVE)
            return
        var owner = List[PgValue]()
        owner.append(PgValue.text(self.opening.operator.copy()))
        var held = _int8(tx.query_one("SELECT count(*) FROM ssh_tunnel WHERE operator = $1", owner), 0, 0)
        if unsigned(held) >= self.opening.per_operator:
            self._refuse(OpenRefused.TOO_MANY)
            return
        var insert = List[PgValue]()
        insert.append(PgValue.text(self.opening.operator.copy()))
        insert.append(PgValue.text(self.opening.host_id.copy()))
        insert.append(PgValue.int8(signed(self.opening.serial)))
        insert.append(PgValue.text(self.opening.instance.copy()))
        insert.append(PgValue.text(address.copy()))
        insert.append(PgValue.int8(signed(now)))
        var inserted = tx.query_opt(
            "INSERT INTO ssh_tunnel (operator, host_id, cert_serial, instance, address, opened_unix, last_seen_unix) VALUES ($1, $2, $3, $4, $5, $6, $6) ON CONFLICT DO NOTHING RETURNING id",
            insert,
        )
        if inserted.__len__() == 0:
            self._refuse(OpenRefused.TOO_MANY)
            return
        var id = unsigned(_int8(inserted, 0, 0))
        append(
            tx,
            Line(
                now,
                self.opening.operator.copy(),
                String(TUNNEL_OPEN),
                Optional[String](self.opening.host_id.copy()),
                open_detail(id, self.opening.serial, address, self.opening.instance),
            ),
        )
        self.opened = Optional[Opened](Opened(id, address^, now))


struct _Close(Movable, TxWork):
    var closing: Closing

    def __init__(out self, closing: Closing):
        self.closing = closing.copy()

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        var params = List[PgValue]()
        params.append(PgValue.int8(signed(self.closing.id)))
        var gone = tx.query_opt(
            "DELETE FROM ssh_tunnel WHERE id = $1 RETURNING operator, host_id, opened_unix", params
        )
        if gone.__len__() == 0:
            return
        var opened = unsigned(_int8(gone, 0, 2))
        var seconds = UInt64(0)
        if now > opened:
            seconds = now - opened
        append(
            tx,
            _close_line(
                now,
                _text(gone, 0, 0),
                _text(gone, 0, 1),
                close_detail(
                    self.closing.id, self.closing.cause, True, self.closing.bytes_up, self.closing.bytes_down, seconds
                ),
            ),
        )


struct _Poll(Movable, TxWork):
    var instance: String
    var own: List[UInt64]
    var stale_secs: UInt64
    var polled: Polled

    def __init__(out self, instance: String, own: List[UInt64], stale_secs: UInt64):
        self.instance = instance.copy()
        self.own = own.copy()
        self.stale_secs = stale_secs
        self.polled = Polled()

    def run(mut self, mut tx: Tx) raises Halt:
        var now = begin(tx)
        var update = List[PgValue]()
        update.append(PgValue.int8(signed(now)))
        update.append(PgValue.text(self.instance.copy()))
        update.append(_ids(self.own))
        _ = tx.execute(
            "UPDATE ssh_tunnel SET last_seen_unix = $1 WHERE instance = $2 AND id = ANY($3::text[]::bigint[])", update
        )
        var revoked_params = List[PgValue]()
        revoked_params.append(PgValue.text(self.instance.copy()))
        revoked_params.append(_ids(self.own))
        var revoked_rows = tx.query(
            "SELECT id FROM ssh_tunnel WHERE instance = $1 AND id = ANY($2::text[]::bigint[]) AND cert_serial IN (SELECT serial FROM ssh_revocation) ORDER BY id",
            revoked_params,
        )
        var revoked = List[UInt64]()
        for i in range(revoked_rows.__len__()):
            revoked.append(unsigned(_int8(revoked_rows, i, 0)))
        var floor = UInt64(0)
        if now > self.stale_secs:
            floor = now - self.stale_secs
        var reap = List[PgValue]()
        reap.append(_ids(self.own))
        reap.append(PgValue.int8(signed(floor)))
        var lost = tx.query(
            "DELETE FROM ssh_tunnel WHERE NOT (id = ANY($1::text[]::bigint[])) AND last_seen_unix < $2 RETURNING id, operator, host_id, opened_unix",
            reap,
        )
        # The lines go in the order of the tunnels' ids.
        var order = List[Int]()
        for i in range(lost.__len__()):
            order.append(i)
        for i in range(len(order)):
            for j in range(i + 1, len(order)):
                if _int8(lost, order[j], 0) < _int8(lost, order[i], 0):
                    var swap = order[i]
                    order[i] = order[j]
                    order[j] = swap
        for k in range(len(order)):
            var at = order[k]
            var opened = unsigned(_int8(lost, at, 3))
            var seconds = UInt64(0)
            if now > opened:
                seconds = now - opened
            append(
                tx,
                _close_line(
                    now,
                    _text(lost, at, 1),
                    _text(lost, at, 2),
                    close_detail(unsigned(_int8(lost, at, 0)), Cause.INSTANCE_LOST, False, 0, 0, seconds),
                ),
            )
        var held_params = List[PgValue]()
        held_params.append(_ids(self.own))
        var held_rows = tx.query("SELECT id FROM ssh_tunnel WHERE id = ANY($1::text[]::bigint[])", held_params)
        var held = List[UInt64]()
        for i in range(held_rows.__len__()):
            held.append(unsigned(_int8(held_rows, i, 0)))
        var gone = List[UInt64]()
        for i in range(len(self.own)):
            var present = False
            for j in range(len(held)):
                if held[j] == self.own[i]:
                    present = True
            if not present:
                gone.append(self.own[i])
        self.polled = Polled(revoked^, gone^, UInt64(lost.__len__()))


struct _Keys(ReadJob):
    """The reported set and the pin of a host, on the reading session."""

    var host_id: String
    var keys: HostKeys
    var fail: Optional[String]

    def __init__(out self, host_id: String):
        self.host_id = host_id.copy()
        self.keys = HostKeys()
        self.fail = Optional[String]()

    def run(mut self, mut session: Session) -> Bool:
        var reported: PgRows
        var pinned: PgRows
        try:
            reported = session.query_opt("SELECT reported FROM ssh_host WHERE host_id = $1", _host_param(self.host_id))
            pinned = session.query_opt(
                "SELECT fingerprints FROM ssh_host_key_pin WHERE host_id = $1", _host_param(self.host_id)
            )
        except fail:
            var ends = ends_session(fail.text, fail.closed)
            self.fail = Optional[String](String(fail))
            return not ends
        try:
            if reported.__len__() > 0 and not reported.row(0).is_null(0):
                self.keys.reported = reported.row(0).get_text_array(0)
            if pinned.__len__() > 0:
                self.keys.pinned = Optional[List[String]](pinned.row(0).get_text_array(0))
        except bad:
            self.fail = Optional[String](String(bad))
        return True


struct PgBook(Book, Copyable, Movable, Writable):
    """The book over the core of a Postgres store."""

    var core: ArcPointer[Core]

    def __init__(out self, var core: ArcPointer[Core]):
        self.core = core^

    @staticmethod
    def over[C: Clock & Copyable](store: Postgres[C]) -> PgBook:
        """The book of `store`: it shares its sessions."""
        return PgBook(store.core())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PgBook")

    def heard(self, host_id: String, address: String, reported: List[String]) raises BookError:
        var job = WriteJob(_Heard(host_id, address, reported))
        try:
            run_write(self.core, job)
        except e:
            raise BookError(e.why.copy())

    def host_keys(self, host_id: String) raises BookError -> HostKeys:
        var job = _Keys(host_id)
        var unread = read_on(self.core, job)
        if unread:
            raise BookError(unread.value())
        if job.fail:
            raise BookError(job.fail.value())
        return job.keys.copy()

    def pin(self, by: String, host_id: String, fingerprints: List[String]) raises PinRefused:
        var job = WriteJob(_Pin(by, host_id, fingerprints))
        try:
            run_write(self.core, job)
        except e:
            raise PinRefused.unwritten(e.why)
        if not job.body.accepted:
            raise PinRefused.not_reported()

    def open(self, opening: Opening) raises OpenRefused -> Opened:
        var job = WriteJob(_Open(opening))
        try:
            run_write(self.core, job)
        except e:
            raise OpenRefused.unwritten(e.why)
        if job.body.refused:
            raise job.body.refused.take()
        return job.body.opened.take()

    def close(self, closing: Closing) raises BookError:
        var job = WriteJob(_Close(closing))
        try:
            run_write(self.core, job)
        except e:
            raise BookError(e.why.copy())

    def poll(self, instance: String, ids: List[UInt64], stale_secs: UInt64) raises BookError -> Polled:
        var job = WriteJob(_Poll(instance, ids, stale_secs))
        try:
            run_write(self.core, job)
        except e:
            raise BookError(e.why.copy())
        return job.body.polled.copy()
