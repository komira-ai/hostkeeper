# =============================================================================
# testing_service_health.mojo -- what the tests of the services' health share.
# =============================================================================
#
# The port of what crates/hostkeeper-coordinator/src/service_health_tests.rs offers the tests of other stores of the seconds: the
# contract every store keeps (`conformance`), a store whose reads and writes fail while a test says so (`Failing`), and the beats
# of the incident's job agent. It is a public module, since a test file cannot import a sibling test file.
#
# Differences from the Rust: `conformance` takes the store as it is now and the store started again twice (the Rust asks its
# `Subject` for a restart each time), since a trait cannot name the store a subject answers with.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.host_health import ServiceRestarts

from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_fleet.testing import service_beat

from hostkeeper_coordinator_groups.service_health import MemoryUnhealthy, Since, UnhealthyError, UnhealthyStore


def held_text(held: OrderedMap[UInt64]) -> String:
    """The seconds of one host as `service=second;`, in service order."""
    var out = String()
    for i in range(len(held)):
        out += held.key_at(i) + "=" + String(held.value_at(i)) + ";"
    return out^


def since_text(since: Since) -> String:
    """Every host's seconds as `host:service=second;...|`, in host order."""
    var out = String()
    for i in range(len(since)):
        out += since.key_at(i) + ":" + held_text(since.value_at(i)) + "|"
    return out^


def conformance[S: UnhealthyStore](live: S, restarted: S, restarted_again: S) raises:
    """The contract every store of the seconds keeps: empty at first; a beginning kept, a second beginning of the same service
    leaving the first second; hosts and services keyed byte by byte; an end of the one service alone, and of one it holds nothing
    of changing nothing; every host in `all`; and all of it kept across a restart, which takes a new beginning. `restarted` is
    the store started again after the ends, `restarted_again` started again after the beginning made through `restarted`."""
    assert_equal(since_text(live.all()), "")
    assert_equal(held_text(live.of_host("host-a")), "")
    live.begin("host-a", "js-agent", 100)
    live.begin("host-a", "js-agent", 200)
    live.begin("host-a", "tierstore", 300)
    live.begin("host-A", "js-agent", 400)
    live.begin("host-b", "JS-agent", 500)
    assert_equal(held_text(live.of_host("host-a")), "js-agent=100;tierstore=300;")
    live.end("host-a", "tierstore")
    live.end("host-a", "nothing")
    live.end("host-z", "js-agent")
    live.end("host-b", "JS-agent")
    var expected = "host-A:js-agent=400;|host-a:js-agent=100;|"
    assert_equal(since_text(live.all()), expected)
    assert_equal(since_text(restarted.all()), expected)
    restarted.begin("host-c", "js-agent", 600)
    assert_equal(held_text(restarted_again.of_host("host-c")), "js-agent=600;")


struct FailingCell(Movable):
    var held: MemoryUnhealthy
    var reads: Bool
    var writes: Bool

    def __init__(out self):
        self.held = MemoryUnhealthy()
        self.reads = False
        self.writes = False


struct Failing(Copyable, Movable, UnhealthyStore):
    """A store whose reads and writes fail while a test says so, over a memory store. Copies share the store."""

    var _cell: ArcPointer[FailingCell]

    def __init__(out self):
        self._cell = ArcPointer[FailingCell](FailingCell())

    def fail_reads(self, on: Bool):
        self._cell[].reads = on

    def fail_writes(self, on: Bool):
        self._cell[].writes = on

    def of_host(self, host: String) raises UnhealthyError -> OrderedMap[UInt64]:
        if self._cell[].reads:
            raise UnhealthyError("unreadable")
        return self._cell[].held.of_host(host)

    def all(self) raises UnhealthyError -> Since:
        if self._cell[].reads:
            raise UnhealthyError("unreadable")
        return self._cell[].held.all()

    def begin(self, host: String, service: String, since: UInt64) raises UnhealthyError:
        if self._cell[].writes:
            raise UnhealthyError("unwritable")
        self._cell[].held.begin(host, service, since)

    def end(self, host: String, service: String) raises UnhealthyError:
        if self._cell[].writes:
            raise UnhealthyError("unwritable")
        self._cell[].held.end(host, service)


def beat(name: String, health: Int) -> ProtoServiceBeat:
    """The beat of the service `name` with `health` (a number of the proto's `Health`)."""
    var out = service_beat(name, Optional[String]())
    out.health = ProtoHealth(health)
    return out^


def not_placeable() -> ProtoServiceBeat:
    """The incident's job agent: unhealthy, its URL answering `503 not placeable`, restarting."""
    var out = beat("js-agent", ProtoHealth.HEALTH_UNHEALTHY)
    out.health_reason = Optional[String]("health_url_status")
    out.health_body = Optional[String]("503 not placeable: memory short")
    out.restarts = Optional[ServiceRestarts](ServiceRestarts(89, 7, "exit-code", Optional[Int32](Int32(1))))
    return out^
