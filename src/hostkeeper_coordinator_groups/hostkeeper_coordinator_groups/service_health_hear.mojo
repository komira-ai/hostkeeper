# =============================================================================
# service_health_hear.mojo -- `hear_services`: what the gRPC heartbeat of a host says of its services, kept and written to the
# store of the seconds.
# =============================================================================
#
# The port of `Coordinator::hear_services` and `sync_unhealthy` of crates/hostkeeper-coordinator/src/service_health.rs: the types
# and stores they read are service_health.mojo's. Differences from the Rust: `hear_services_in` is generic over the store, so a
# test can give it one that fails.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_wire import Identity

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.service_health import ServiceSaid, Services, UnhealthyStore


def hear_services[B: Backend](c: Coordinator[B], who: Identity, services: List[ProtoServiceBeat]):
    """`hear_services_in` the coordinator's own store of the seconds."""
    hear_services_in(c, c.service_health.unhealthy, who, services)


def hear_services_in[
    B: Backend, U: UnhealthyStore
](c: Coordinator[B], store: U, who: Identity, services: List[ProtoServiceBeat]):
    """Hears what the gRPC heartbeat of `who` says of its services (`services`): keeps it as the host's last word, and writes to
    `store` each service that became unhealthy and removes each that is no longer, read against what the store holds of the host.
    A store that cannot be read or written is logged, and the next heartbeat tries again."""
    var host = who.host_id.as_str()
    var heard = Services()
    for i in range(len(services)):
        _ = heard.insert(services[i].name, ServiceSaid.of(services[i]))
    _sync_unhealthy(c, store, host, heard)
    c.service_health.reports.note(host, heard^)


def _sync_unhealthy[
    B: Backend, U: UnhealthyStore
](c: Coordinator[B], store: U, host: String, heard: Services):
    """Brings the store's seconds of `host` in line with `heard`."""
    var held: OrderedMap[UInt64]
    try:
        held = store.of_host(host)
    except why:
        warn["when a host's services became unhealthy could not be read", "hostkeeper_coordinator_groups.service_health_hear"](
            Field("host_id", ArgStr(host.copy())), Field("why", ArgStr(String(why)))
        )
        return
    var now = UInt64(max(c.core.ops.unix_now(), 0))
    for i in range(len(heard)):
        var service = heard.key_at(i)
        if heard.value_at(i).counts_unhealthy() and not held.contains(service):
            try:
                store.begin(host, service, now)
            except why:
                warn["that a service became unhealthy could not be written", "hostkeeper_coordinator_groups.service_health_hear"](
                    Field("host_id", ArgStr(host.copy())),
                    Field("service", ArgStr(service.copy())),
                    Field("why", ArgStr(String(why))),
                )
    for i in range(len(held)):
        var service = held.key_at(i)
        var said = heard.get(service)
        var unhealthy = Bool(said) and said.value().counts_unhealthy()
        if not unhealthy:
            try:
                store.end(host, service)
            except why:
                warn["that a service is no longer unhealthy could not be written", "hostkeeper_coordinator_groups.service_health_hear"](
                    Field("host_id", ArgStr(host.copy())),
                    Field("service", ArgStr(service.copy())),
                    Field("why", ArgStr(String(why))),
                )
