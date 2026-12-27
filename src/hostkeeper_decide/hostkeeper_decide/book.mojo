# =============================================================================
# book.mojo -- the orders the coordinator gave, and the tries heard and sent.
# =============================================================================
#
# The orders, the highest try heard of each host and service, and the highest try of the orders no
# longer outstanding, as kept in crates/hostkeeper-coordinator/src/fleet.rs (`Order`, `orders`,
# `tries`, `sent`, `next_try`, `order_try`, `no_longer_outstanding`). Whether an order still holds its
# slot depends on how long its host has been silent, which the fleet knows: that is `Fleet.order_holds`.
# Every key is `pair_key(host id, service)`.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_decide.consts import ORDER_AGE, sat_sub
from hostkeeper_decide.ordered import SMap


def _next(order_try: UInt64) -> UInt64:
    """One past `order_try`, at most `UInt64.MAX`: `u64::saturating_add(1)`."""
    if order_try == UInt64.MAX:
        return order_try
    return order_try + 1


struct Order(Copyable, Movable):
    """An order the coordinator gave a host (fleet.rs `Order`)."""

    var target: Version
    """The version ordered: for an uninstall, the version the host runs."""
    var at: Int
    """When it was given."""
    var uninstall: Optional[String]
    """The order id of an uninstall; none for an update or an install."""
    var order_try: UInt64
    """The try the order carries."""

    def __init__(out self, var target: Version, at: Int, var uninstall: Optional[String], order_try: UInt64):
        self.target = target^
        self.at = at
        self.uninstall = uninstall^
        self.order_try = order_try


struct OrderBook(Copyable, Movable):
    """The orders given, the highest try heard and the highest try sent, each by `pair_key(host id, service)`."""

    var orders: SMap[Order]
    """The orders standing or aged out, not yet ended."""
    var tries: SMap[UInt64]
    """The highest try heard."""
    var sent: SMap[UInt64]
    """The highest try of the orders that are no longer outstanding."""

    def __init__(out self):
        self.orders = SMap[Order]()
        self.tries = SMap[UInt64]()
        self.sent = SMap[UInt64]()

    def no_longer_outstanding(mut self, key: String, order_try: UInt64):
        """Notes that the order of the try `order_try` is no longer outstanding."""
        var given = self.sent.get(key)
        if not given or given.value() < order_try:
            self.sent.put(key, order_try)

    def hear(mut self, key: String, order_try: UInt64):
        """Notes that the host said it holds the try `order_try`; the highest stands."""
        var highest = self.tries.get(key)
        if not highest or highest.value() < order_try:
            self.tries.put(key, order_try)

    def next_try(self, key: String) -> UInt64:
        """The try the next order carries: one past the highest heard or sent."""
        var heard = self.tries.get(key).or_else(0)
        var given = self.sent.get(key).or_else(0)
        if given > heard:
            heard = given
        return _next(heard)

    def order_try(self, key: String, target: Version, uninstall: Bool, now: Int) -> UInt64:
        """The try an order of `target` carries now: the standing identical order's, when it is still young and above
        everything heard; else one past the highest heard or sent, and past the standing order's."""
        var heard = self.tries.get(key).or_else(0)
        var next = self.next_try(key)
        var held = self.orders.get(key)
        if not held:
            return next
        var order = held.value().copy()
        if (
            order.target == target
            and Bool(order.uninstall) == uninstall
            and sat_sub(now, order.at) < ORDER_AGE
            and order.order_try > heard
        ):
            return order.order_try
        var past = _next(order.order_try)
        if past > next:
            return past
        return next
