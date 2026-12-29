# =============================================================================
# host_names.mojo -- a host id as the store spells it and as the heartbeat path spells it.
# =============================================================================
#
# Two host id types exist (docs/design/mojo-hostkeeper.md, step H10): `hostkeeper_enrollment.names.HostId` ("store"), what
# every store signature takes and a certificate's subject names, and `hostkeeper_wire.names.HostId` ("wire"), what the
# heartbeat route knows and what `Identity` carries. The two grammars are one (a DNS label), so every id the wire reads is
# one the store reads and the other way round (`store_host` in crates/hostkeeper-coordinator/src/enrollment/mod.rs).
# Both conversions go through the text. They live below `enrollment` and are re-exported by `identity`.
# =============================================================================

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_enrollment.names import HostId
from hostkeeper_wire.names import HostId as WireHostId


def store_host(host: WireHostId) -> Optional[HostId]:
    """The store's spelling of the wire's `host`; None when the store would not read it (which cannot happen: the grammars are
    one)."""
    try:
        return Optional[HostId](HostId.parse(host.as_str()))
    except:
        return Optional[HostId]()


def to_store_host(host: WireHostId) raises RpcError -> HostId:
    """The store's spelling of the wire's `host`. `RpcError.internal()` on the impossible: the grammars are one."""
    var found = store_host(host)
    if not found:
        raise RpcError.internal()
    return found.take()


def to_wire_host(host: HostId) raises RpcError -> WireHostId:
    """The wire's spelling of the store's `host`. `RpcError.internal()` on the impossible: the grammars are one."""
    try:
        return WireHostId.parse(host.as_str())
    except:
        raise RpcError.internal()
