# =============================================================================
# order_terms.mojo -- the terms of the update the coordinator orders: the order id, the try and the package.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/order_terms.rs. The order id names the update (the service and the version,
# so the same everywhere and across restarts), the try numbers the attempts of it, and the package digest and the digest of
# the release index pin what the daemon installs. The JSON answer carries the terms in its fields; the typed answer carries
# them in an `Update` order (`typed`).
#
# Differences from the Rust: `terms` takes the registered package as its two digests (the registry's `Package` is two
# values); `typed` takes the reply, the terms and the entry picked, and answers the `Order` of orders.mojo.
# =============================================================================

from hostkeeper_proto.release import Target
from hostkeeper_wire import OrderId, PackageDigest, ServiceReply, Version

from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.releases import sha256_hex


struct Terms(Copyable, Movable):
    """What an order of an update carries beside the version."""

    var order_id: OrderId
    """The id of the order."""
    var order_try: UInt64
    """The try of the order."""
    var package_digest: PackageDigest
    """The package digest CI registered for the version."""
    var index_digest: Optional[Digest]
    """The digest of the release index CI registered with it, if any."""

    def __init__(out self, var order_id: OrderId, order_try: UInt64, var package_digest: PackageDigest, var index_digest: Optional[Digest]):
        self.order_id = order_id^
        self.order_try = order_try
        self.package_digest = package_digest^
        self.index_digest = index_digest^


def order_id_text(service: String, version: Version) -> String:
    """The id of the order that updates `service` to `version`: `update-` and the first 32 hex digits of the SHA-256 of
    `<service>\\n<version>`. The same everywhere and across restarts."""
    var text = String(service, "\n", version.as_str())
    var bytes = List[UInt8]()
    for byte in text.as_bytes():
        bytes.append(byte)
    var hash = sha256_hex(bytes)
    return "update-" + String(hash[byte=0:32])


def terms(
    service: String, version: Version, package_digest: Digest, index_digest: Optional[Digest], order_try: UInt64
) -> Optional[Terms]:
    """The terms of the order that updates `service` to `version` at `order_try` for the registered package, when the id and
    the digest keep the wire's grammar."""
    var id = OrderId.parse(order_id_text(service, version))
    var digest = PackageDigest.parse(package_digest.as_str())
    if not id or not digest:
        return Optional[Terms]()
    return Optional[Terms](Terms(id.take(), order_try, digest.take(), index_digest.copy()))


def typed(reply: ServiceReply, terms: Optional[Terms], var target: Optional[Target]) -> Optional[Order]:
    """The typed `Update` order the reply and the terms make, when the reply names a service and there are terms: none
    otherwise."""
    if not reply.is_update() or not reply.service() or not terms:
        return Optional[Order]()
    var held = terms.value().copy()
    var index = Optional[String]()
    if held.index_digest:
        index = Optional[String](held.index_digest.value().as_str())
    return Optional[Order](
        Order.update(
            reply.service().value(),
            reply.version().value().copy(),
            held.package_digest.as_str(),
            index^,
            held.order_id.as_str(),
            held.order_try,
            target^,
        )
    )
