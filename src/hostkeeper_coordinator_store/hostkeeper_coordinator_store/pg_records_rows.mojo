# =============================================================================
# pg_records_rows.mojo -- the enrollment records as rows of the tables of the Postgres store, and back.
# =============================================================================
#
# The port of the statements and the row readers of crates/hostkeeper-coordinator/src/store/postgres/records.rs (`upsert`,
# `running_stmt`, `statements`, `request_of`, `host_of`, `deny_of`, `issued_of`, `nonce_of`, `now_held`, `int`, `unsigned`,
# `state_of` and the column lists): one table per kind of record, one column per field of its message, so a row is the
# message the store keeps. `pg_records.mojo` holds the `Records` port that runs them.
#
# Differences from the Rust code:
# - The client has no `bytea` getter (`decide_rows.mojo`), so every `bytea` column is selected as `encode(column, 'hex')` and
#   decoded here; a `smallint` column is selected as a `bigint` (`state::bigint`), as the client reads an 8-byte integer. The
#   column lists of a write (`*_COLUMNS`) and of a read (`*_READ`) are therefore two texts where Rust has one.
# - A `smallint` is bound as an `int4` (komira has no `int2`), so its placeholder is written `$n::int4` (`rows.mojo`).
# - A row that is read is a row of komira's `PgRows`, read by index: `request_of(rows, row)` where Rust reads a `Row`. A cell
#   that is not of the type the column names raises a `Fail`, as `row.get` panics in Rust.
# - `host_of` does not raise when the running record does not decode: it sets `corrupt` and answers the host without it, and
#   the caller refuses (a read) or answers after its transaction (a write), as Rust's `Result<Result<..>>` does.
# - The encoding of a running record that cannot be encoded (komira's encoder raises, prost's cannot) is refused as a
#   `Corrupt` at the host's running row.
# - `read_all` and `writes` (the export and the test seeding) are not ported: the Mojo coordinator has no export
#   (Decision D5).
# =============================================================================

from crypto import hex_lower
from db_postgres.wire.pg_types import (
    OID_BOOL,
    OID_BYTEA,
    OID_INT8,
    OID_TEXT,
    OID_TEXT_ARRAY,
    PgRows,
    PgValue,
)
from proto_codec import decode_proto, encode_proto

from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.record_key import MacNonceHash, Record, RecordKey, Seen
from hostkeeper_enrollment.store_errors import StoreError as EnrollStoreError
from hostkeeper_enrollment_store.store import (
    Approval,
    Claims,
    Deny,
    DenyState,
    Host,
    Issued,
    MacNonce,
    Request,
    RequestState,
    Running,
)

from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.rows import Stmt, Val, Ty, null_at
from hostkeeper_coordinator_store.session import bool_at, int8_at, text_at
from hostkeeper_coordinator_store.writer import Tx
from hostkeeper_coordinator_store.writer_types import Halt


comptime SCHEMA: UInt32 = 1
"""The value every record kept here carries in its `schema`, which only a file needs."""

comptime REQUEST_COLUMNS: StaticString = (
    "request_id, state, expired_unix, expired_after_secs, posted_unix, round, serial, renewal_of, image, csr_der,"
    " spki_der, mac_nonce_presented, machine_id, dmi_serial, dmi_product_uuid, addresses, mac_serial,"
    " mac_platform_uuid, bmc_mac, approved_host_id, approved_role, approved_services, approved_replace, approver,"
    " approved_unix, approved_reason, approved_mac_nonce, approved_host_group"
)
"""The columns of `enrollment_requests`, in the order its rows are written."""

comptime REQUEST_READ: StaticString = (
    "encode(request_id, 'hex'), state::bigint, expired_unix, expired_after_secs, posted_unix, round, serial,"
    " renewal_of, image, encode(csr_der, 'hex'), encode(spki_der, 'hex'), mac_nonce_presented, machine_id,"
    " dmi_serial, dmi_product_uuid, addresses, mac_serial, mac_platform_uuid, bmc_mac, approved_host_id,"
    " approved_role, approved_services, approved_replace, approver, approved_unix, approved_reason,"
    " encode(approved_mac_nonce, 'hex'), approved_host_group"
)
"""The columns of `enrollment_requests` as `request_of` reads them (the same columns, in the same order)."""

comptime HOST_COLUMNS: StaticString = (
    "host_id, key_hash, machine_id, role, services, duplicate, first_heartbeat_unix, first_serving_unix, host_group,"
    " moving_from, facts_generation"
)
"""The columns of `enrollment_hosts`, in the order of the table: every one of them, as a write sets them all
(`ROW(EXCLUDED.*)`); migration `0008` added the last three."""

comptime HOST_FROM: StaticString = "enrollment_hosts LEFT JOIN enrollment_host_running USING (host_id)"
"""What a read of a host takes: the columns of `enrollment_hosts` and the running record of the same host (migration
`0006`), which a host without one has `NULL` for."""

comptime HOST_READ: StaticString = (
    "host_id, encode(key_hash, 'hex'), machine_id, role, services, duplicate, first_heartbeat_unix,"
    " first_serving_unix, encode(running, 'hex'), host_group, moving_from, facts_generation"
)
"""The columns `HOST_FROM` gives, in the order `host_of` reads them."""

comptime ISSUED_COLUMNS: StaticString = "request_id, round, serial, host_id, not_after, certificate_der"
"""The columns of `enrollment_issued`."""

comptime ISSUED_READ: StaticString = (
    "encode(request_id, 'hex'), round, serial, host_id, not_after, encode(certificate_der, 'hex')"
)
"""The columns of `enrollment_issued` as `issued_of` reads them."""

comptime DENY_COLUMNS: StaticString = "host_id, state, cleared_by"
"""The columns of `enrollment_deny`."""

comptime DENY_READ: StaticString = "host_id, state::bigint, encode(cleared_by, 'hex')"
"""The columns of `enrollment_deny` as `deny_of` reads them."""

comptime NONCE_COLUMNS: StaticString = "nonce_sha256, serial, issued_unix, consumed_by, request_id"
"""The columns of `mac_nonces`."""

comptime NONCE_READ: StaticString = (
    "encode(nonce_sha256, 'hex'), serial, issued_unix, encode(consumed_by, 'hex'), encode(request_id, 'hex')"
)
"""The columns of `mac_nonces` as `nonce_of` reads them."""


# =============================================================================
# Places and numbers.
# =============================================================================


def at(table: String) -> String:
    """The place of a table: `database:<table>`."""
    return String("database:") + table


def place_of(key: RecordKey) -> String:
    """The place of the record `key` names: its table and, for a record of many, its key (`Records::place`)."""
    if key.kind == RecordKey.REQUEST:
        return at("enrollment_requests/" + hex_lower(Span(key.hash)))
    if key.kind == RecordKey.ISSUED:
        return at("enrollment_issued/" + hex_lower(Span(key.hash)))
    if key.kind == RecordKey.HOST:
        return at("enrollment_hosts/" + key.host)
    if key.kind == RecordKey.DENY:
        return at("enrollment_deny/" + key.host)
    if key.kind == RecordKey.MAC_NONCE:
        return at("mac_nonces/" + hex_lower(Span(key.hash)))
    return at("enrollment_serial")


def failed(place: String, why: String) -> EnrollStoreError:
    """The error of a record that could not be read or written, at `place`."""
    return EnrollStoreError.io(place, why)


def int_of(n: UInt64, table: String) raises EnrollStoreError -> Int64:
    """A counter of a message as a `bigint`.

    Raises `Corrupt` at the table: the counter is above what the database keeps."""
    if n > UInt64(9223372036854775807):
        raise EnrollStoreError.corrupt(at(table), String(n) + " is above the largest counter the database keeps")
    return Int64(n)


def unsigned(n: Int64) -> UInt64:
    """A count of the database as the message's counter (a negative one is none)."""
    if n < 0:
        return 0
    return UInt64(n)


def _round_of(n: Int64) -> UInt32:
    if n < 0 or n > 4294967295:
        return 0
    return UInt32(n)


def state_of(state: Int, table: String) raises EnrollStoreError -> Int64:
    """A state of a message as the `smallint` of its column.

    Raises `UnknownState` at the table: the state does not fit the column."""
    if state < -32768 or state > 32767:
        var magnitude = state if state >= 0 else -state
        raise EnrollStoreError.unknown_state(at(table), UInt64(magnitude))
    return Int64(state)


# =============================================================================
# Parameters.
# =============================================================================


def _text(value: String) -> PgValue:
    return PgValue.text(value.copy())


def _int(value: Int64) -> PgValue:
    return PgValue.int8(value)


def _bytes(value: List[UInt8]) -> PgValue:
    return Val.bytes(value).param(Ty.TEXT)


def bytes_param(value: List[UInt8]) -> PgValue:
    """The bytes as a `bytea` parameter."""
    return _bytes(value)


def _bool(value: Bool) -> PgValue:
    return Val.boolean(value).param(Ty.BOOL)


def _small(value: Int64) -> PgValue:
    return Val.small(Int16(value)).param(Ty.INT)


def _bytes_or_null(value: List[UInt8]) -> PgValue:
    """Empty bytes as `NULL`, the way a column of an optional key keeps "none"."""
    if len(value) == 0:
        return PgValue.null(OID_BYTEA)
    return _bytes(value)


def _text_or_null(value: String) -> PgValue:
    """An empty text as `NULL`, the way a column of a name added later keeps "none": a row written before it has `NULL`
    there too."""
    if value.byte_length() == 0:
        return PgValue.null(OID_TEXT)
    return _text(value)


def _placeholders(count: Int, small: Int) -> String:
    """`$1, $2, ..`: the placeholders of `count` values, the one at `small` (1-based, 0 for none) cast to an `int4`."""
    var out = String()
    for n in range(1, count + 1):
        if n > 1:
            out += ", "
        out += "$" + String(n)
        if n == small:
            out += "::int4"
    return out^


def _approval_params(approval: Approval, mut params: List[PgValue]) raises EnrollStoreError:
    params.append(_text(approval.host_id))
    params.append(_text(approval.role))
    params.append(PgValue.text_array(approval.services))
    params.append(_bool(approval.replace))
    params.append(_text(approval.approver))
    params.append(_int(int_of(approval.approved_unix, "enrollment_requests")))
    params.append(_text(approval.reason))
    params.append(_bytes(approval.mac_nonce_sha256))
    params.append(_text_or_null(approval.host_group))


def _no_approval_params(mut params: List[PgValue]):
    params.append(PgValue.null(OID_TEXT))
    params.append(PgValue.null(OID_TEXT))
    params.append(PgValue.null(OID_TEXT_ARRAY))
    params.append(PgValue.null(OID_BOOL))
    params.append(PgValue.null(OID_TEXT))
    params.append(PgValue.null(OID_INT8))
    params.append(PgValue.null(OID_TEXT))
    params.append(PgValue.null(OID_BYTEA))
    params.append(PgValue.null(OID_TEXT))


def _claims_params(claims: Claims, mut params: List[PgValue]):
    params.append(_text(claims.machine_id))
    params.append(_text(claims.dmi_serial))
    params.append(_text(claims.dmi_product_uuid))
    params.append(PgValue.text_array(claims.addresses))
    params.append(_text(claims.mac_serial))
    params.append(_text(claims.mac_platform_uuid))
    params.append(_text(claims.bmc_mac))


def _request_stmt(r: Request) raises EnrollStoreError -> Stmt:
    var table = String("enrollment_requests")
    var params = List[PgValue]()
    params.append(_bytes(r.request_id))
    params.append(_small(state_of(r.state.value, table)))
    params.append(_int(int_of(r.expired_unix, table)))
    params.append(_int(int_of(r.expired_after_secs, table)))
    params.append(_int(int_of(r.posted_unix, table)))
    params.append(_int(Int64(r.round)))
    params.append(_int(int_of(r.serial, table)))
    params.append(_text(r.renewal_of))
    params.append(_text(r.image))
    params.append(_bytes(r.csr_der))
    params.append(_bytes(r.spki_der))
    params.append(_bool(r.mac_nonce_presented))
    if r.claims:
        _claims_params(r.claims.value(), params)
    else:
        _claims_params(
            Claims(
                machine_id="",
                dmi_serial="",
                dmi_product_uuid="",
                addresses=List[String](),
                mac_serial="",
                mac_platform_uuid="",
                bmc_mac="",
            ),
            params,
        )
    if r.approved:
        _approval_params(r.approved.value(), params)
    else:
        _no_approval_params(params)
    var sql = (
        String("INSERT INTO enrollment_requests (")
        + String(REQUEST_COLUMNS)
        + ") VALUES ("
        + _placeholders(28, 2)
        + ") ON CONFLICT (request_id) DO UPDATE SET ("
        + String(REQUEST_COLUMNS)
        + ") = ROW(EXCLUDED.*)"
    )
    return Stmt(sql^, params^)


def _issued_stmt(i: Issued) raises EnrollStoreError -> Stmt:
    var table = String("enrollment_issued")
    var params = List[PgValue]()
    params.append(_bytes(i.request_id))
    params.append(_int(Int64(i.round)))
    params.append(_int(int_of(i.serial, table)))
    params.append(_text(i.host_id))
    params.append(_int(int_of(i.not_after, table)))
    params.append(_bytes(i.certificate_der))
    var sql = String(
        "INSERT INTO enrollment_issued (request_id, round, serial, host_id, not_after, certificate_der) VALUES ($1, $2,"
        " $3, $4, $5, $6) ON CONFLICT (request_id) DO UPDATE SET (round, serial, host_id, not_after, certificate_der) ="
        " (EXCLUDED.round, EXCLUDED.serial, EXCLUDED.host_id, EXCLUDED.not_after, EXCLUDED.certificate_der)"
    )
    return Stmt(sql^, params^)


def _host_stmt(h: Host) raises EnrollStoreError -> Stmt:
    var table = String("enrollment_hosts")
    var params = List[PgValue]()
    params.append(_text(h.host_id))
    params.append(_bytes(h.key_hash))
    params.append(_text(h.machine_id))
    params.append(_text(h.role))
    params.append(PgValue.text_array(h.services))
    params.append(_bool(h.duplicate))
    if h.first_heartbeat_unix:
        params.append(_int(int_of(h.first_heartbeat_unix.value(), table)))
    else:
        params.append(PgValue.null(OID_INT8))
    if h.first_serving_unix:
        params.append(_int(int_of(h.first_serving_unix.value(), table)))
    else:
        params.append(PgValue.null(OID_INT8))
    params.append(_text_or_null(h.host_group))
    if h.moving_from:
        params.append(_text(h.moving_from.value()))
    else:
        params.append(PgValue.null(OID_TEXT))
    if h.facts_generation:
        params.append(_int(int_of(h.facts_generation.value(), table)))
    else:
        params.append(PgValue.null(OID_INT8))
    var sql = (
        String("INSERT INTO enrollment_hosts (")
        + String(HOST_COLUMNS)
        + ") VALUES ("
        + _placeholders(11, 0)
        + ") ON CONFLICT (host_id) DO UPDATE SET ("
        + String(HOST_COLUMNS)
        + ") = ROW(EXCLUDED.*)"
    )
    return Stmt(sql^, params^)


def _deny_stmt(d: Deny) raises EnrollStoreError -> Stmt:
    var params = List[PgValue]()
    params.append(_text(d.host_id))
    params.append(_small(state_of(d.state.value, "enrollment_deny")))
    params.append(_bytes_or_null(d.cleared_by))
    var sql = String(
        "INSERT INTO enrollment_deny (host_id, state, cleared_by) VALUES ($1, $2::int4, $3) ON CONFLICT (host_id) DO"
        " UPDATE SET (state, cleared_by) = (EXCLUDED.state, EXCLUDED.cleared_by)"
    )
    return Stmt(sql^, params^)


def _nonce_stmt(n: MacNonce) raises EnrollStoreError -> Stmt:
    var params = List[PgValue]()
    params.append(_bytes(n.nonce_sha256))
    params.append(_text(n.serial))
    params.append(_int(int_of(n.issued_unix, "mac_nonces")))
    params.append(_bytes_or_null(n.consumed_by))
    params.append(_bytes_or_null(n.request_id))
    var sql = String(
        "INSERT INTO mac_nonces (nonce_sha256, serial, issued_unix, consumed_by, request_id) VALUES ($1, $2, $3, $4,"
        " $5) ON CONFLICT (nonce_sha256) DO UPDATE SET (serial, issued_unix, consumed_by, request_id) ="
        " (EXCLUDED.serial, EXCLUDED.issued_unix, EXCLUDED.consumed_by, EXCLUDED.request_id)"
    )
    return Stmt(sql^, params^)


def upsert(record: Record) raises EnrollStoreError -> Stmt:
    """The statement that writes `record` over the record of its key.

    Raises `Corrupt` (a counter above what the database keeps) or `UnknownState` (a state that does not fit its column)."""
    if record.kind == Record.REQUEST:
        return _request_stmt(record.request.value())
    if record.kind == Record.ISSUED:
        return _issued_stmt(record.issued.value())
    if record.kind == Record.HOST:
        return _host_stmt(record.host.value())
    if record.kind == Record.DENY:
        return _deny_stmt(record.deny.value())
    return _nonce_stmt(record.mac_nonce.value())


def _running_stmt(host: Host) raises EnrollStoreError -> Stmt:
    """The statement that writes the running record of `host` over the one it has, or removes it when the host has none, so
    a host written without one (an approval) holds none."""
    var params = List[PgValue]()
    params.append(_text(host.host_id))
    if host.running:
        var encoded = List[UInt8]()
        try:
            encoded = encode_proto(host.running.value())
        except e:
            raise EnrollStoreError.corrupt(
                at("enrollment_host_running/" + host.host_id), "the running record does not encode: " + String(e)
            )
        params.append(_bytes(encoded))
        return Stmt(
            String(
                "INSERT INTO enrollment_host_running (host_id, running) VALUES ($1, $2) ON CONFLICT (host_id) DO UPDATE"
                " SET running = EXCLUDED.running"
            ),
            params^,
        )
    return Stmt(String("DELETE FROM enrollment_host_running WHERE host_id = $1"), params^)


def statements(record: Record) raises EnrollStoreError -> List[Stmt]:
    """The statements that write `record`: its row, and for a host its running record."""
    var out = List[Stmt]()
    out.append(upsert(record))
    if record.kind == Record.HOST:
        out.append(_running_stmt(record.host.value()))
    return out^


# =============================================================================
# Rows.
# =============================================================================


def _nibble(c: UInt8) -> UInt8:
    if c >= 97:
        return c - 87
    return c - 48


def _unhex(text: String) -> List[UInt8]:
    """The bytes the lower-case hex text `text` spells (what `encode(.., 'hex')` writes)."""
    var digits = text.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i + 1 < len(digits):
        out.append(_nibble(digits[i]) * 16 + _nibble(digits[i + 1]))
        i += 2
    return out^


def _bytes_at(rows: PgRows, row: Int, col: Int) raises Fail -> List[UInt8]:
    """The bytes of a column read as hex; `NULL` is none."""
    if null_at(rows, row, col):
        return List[UInt8]()
    return _unhex(text_at(rows, row, col))


def _text_at(rows: PgRows, row: Int, col: Int) raises Fail -> String:
    """The text of a nullable column; `NULL` is empty."""
    if null_at(rows, row, col):
        return String()
    return text_at(rows, row, col)


def _int_at(rows: PgRows, row: Int, col: Int) raises Fail -> Int64:
    """The `bigint` of a nullable column; `NULL` is 0."""
    if null_at(rows, row, col):
        return 0
    return int8_at(rows, row, col)


def _opt_int_at(rows: PgRows, row: Int, col: Int) raises Fail -> Optional[UInt64]:
    if null_at(rows, row, col):
        return Optional[UInt64]()
    return Optional[UInt64](unsigned(int8_at(rows, row, col)))


def _texts_at(rows: PgRows, row: Int, col: Int) raises Fail -> List[String]:
    """The list of texts of a nullable column; `NULL` is empty."""
    if null_at(rows, row, col):
        return List[String]()
    try:
        return rows.row(row).get_text_array(col)
    except:
        raise Fail.refused(
            String("the database answered a cell that is not a list of texts (row ")
            + String(row)
            + ", column "
            + String(col)
            + ")"
        )


def request_of(rows: PgRows, row: Int) raises Fail -> Request:
    """The request of row `row` of a read of `REQUEST_READ`."""
    var approved = Optional[Approval]()
    if not null_at(rows, row, 19):
        var replace = False
        if not null_at(rows, row, 22):
            replace = bool_at(rows, row, 22)
        approved = Optional[Approval](
            Approval(
                host_id=text_at(rows, row, 19),
                role=_text_at(rows, row, 20),
                services=_texts_at(rows, row, 21),
                replace=replace,
                approver=_text_at(rows, row, 23),
                approved_unix=unsigned(_int_at(rows, row, 24)),
                reason=_text_at(rows, row, 25),
                mac_nonce_sha256=_bytes_at(rows, row, 26),
                host_group=_text_at(rows, row, 27),
            )
        )
    var claims = Claims(
        machine_id=text_at(rows, row, 12),
        dmi_serial=text_at(rows, row, 13),
        dmi_product_uuid=text_at(rows, row, 14),
        addresses=_texts_at(rows, row, 15),
        mac_serial=text_at(rows, row, 16),
        mac_platform_uuid=text_at(rows, row, 17),
        bmc_mac=text_at(rows, row, 18),
    )
    return Request(
        schema=SCHEMA,
        request_id=_bytes_at(rows, row, 0),
        csr_der=_bytes_at(rows, row, 9),
        claims=Optional[Claims](claims^),
        image=text_at(rows, row, 8),
        posted_unix=unsigned(int8_at(rows, row, 4)),
        renewal_of=text_at(rows, row, 7),
        state=RequestState(Int(int8_at(rows, row, 1))),
        approved=approved^,
        spki_der=_bytes_at(rows, row, 10),
        round=_round_of(int8_at(rows, row, 5)),
        serial=unsigned(int8_at(rows, row, 6)),
        mac_nonce_presented=bool_at(rows, row, 11),
        expired_unix=unsigned(int8_at(rows, row, 2)),
        expired_after_secs=unsigned(int8_at(rows, row, 3)),
    )


def host_of(rows: PgRows, row: Int, mut corrupt: Optional[EnrollStoreError]) raises Fail -> Host:
    """The host of row `row` of a read of `HOST_READ`. A running record that does not decode is not read as none: `corrupt`
    is set (a host is not read with its running record dropped, which the next heartbeat would write over without a trace)
    and the host is answered without it."""
    var host_id = text_at(rows, row, 0)
    var running = Optional[Running]()
    var bytes = _bytes_at(rows, row, 8)
    if not null_at(rows, row, 8):
        try:
            running = Optional[Running](decode_proto[Running](bytes^))
        except e:
            corrupt = Optional[EnrollStoreError](
                EnrollStoreError.corrupt(
                    at("enrollment_host_running/" + host_id), "the running record does not decode: " + String(e)
                )
            )
    var moving_from = Optional[String]()
    if not null_at(rows, row, 10):
        moving_from = Optional[String](text_at(rows, row, 10))
    return Host(
        schema=SCHEMA,
        host_id=host_id^,
        key_hash=_bytes_at(rows, row, 1),
        machine_id=text_at(rows, row, 2),
        role=text_at(rows, row, 3),
        services=_texts_at(rows, row, 4),
        duplicate=bool_at(rows, row, 5),
        first_heartbeat_unix=_opt_int_at(rows, row, 6),
        first_serving_unix=_opt_int_at(rows, row, 7),
        running=running^,
        host_group=_text_at(rows, row, 9),
        moving_from=moving_from^,
        facts_generation=_opt_int_at(rows, row, 11),
    )


def deny_of(rows: PgRows, row: Int) raises Fail -> Deny:
    """The deny row of row `row` of a read of `DENY_READ`."""
    return Deny(
        schema=SCHEMA,
        host_id=text_at(rows, row, 0),
        state=DenyState(Int(int8_at(rows, row, 1))),
        cleared_by=_bytes_at(rows, row, 2),
    )


def issued_of(rows: PgRows, row: Int) raises Fail -> Issued:
    """The issued certificate of row `row` of a read of `ISSUED_READ`."""
    return Issued(
        schema=SCHEMA,
        request_id=_bytes_at(rows, row, 0),
        round=_round_of(int8_at(rows, row, 1)),
        serial=unsigned(int8_at(rows, row, 2)),
        certificate_der=_bytes_at(rows, row, 5),
        host_id=text_at(rows, row, 3),
        not_after=unsigned(int8_at(rows, row, 4)),
    )


def nonce_of(rows: PgRows, row: Int) raises Fail -> MacNonce:
    """The Mac nonce of row `row` of a read of `NONCE_READ`."""
    return MacNonce(
        schema=SCHEMA,
        nonce_sha256=_bytes_at(rows, row, 0),
        serial=text_at(rows, row, 1),
        issued_unix=unsigned(int8_at(rows, row, 2)),
        consumed_by=_bytes_at(rows, row, 3),
        request_id=_bytes_at(rows, row, 4),
    )


# =============================================================================
# What the database holds of a record seen.
# =============================================================================


def now_held(mut tx: Tx, seen: Seen, mut corrupt: Optional[EnrollStoreError]) raises Halt -> Optional[Record]:
    """What the database holds of the record `seen` names, read in `tx` `FOR UPDATE`, as a record; none when it is absent.
    A running record that does not decode sets `corrupt` (the host is then answered without it)."""
    var params = List[PgValue]()
    var key = seen.key.copy()
    var host_id = Optional[HostId]()
    var nonce = Optional[MacNonceHash]()
    if key.kind == RecordKey.HOST or key.kind == RecordKey.DENY:
        try:
            host_id = Optional[HostId](HostId.parse(key.host))
        except:
            corrupt = Optional[EnrollStoreError](EnrollStoreError.unkeyed(String("host")))
            return Optional[Record]()
        params.append(_text(key.host))
    else:
        params.append(_bytes(key.hash))
    if key.kind == RecordKey.MAC_NONCE:
        nonce = MacNonceHash.from_bytes(Span(key.hash))
        if not nonce:
            corrupt = Optional[EnrollStoreError](EnrollStoreError.unkeyed(String("mac nonce")))
            return Optional[Record]()
    var sql: String
    if key.kind == RecordKey.REQUEST:
        sql = String("SELECT ") + String(REQUEST_READ) + " FROM enrollment_requests WHERE request_id = $1 FOR UPDATE"
    elif key.kind == RecordKey.ISSUED:
        sql = String("SELECT ") + String(ISSUED_READ) + " FROM enrollment_issued WHERE request_id = $1 FOR UPDATE"
    elif key.kind == RecordKey.HOST:
        sql = (
            String("SELECT ")
            + String(HOST_READ)
            + " FROM "
            + String(HOST_FROM)
            + " WHERE host_id = $1 FOR UPDATE OF enrollment_hosts"
        )
    elif key.kind == RecordKey.DENY:
        sql = String("SELECT ") + String(DENY_READ) + " FROM enrollment_deny WHERE host_id = $1 FOR UPDATE"
    else:
        sql = String("SELECT ") + String(NONCE_READ) + " FROM mac_nonces WHERE nonce_sha256 = $1 FOR UPDATE"
    var rows = tx.query_opt(sql, params^)
    if rows.__len__() == 0:
        return Optional[Record]()
    try:
        if key.kind == RecordKey.REQUEST:
            return Optional[Record](Record.of_request(request_of(rows, 0)))
        if key.kind == RecordKey.ISSUED:
            return Optional[Record](Record.of_issued(issued_of(rows, 0)))
        if key.kind == RecordKey.HOST:
            var host = host_of(rows, 0, corrupt)
            return Optional[Record](Record.of_host(host_id.value(), host^))
        if key.kind == RecordKey.DENY:
            return Optional[Record](Record.of_deny(host_id.value(), deny_of(rows, 0)))
        return Optional[Record](Record.of_mac_nonce(nonce.value(), nonce_of(rows, 0)))
    except fail:
        raise Halt.pg(fail)
