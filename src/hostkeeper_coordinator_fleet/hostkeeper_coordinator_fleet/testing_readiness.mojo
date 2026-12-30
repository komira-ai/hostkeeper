# =============================================================================
# testing_readiness.mojo -- the host that heartbeats every 15 seconds under a readiness policy, for the readiness restart tests.
# =============================================================================
#
# Test support, as testing.mojo is: the rig of crates/hostkeeper-coordinator/src/readiness_restart_tests.rs (`desired`, `tell`,
# `unready_at`, `restarts_web`) over testing_calls.mojo's `Said`, `tell` and `set_with_readiness`. A public module, since a test
# file cannot import a sibling test file.
# =============================================================================

from hostkeeper_wire import Health, ServiceBeat

from hostkeeper_coordinator_store.fake import Fake

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import WEB, Rig, runs, web_db_services
from hostkeeper_coordinator_fleet.testing_calls import Said, Told, entries, installer, set_with_readiness, tell

comptime AFTER: Int = 300
"""The window of the manifests of these tests, in seconds."""

comptime START: Int = 2_000
"""The time the rig starts at, and every test's first heartbeat."""


def readiness(most: Optional[Int]) -> String:
    """A readiness of the window `AFTER` and at most `most` restarts an hour (3 when none)."""
    if most:
        return String('{"restart_after_secs":', AFTER, ',"max_restarts_per_hour":', most.value(), "}")
    return String('{"restart_after_secs":', AFTER, "}")


struct Host(Movable):
    """The rig of one test and what its host d1 said last."""

    var rig: Rig
    var said: Said

    def __init__(out self, var rig: Rig):
        self.rig = rig^
        self.said = Said()

    def tell(mut self, at: Int, features: List[String], services: List[ServiceBeat]) raises -> Told:
        return tell(self.rig, self.said, at, String("d1"), features, services)

    def unready_at(mut self, at: Int, reason: Optional[String] = Optional[String](String("status_non_2xx"))) raises -> Optional[Order]:
        """The order d1 is sent at `at` when it reports web unready for `reason`."""
        return self.tell(at, installer(), one(unready(reason))).order.copy()

    def restarted(mut self) raises -> Int:
        """How many restarts are audited."""
        return len(entries(self.rig, String("readiness_restart")))


def one(var beat: ServiceBeat) -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(beat^)
    return out^


def unready(reason: Optional[String]) raises -> ServiceBeat:
    """web at the desired 2.0, which does not answer: unhealthy for `reason`."""
    var beat = runs(String(WEB), String("2.0"))
    beat.health = Health.UNHEALTHY
    beat.health_reason = reason.copy()
    return beat^


def desired(readiness: String) raises -> Host:
    """A rig whose web is desired at 2.0 with `readiness` in the manifest, and a host d1 heard before the start."""
    var rig = Rig(web_db_services(), Optional[String](), Fake())
    rig.at(START - 20)
    set_with_readiness(rig, String(WEB), String("2.0"), 7, readiness)
    var host = Host(rig^)
    var first = host.tell(START - 1, installer(), one(runs(String(WEB), String("2.0"))))
    if first.order:
        raise Error("the first heartbeat is told nothing")
    host.rig.at(START)
    return host^


def restarts_web(order: Optional[Order]) raises -> Bool:
    """Whether `order` is the restart of web: a force of the running 2.0 under a restart's order id."""
    if not order:
        return False
    var o = order.value().copy()
    return (
        o.kind == Order.FORCE
        and o.service == String(WEB)
        and o.version.value() == version("2.0")
        and o.order_id.startswith("readiness-restart-")
    )
