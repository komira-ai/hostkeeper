# =============================================================================
# silent.mojo -- a host silent in the middle of an update: the word and the orders that hold nothing any more.
# =============================================================================
#
# The port of `silent_updates` of crates/hostkeeper-coordinator/src/silent.rs and `Fleet::lost_orders` of fleet_orders.rs.
# The bound itself (`SILENT_UPDATE_AFTER`, an hour) and `Host.is_lost`, `is_updating`, `is_promoting`, `holds_slot_at` and
# `failed_unhealthy` are hostkeeper_decide's (consts.mojo, host.mojo).
#
# A host that died, or lost its route to the coordinator, while its last heartbeat said it was updating (or waiting for its
# promotion), or after it was ordered, would keep its service's rollout live and its update slot for as long as it stays
# silent. So that word, and that order, count only while the host has been silent for less than `SILENT_UPDATE_AFTER`:
# from then on the host holds no update slot and no rollout place for it, and `silent_updates` names the host, the service
# and the version. Nothing of the host is forgotten and nothing is sent to it.
#
# Differences from the Rust: `silent_updates` answers data (`SilentUpdate`), not the `Alert` the Rust builds: the text of
# the alert is the alerts' step's (H12), which writes it from `service`, `node_id`, `version` and `silent_secs` and which of
# the two words (`REPORTED` or `ORDERED`) it was; times are whole seconds.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_decide.consts import ORDER_AGE, SILENT_UPDATE_AFTER, sat_sub
from hostkeeper_decide.fleet import Fleet, id_of
from hostkeeper_decide.ordered import SSet, pair_first, pair_second


struct SilentUpdate(Copyable, Equatable, Movable, Writable):
    """A host silent for `SILENT_UPDATE_AFTER` or more whose last word of an update, or whose order of one, still stands."""

    comptime REPORTED = 0
    """Its last word of the service was an update running, or its promotion pending."""
    comptime ORDERED = 1
    """It was ordered an update of the service and never reported it."""

    var service: String
    """The service the update was of."""
    var node_id: String
    """The host."""
    var version: String
    """The update's target, or, for a promotion, the version the host runs."""
    var silent_secs: Int
    """How long the host has been silent."""
    var said: Int
    """`REPORTED` or `ORDERED`."""

    def __init__(out self, var service: String, var node_id: String, var version: String, silent_secs: Int, said: Int):
        self.service = service^
        self.node_id = node_id^
        self.version = version^
        self.silent_secs = silent_secs
        self.said = said

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.node_id == other.node_id
            and self.version == other.version
            and self.silent_secs == other.silent_secs
            and self.said == other.said
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.node_id, " ", self.service, " ", self.version, " silent ", self.silent_secs, " s")


struct LostOrder(Copyable, Movable):
    """An order kept for a host silent for `SILENT_UPDATE_AFTER` or more, which holds nothing."""

    var id: HostId
    """The host."""
    var version: Version
    """The version ordered (for an uninstall, the version the host ran)."""
    var silent: Int
    """How long the host has been silent."""

    def __init__(out self, var id: HostId, var version: Version, silent: Int):
        self.id = id^
        self.version = version^
        self.silent = silent


def lost_orders(fleet: Fleet, service: String, now: Int) -> List[LostOrder]:
    """The orders of `service` kept for a host that has been silent for `SILENT_UPDATE_AFTER` or more at `now`, so they
    hold nothing: each host, the version ordered and how long the host has been silent. An order younger than `ORDER_AGE`
    is not one, and nor is that of a host never heard of."""
    var out = List[LostOrder]()
    var orders = fleet.orders()
    for i in range(len(orders)):
        if pair_second(orders.key_at(i)) != service:
            continue
        var order = orders.value_at(i).copy()
        if sat_sub(now, order.at) < ORDER_AGE:
            continue
        var id = id_of(pair_first(orders.key_at(i)))
        var silent = fleet.silence(id, now)
        if silent and silent.value() >= SILENT_UPDATE_AFTER:
            out.append(LostOrder(id^, order.target.copy(), silent.value()))
    return out^


def silent_updates(fleet: Fleet, packages: SSet, now: Int) -> List[SilentUpdate]:
    """Each host of a service of `packages`, counted by the service or not, whose last word of it is an update running or
    its promotion pending and that has been silent for `SILENT_UPDATE_AFTER` or more at `now`, and each host silent as long
    since it was ordered an update of the service and did not report it. The version is the update's target, or, for a
    promotion, the version the host runs. It stands until the host heartbeats again, or the fleet forgets its word of the
    service or its order. A host's order ends at its first beat that says it is updating, so a host is named by its last
    word or by its order, never by both."""
    var out = List[SilentUpdate]()
    for p in range(len(packages)):
        var name = packages.key_at(p)
        var heard = fleet.occupants_of(name)
        for i in range(len(heard)):
            var host = heard[i].host.copy()
            var version = String()
            if host.beat.updating:
                version = String(host.beat.updating.value().as_str())
            elif host.beat.promotion_pending:
                version = String(host.beat.version.as_str())
            else:
                continue
            if not host.is_lost(now):
                continue
            out.append(SilentUpdate(name.copy(), heard[i].id.as_str(), version^, sat_sub(now, host.seen), SilentUpdate.REPORTED))
        var lost = lost_orders(fleet, name, now)
        for i in range(len(lost)):
            out.append(SilentUpdate(name.copy(), lost[i].id.as_str(), String(lost[i].version.as_str()), lost[i].silent, SilentUpdate.ORDERED))
    return out^
