# =============================================================================
# shared.mojo -- the fleet in memory as a cache of the fleet's rows.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/fleet_shared.rs (docs/design/coordinator-multi-instance.md, sections 5.1 to
# 5.3): what a heartbeat's decision, under the rollout gate, takes in from the rows before it decides (`take_rows`), and
# the orders it writes back when it is done (`writes_since`). Over a backend other coordinators share, the rows are what
# every decision reads: the orders that hold a slot (whichever coordinator gave them), the bakes, the tries no longer
# outstanding and the quiet time after a gap in the beats. The fleet in memory takes them in place of its own, so the pure
# decision code reads the fleet as the rows have it. Times are the database's in the rows and the coordinator's clock in
# memory: a row's time is placed as far before `now` as it is before the database's clock when the rows were read, and
# back again.
#
# The functions take the `Fleet` of hostkeeper_decide and the `Shared` that is kept beside it (fleet_state.mojo holds both).
#
# Differences from the Rust:
# - the rows' quiet time is kept in the `Fleet` itself (`set_quiet_until`), where `is_quiet` reads it, and not in `Shared`;
# - times are whole seconds, and the maps are `SMap`s keyed by `pair_key(host id, service)`.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.decision import BakeRow, OrderRow, Replaced, Rows, TryRow, Writes

from hostkeeper_decide.bake import Bake
from hostkeeper_decide.book import Order
from hostkeeper_decide.consts import DOWN_AFTER, ORDER_AGE, sat_add, sat_sub
from hostkeeper_decide.fleet import Fleet, id_of
from hostkeeper_decide.ordered import SMap, pair_first, pair_key, pair_second

comptime _U32_MAX: Int64 = 4_294_967_295


struct Folded(Copyable, Movable):
    """The row of a host another coordinator heard, as this fleet took it in."""

    var seen_unix: Int64
    var sent_unix: Int64
    var by: String

    def __init__(out self, seen_unix: Int64, sent_unix: Int64, var by: String):
        self.seen_unix = seen_unix
        self.sent_unix = sent_unix
        self.by = by^

    def same(self, seen_unix: Int64, sent_unix: Int64, by: String) -> Bool:
        return self.seen_unix == seen_unix and self.sent_unix == sent_unix and self.by == by


struct Shared(Copyable, Movable):
    """What the fleet keeps of the rows besides its maps."""

    var folded: SMap[Folded]
    """The row of each host another coordinator heard that this fleet took in, as it was: a row not changed since is not
    taken in again."""
    var dropped: SMap[Int]
    """The orders memory dropped of each host and service (`pair_key(host id, service)`), and when: an operator abandoned
    the host, or it retired. A row of one given by then is not taken in, so the next decision ends it; a mark goes once no
    row of its host and service is read."""

    def __init__(out self):
        self.folded = SMap[Folded]()
        self.dropped = SMap[Int]()


def placed(unix: Int64, now: Int, now_unix: Int64) -> Int:
    """`unix`, a time of the database's clock, placed on the coordinator's clock: `now_unix` is the database's `now`."""
    var ahead = 0
    var behind = 0
    if unix > now_unix:
        ahead = _secs(unix - now_unix)
    if now_unix > unix:
        behind = _secs(now_unix - unix)
    return sat_sub(sat_add(now, ahead), behind)


def unplaced(at: Int, now: Int, now_unix: Int64) -> Int64:
    """`at`, a time of the coordinator's clock, back on the database's: `now_unix` is the database's `now`."""
    return now_unix - Int64(sat_sub(now, at))


def _secs(span: Int64) -> Int:
    """A whole number of seconds as an `Int`: one past `Int.MAX` is `Int.MAX`."""
    if span > Int64(Int.max):
        return Int.max
    return Int(span)


def _try_of(order_try: Int64) -> UInt64:
    """The try of a row: a negative one is 0 (`u64::try_from(order_try).unwrap_or(0)`)."""
    if order_try < 0:
        return 0
    return UInt64(order_try)


def _try_row(order_try: UInt64) -> Int64:
    """The try as a row keeps it, at most `Int64.MAX`."""
    if order_try > UInt64(Int64.max):
        return Int64.max
    return Int64(order_try)


def _host(text: String) -> Optional[HostId]:
    """The host id `text` is, if it is one."""
    try:
        return Optional[HostId](HostId.parse(text))
    except:
        return Optional[HostId]()


def _version(text: String) -> Optional[Version]:
    """The version `text` is, if it is one."""
    try:
        return Optional[Version](Version.parse(text))
    except:
        return Optional[Version]()


def take_rows(mut fleet: Fleet, mut shared: Shared, rows: Rows, now: Int) -> List[OrderRow]:
    """Takes in `rows`, read under the gate at `now`: the orders, bakes and quiet time become the rows', and the tries no
    longer outstanding the highest of memory's and the rows'. An order memory held that the rows do not is no longer
    outstanding: its try is kept as one the next order numbers past. A row that cannot be read (a host id or a version this
    build cannot parse) is left out; the order rows it kept are answered, the only ones a decision may write back over
    (`writes_since`): a row a newer release wrote is never ended by it."""
    var orders = SMap[Order]()
    var kept = List[OrderRow]()
    for i in range(len(rows.orders)):
        var row = rows.orders[i].copy()
        var host = _host(row.host_id)
        var target = _version(row.target)
        if not host or not target:
            continue
        var order = Order(
            target.take(),
            placed(row.at_unix, now, rows.now_unix),
            row.uninstall_id.copy(),
            _try_of(row.order_try),
        )
        kept.append(row.copy())
        var key = pair_key(host.value().as_str(), row.service)
        var by = shared.dropped.get(key)
        if by and order.at <= by.value():
            continue
        orders.put(key, order^)
    var marks = shared.dropped.keys()
    for i in range(len(marks)):
        var still = False
        for j in range(len(kept)):
            if kept[j].host_id == pair_first(marks[i]) and kept[j].service == pair_second(marks[i]):
                still = True
                break
        if not still:
            _ = shared.dropped.remove(marks[i])
    var before = fleet.orders()
    for i in range(len(before)):
        if not orders.contains(before.key_at(i)):
            var key = before.key_at(i)
            fleet.keep_sent(pair_second(key), id_of(pair_first(key)), before.value_at(i).order_try)
    fleet.set_orders(orders^)
    fleet.clear_bakes()
    for i in range(len(rows.bakes)):
        var row = rows.bakes[i].copy()
        var host = _host(row.host_id)
        var target = _version(row.target)
        if not host or not target:
            continue
        var beats = row.beats
        if beats < 0 or beats > _U32_MAX:
            beats = _U32_MAX
        fleet.put_bake(row.service, host.value().copy(), Bake(target.take(), Int(beats), placed(row.at_unix, now, rows.now_unix)))
    for i in range(len(rows.tries)):
        var row = rows.tries[i].copy()
        var host = _host(row.host_id)
        if not host:
            continue
        fleet.keep_sent(row.service, host.value().copy(), _try_of(row.order_try))
    fleet.set_quiet_until(Optional[Int](placed(rows.quiet_until, now, rows.now_unix)))
    return kept^


def row_is_new(mut shared: Shared, host: String, seen_unix: Int64, sent_unix: Int64, by: String) -> Bool:
    """Whether the row of `host`, which another coordinator heard, changed since this fleet took it in; it is noted as
    taken in."""
    var known = shared.folded.get(host)
    var same = Bool(known) and known.value().same(seen_unix, sent_unix, by)
    shared.folded.put(host, Folded(seen_unix, sent_unix, by.copy()))
    return not same


def drop_orders(fleet: Fleet, mut shared: Shared, keys: List[String], now: Int):
    """Notes that the orders of `keys` (`pair_key(host id, service)`), which memory drops at `now`, end in the rows too, once
    the rows were read (over a store other coordinators share): the next take of the rows leaves out a row of each given by
    `now`, and that decision ends it. Without it the next take would put the order back, and the order of a silent host
    would hold its slot for ever, and its alert stand."""
    if not fleet.quiet_until():
        return
    for i in range(len(keys)):
        shared.dropped.put(keys[i], now)


def order_kept(fleet: Fleet, id: HostId, order: Order, now: Int) -> Bool:
    """Whether `order`, given to the host `id`, is kept at `now`: given within `ORDER_AGE`, or given before while the host
    has not heartbeated within `DOWN_AFTER`, whatever the silence. A kept order holds the slot only while the fleet's
    `order_holds` says so."""
    if sat_sub(now, order.at) < ORDER_AGE:
        return True
    var silent = fleet.silence(id, now)
    return Bool(silent) and silent.value() >= DOWN_AFTER


def _row_of(host: String, service: String, order: Order, at_unix: Int64) -> OrderRow:
    return OrderRow(
        host, service, order.target.as_str(), order.uninstall.copy(), at_unix, _try_row(order.order_try)
    )


def writes_since(
    fleet: Fleet, seen_rows: List[OrderRow], sent: SMap[UInt64], now: Int, now_unix: Int64
) -> Writes:
    """What a decision writes back of the orders and tries: the difference between `seen_rows` (the rows of `fleet_orders` it
    read at `now_unix`) and the orders memory holds at `now` that are still kept (`order_kept`: an order of a host silent
    past the bound holds nothing but is kept until it beats), and the tries memory raised above `sent` (those it held when
    it took the rows in). An order read that memory no longer holds ends, and its try is kept."""
    # A row's time placed before the coordinator's start is its start: written back, it keeps the row's own time, so an
    # order is never made younger by the round trip.
    var held = List[OrderRow]()
    var orders = fleet.orders()
    for i in range(len(orders)):
        var key = orders.key_at(i)
        var host = pair_first(key)
        var service = pair_second(key)
        var order = orders.value_at(i)
        if not order_kept(fleet, id_of(host), order, now):
            continue
        var at_unix = unplaced(order.at, now, now_unix)
        for j in range(len(seen_rows)):
            if seen_rows[j].host_id == host and seen_rows[j].service == service:
                if placed(seen_rows[j].at_unix, now, now_unix) == order.at:
                    at_unix = seen_rows[j].at_unix
                break
        held.append(_row_of(host, service, order, at_unix))
    var writes = Writes()
    var left = List[Bool]()
    for _ in range(len(held)):
        left.append(True)
    for i in range(len(seen_rows)):
        var was = seen_rows[i].copy()
        var at = -1
        for j in range(len(held)):
            if left[j] and held[j].host_id == was.host_id and held[j].service == was.service:
                at = j
                break
        if at < 0:
            for j in range(len(held)):
                if left[j] and held[j].host_id == was.host_id:
                    at = j
                    break
        if at >= 0:
            left[at] = False
            if held[at] != was:
                writes.replaced.append(Replaced(was^, held[at].copy()))
        else:
            writes.tries.append(TryRow(was.host_id.copy(), was.service.copy(), was.order_try))
            writes.ended.append(was^)
    # A second order of one host is written too, and refused by the host's key: one update at a time on a host.
    for j in range(len(held)):
        if left[j]:
            writes.given.append(held[j].copy())
    var now_sent = fleet.sent_tries()
    for i in range(len(now_sent)):
        var key = now_sent.key_at(i)
        var then = sent.get(key)
        if not then or then.value() != now_sent.value_at(i):
            writes.tries.append(TryRow(pair_first(key), pair_second(key), _try_row(now_sent.value_at(i))))
    return writes^
