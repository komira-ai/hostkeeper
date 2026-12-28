# =============================================================================
# decide_rows.mojo -- what a heartbeat's decision reads of the fleet's rows under the gate, and the orders it writes back.
# =============================================================================
#
# The port of `read`, `orders`, `moved`, `key` and `values` of crates/hostkeeper-coordinator/src/store/postgres/decide.rs
# (docs/design/coordinator-multi-instance.md, sections 5.2 and 5.3): `read` answers the database's clock and the quiet time,
# the rows of the hosts another instance than this one heard last, and every bake, order and try; `orders` writes the
# orders and tries of a decision at its end, each conditional on the rows as the decision read them. `decide.mojo` holds the
# transaction these run in.
#
# Differences from the Rust code:
# - `read` runs on the transaction's session (`Tx.session`), where Rust runs it on the transaction, so that every cell it
#   reads fails with the one error type `Fail`.
# - A host's beat is read as `encode(beat, 'hex')` and decoded here: the client has no `bytea` getter, and the hex text is
#   the bytes whatever format the server answers in.
# =============================================================================

from db_postgres.wire.pg_types import PgValue

from hostkeeper_coordinator_store.decision import BakeRow, HostRow, OrderRow, Rows, TryRow, Writes
from hostkeeper_coordinator_store.pg_error import Fail
from hostkeeper_coordinator_store.rows import Ty, Val, null_at
from hostkeeper_coordinator_store.session import Session, int4_at, int8_at, text_at
from hostkeeper_coordinator_store.writer import Tx
from hostkeeper_coordinator_store.writer_types import Halt


def _nibble(c: UInt8) -> UInt8:
    """The value of the hex digit `c`, as `encode(.., 'hex')` writes it (lower case)."""
    if c >= 97:
        return c - 87
    return c - 48


def _unhex(text: String) -> List[UInt8]:
    """The bytes the hex text `text` spells."""
    var digits = text.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i + 1 < len(digits):
        out.append(_nibble(digits[i]) * 16 + _nibble(digits[i + 1]))
        i += 2
    return out^


def read(mut session: Session, instance: String) raises Fail -> Rows:
    """The fleet's rows, read under the gate: the database's clock and the quiet time, the rows of hosts another instance
    than `instance` heard last, every bake, order and try."""
    var rows = Rows()
    var clock = session.query_one(
        "SELECT extract(epoch FROM now())::bigint, (SELECT until_unix FROM cluster_quiet WHERE id = 1)",
        List[PgValue](),
    )
    rows.now_unix = int8_at(clock, 0, 0)
    if not null_at(clock, 0, 1):
        rows.quiet_until = int8_at(clock, 0, 1)
    var params = List[PgValue]()
    params.append(PgValue.text(instance.copy()))
    var hosts = session.query(
        'SELECT host_id, "role", encode(beat, \'hex\'), seen_unix, sent_unix, "instance" FROM fleet_hosts '
        'WHERE "instance" <> $1',
        params^,
    )
    for i in range(hosts.__len__()):
        rows.hosts.append(
            HostRow(
                text_at(hosts, i, 0),
                text_at(hosts, i, 1),
                _unhex(text_at(hosts, i, 2)),
                int8_at(hosts, i, 3),
                int8_at(hosts, i, 4),
                text_at(hosts, i, 5),
            )
        )
    var bakes = session.query(
        'SELECT host_id, "service", "target", "beats", at_unix FROM fleet_bakes', List[PgValue]()
    )
    for i in range(bakes.__len__()):
        rows.bakes.append(
            BakeRow(
                text_at(bakes, i, 0),
                text_at(bakes, i, 1),
                text_at(bakes, i, 2),
                Int64(int4_at(bakes, i, 3)),
                int8_at(bakes, i, 4),
            )
        )
    var held = session.query(
        'SELECT host_id, "service", "target", uninstall_id, at_unix, "try" FROM fleet_orders', List[PgValue]()
    )
    for i in range(held.__len__()):
        var uninstall = Optional[String]()
        if not null_at(held, i, 3):
            uninstall = Optional[String](text_at(held, i, 3))
        rows.orders.append(
            OrderRow(
                text_at(held, i, 0),
                text_at(held, i, 1),
                text_at(held, i, 2),
                uninstall^,
                int8_at(held, i, 4),
                int8_at(held, i, 5),
            )
        )
    var tries = session.query('SELECT host_id, "service", "try" FROM fleet_tries', List[PgValue]())
    for i in range(tries.__len__()):
        rows.tries.append(TryRow(text_at(tries, i, 0), text_at(tries, i, 1), int8_at(tries, i, 2)))
    return rows^


def _moved(row: OrderRow) -> Halt:
    """What a write of the orders is refused with when a row is no longer as the decision read it."""
    return Halt.refuse(
        String("the order row of the host ")
        + row.host_id
        + " is not as this decision read it: nothing is ordered"
    )


def _key(row: OrderRow) -> List[PgValue]:
    var out = List[PgValue]()
    out.append(PgValue.text(row.host_id.copy()))
    out.append(PgValue.text(row.service.copy()))
    out.append(PgValue.text(row.target.copy()))
    out.append(PgValue.int8(row.at_unix))
    return out^


def _values(row: OrderRow) -> List[PgValue]:
    var out = List[PgValue]()
    out.append(PgValue.text(row.service.copy()))
    out.append(PgValue.text(row.target.copy()))
    out.append(Val.text_or_null(row.uninstall_id).param(Ty.TEXT))
    out.append(PgValue.int8(row.at_unix))
    out.append(PgValue.int8(row.order_try))
    return out^


def orders(mut tx: Tx, writes: Writes) raises Halt:
    """Writes the orders and tries of `writes`, each conditional on the rows as the decision read them: an ended order is
    deleted if it is still there (a beat may have freed it meanwhile, which only frees a slot); a replaced one is changed
    only if it is still as read, and a given one inserted only if its host holds none. The host's primary key is the backstop
    of one update at a time on a host: a second order is refused, and the decision with it.

    Raises `Halt`: a statement failed, or a row is no longer as read."""
    for ended in writes.ended:
        _ = tx.execute(
            'DELETE FROM fleet_orders WHERE host_id = $1 AND "service" = $2 AND "target" = $3 AND at_unix = $4',
            _key(ended),
        )
    for pair in writes.replaced:
        var params = _key(pair.read)
        params.extend(_values(pair.now))
        var changed = tx.execute(
            'UPDATE fleet_orders SET "service" = $5, "target" = $6, uninstall_id = $7, at_unix = $8, "try" = $9 '
            'WHERE host_id = $1 AND "service" = $2 AND "target" = $3 AND at_unix = $4',
            params^,
        )
        if changed != 1:
            raise _moved(pair.read)
    for given in writes.given:
        var params = List[PgValue]()
        params.append(PgValue.text(given.host_id.copy()))
        params.extend(_values(given))
        var inserted = tx.execute(
            'INSERT INTO fleet_orders (host_id, "service", "target", uninstall_id, at_unix, "try") '
            "VALUES ($1, $2, $3, $4, $5, $6) ON CONFLICT (host_id) DO NOTHING",
            params^,
        )
        if inserted != 1:
            raise _moved(given)
    for kept in writes.tries:
        var params = List[PgValue]()
        params.append(PgValue.text(kept.host_id.copy()))
        params.append(PgValue.text(kept.service.copy()))
        params.append(PgValue.int8(kept.order_try))
        _ = tx.execute(
            'INSERT INTO fleet_tries (host_id, "service", "try") VALUES ($1, $2, $3) '
            'ON CONFLICT (host_id, "service") '
            'DO UPDATE SET "try" = greatest(fleet_tries."try", excluded."try")',
            params^,
        )
