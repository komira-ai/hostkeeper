# =============================================================================
# service_health.mojo -- what the hosts say of their managed services' health, as the alerts `service_unhealthy` and
# `service_crash_loop` read it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/service_health.rs. The gRPC heartbeat of a host that is not retiring is heard after
# it is taken (`hear_services`): what it says of each service (its health, the health reason and body, how its units restarted,
# whether it is updating) is kept as the host's last word (`ServiceReports`, in memory: a restart forgets it until the next
# heartbeat, as the hosts' last health), and the second each service became unhealthy is kept in a store (`UnhealthyStore`), so
# that an unhealthy service is counted from the same second by every coordinator over one store, and by a restarted one. A service
# is written when it becomes unhealthy (the first second written stands) and removed when a heartbeat says it is anything else,
# or no longer lists it; a heartbeat that changes nothing writes nothing.
#
# A heartbeat in which the service is updating, or waits for its promotion, does not count as unhealthy: a rollout's own window is
# judged by its verdict, not by these alerts. The JSON route is frozen: a heartbeat over it is not heard here, and its host raises
# neither alert.
#
# Differences from the Rust: the store is a trait that `hear_services_in` is generic over (`hear_services` uses the coordinator's
# own `MemoryUnhealthy`); the stores over a state file and over the database are the files' and the database's steps, which take
# the same contract (`conformance` of testing_service_health.mojo) and are not held by the coordinator type, whose only parameter
# is its backend; the facts an observation reads of the words (`health_facts`) and the alerts are step H12's. This file holds the
# types and the stores; `hear_services` is service_health_hear.mojo's, which the coordinator type does not import.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_coordinator_store.ordered import OrderedMap


def _same_restarts(a: Optional[ServiceRestarts], b: Optional[ServiceRestarts]) -> Bool:
    if not a or not b:
        return Bool(a) == Bool(b)
    return (
        a.value().count == b.value().count
        and a.value().recent == b.value().recent
        and a.value().last_result == b.value().last_result
        and a.value().exit_status == b.value().exit_status
    )


struct ServiceSaid(Copyable, Equatable, Movable, Writable):
    """What a host's last heartbeat said of one service."""

    var health: Int
    """Its health: the number of the proto's `Health`."""
    var reason: Optional[String]
    """The observer's reason token for it (`health_url_status`); none when it gave none."""
    var body: Optional[String]
    """The first bytes of its health URL's reply when it was not 2xx; none when there was none."""
    var restarts: Optional[ServiceRestarts]
    """How its units restarted; none where the service manager gives no count."""
    var moving: Bool
    """Whether it is updating or waits for its promotion."""

    def __init__(
        out self,
        health: Int,
        var reason: Optional[String],
        var body: Optional[String],
        var restarts: Optional[ServiceRestarts],
        moving: Bool,
    ):
        self.health = health
        self.reason = reason^
        self.body = body^
        self.restarts = restarts^
        self.moving = moving

    @staticmethod
    def of(beat: ProtoServiceBeat) -> Self:
        """What `beat` says of its service."""
        return Self(
            beat.health.value,
            beat.health_reason.copy(),
            beat.health_body.copy(),
            beat.restarts.copy(),
            Bool(beat.updating) or beat.promotion_pending,
        )

    def counts_unhealthy(self) -> Bool:
        """Whether it counts as unhealthy: its health is `unhealthy` and it is neither updating nor waiting for its promotion."""
        return self.health == ProtoHealth.HEALTH_UNHEALTHY and not self.moving

    def __eq__(self, other: Self) -> Bool:
        return (
            self.health == other.health
            and self.reason == other.reason
            and self.body == other.body
            and _same_restarts(self.restarts, other.restarts)
            and self.moving == other.moving
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ServiceSaid(health ", self.health, ", moving ", self.moving, ")")


comptime Services = OrderedMap[ServiceSaid]
"""What a host said of each service, by service name."""


struct ReportsCell(Movable):
    var mutex: SpinMutex
    var held: OrderedMap[Services]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.held = OrderedMap[Services]()


struct ServiceReports(Copyable, Movable):
    """The last word of each host of its services, in memory, by host id. Copies share the words."""

    var _cell: ArcPointer[ReportsCell]

    def __init__(out self):
        self._cell = ArcPointer[ReportsCell](ReportsCell())

    def all(self) -> OrderedMap[Services]:
        """The last word of every host that sent one."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.copy()
        self._cell[].mutex.unlock()
        return out^

    def note(self, host: String, var services: Services):
        """Keeps `services` as the last word of `host`."""
        self._cell[].mutex.lock()
        _ = self._cell[].held.insert(host, services^)
        self._cell[].mutex.unlock()

    def forget(self, host: String):
        """Forgets the word of `host`, which is gone."""
        self._cell[].mutex.lock()
        _ = self._cell[].held.remove(host)
        self._cell[].mutex.unlock()


comptime Since = OrderedMap[OrderedMap[UInt64]]
"""When each service of each host became unhealthy, unix seconds: by host id, then by service."""


struct UnhealthyError(Copyable, Movable, Writable):
    """Why a store of the seconds could not be read or written."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait UnhealthyStore:
    """Where a coordinator keeps when each service of each host became unhealthy."""

    def of_host(self, host: String) raises UnhealthyError -> OrderedMap[UInt64]:
        """When each service of `host` became unhealthy, by service; empty when none is."""
        ...

    def all(self) raises UnhealthyError -> Since:
        """Every host's, by host id."""
        ...

    def begin(self, host: String, service: String, since: UInt64) raises UnhealthyError:
        """Notes that `service` of `host` became unhealthy at `since`, unless the store holds a second for it already: that one
        stands. A store that cannot be written holds what it held."""
        ...

    def end(self, host: String, service: String) raises UnhealthyError:
        """Notes that `service` of `host` is no longer unhealthy; nothing for one it holds no second for."""
        ...


struct UnhealthyCell(Movable):
    var mutex: SpinMutex
    var held: Since

    def __init__(out self):
        self.mutex = SpinMutex()
        self.held = Since()


struct MemoryUnhealthy(Copyable, Movable, UnhealthyStore):
    """The seconds in memory: a coordinator with no state file and no database, and every test. Copies share the seconds."""

    var _cell: ArcPointer[UnhealthyCell]

    def __init__(out self):
        self._cell = ArcPointer[UnhealthyCell](UnhealthyCell())

    def of_host(self, host: String) raises UnhealthyError -> OrderedMap[UInt64]:
        self._cell[].mutex.lock()
        var out = self._cell[].held.get(host).or_else(OrderedMap[UInt64]())
        self._cell[].mutex.unlock()
        return out^

    def all(self) raises UnhealthyError -> Since:
        self._cell[].mutex.lock()
        var out = self._cell[].held.copy()
        self._cell[].mutex.unlock()
        return out^

    def begin(self, host: String, service: String, since: UInt64) raises UnhealthyError:
        self._cell[].mutex.lock()
        var services = self._cell[].held.get(host).or_else(OrderedMap[UInt64]())
        if not services.contains(service):
            _ = services.insert(service, since)
        _ = self._cell[].held.insert(host, services^)
        self._cell[].mutex.unlock()

    def end(self, host: String, service: String) raises UnhealthyError:
        self._cell[].mutex.lock()
        var found = self._cell[].held.get(host)
        if found:
            var services = found.take()
            _ = services.remove(service)
            if services.is_empty():
                _ = self._cell[].held.remove(host)
            else:
                _ = self._cell[].held.insert(host, services^)
        self._cell[].mutex.unlock()


struct ServiceHealth(Movable):
    """What the coordinator keeps of the hosts' services for their alerts."""

    var reports: ServiceReports
    """The last word of each host of its services."""
    var unhealthy: MemoryUnhealthy
    """When each service became unhealthy."""

    def __init__(out self):
        """Nothing heard, the seconds in memory."""
        self.reports = ServiceReports()
        self.unhealthy = MemoryUnhealthy()
