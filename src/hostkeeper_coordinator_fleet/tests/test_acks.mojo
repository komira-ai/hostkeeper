# =============================================================================
# test_acks.mojo -- the failure reports an override acknowledged.
# =============================================================================
#
# New behaviour tests of crates/hostkeeper-coordinator/src/acks.rs (`stale_acks`, `drop_ack`, `release_ack`), which the Rust
# crate tests through the coordinator's rig (marks_tests.rs, ack_tests.rs): an ack stands while the host makes the report
# it is for, and while the report is set aside; it is dropped when the host reports another or is next ordered the service,
# in the file before memory. `an_ack_stands_while_its_report_is_set_aside` of fleet_retry_tests.rs is test_retries.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Outcome, UpdateResult

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.testing import id, role

from hostkeeper_coordinator_fleet.acks import audit_entry, drop_ack, release_ack, stale_acks
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing import WEB, failed, web_beat


def _acked(nodes: List[String]) raises -> OpsState:
    """An ops state in which `web` holds an ack of `failed(1)` for each of `nodes`."""
    var state = OpsState()
    var marks = ServiceOps()
    for i in range(len(nodes)):
        marks.failure_acked.append(FailureAck(nodes[i].copy(), failed(1)))
    _ = state.services.insert(String(WEB), marks^)
    return state^


def _names(*nodes: String) -> List[String]:
    var out = List[String]()
    for node in nodes:
        out.append(node.copy())
    return out^


# Proves: an ack stands while its host makes the report it is for, is stale once the host makes another report (or none),
# and a host the coordinator has not heard from keeps its ack.
# Catches: an ack dropped for a host that still says the report (the failure would roll the override back), kept for a host
# that reports something else, or dropped for a host never heard.
def test_an_ack_is_stale_once_its_host_makes_another_report() raises:
    """An ack is stale once its host makes another report."""
    var state = FleetState(0, QUIET_START)
    var web = String(WEB)
    state.record_in(web, id("d1"), role("daemon"), web_beat(Optional[UpdateResult](failed(1)), False), 1)
    state.record_in(web, id("d2"), role("daemon"), web_beat(Optional[UpdateResult](failed(2)), False), 1)
    state.record_in(web, id("d3"), role("daemon"), web_beat(Optional[UpdateResult](), False), 1)
    var marks = _acked(_names("d1", "d2", "d3", "d4")).services.get(web).value().copy()
    var stale = stale_acks(web, marks, state)
    assert_equal(len(stale), 2)
    assert_equal(stale[0], "d2")
    assert_equal(stale[1], "d3")


# Proves: the entry of a dropped ack is the coordinator's, for the service, with the reason it is given.
# Catches: an ack dropped under an operator's name.
def test_the_entry_of_a_dropped_ack_is_the_coordinators() raises:
    """The entry of a dropped ack is the coordinator's."""
    var entry = audit_entry("coordinator", "drop_failure_ack", "web", "d1 is to be ordered")
    assert_equal(entry.by, "coordinator")
    assert_equal(entry.action, "drop_failure_ack")
    assert_equal(entry.service.value(), "web")
    assert_equal(entry.reason.value(), "d1 is to be ordered")


# Proves: dropping an ack removes the ack of that host alone, writes one audit line for the coordinator, and leaves the
# other hosts' acks.
# Catches: an ack of another host dropped with it, and a drop that writes no line.
def test_dropping_an_ack_removes_that_hosts_alone_and_is_audited() raises:
    """Dropping an ack removes that host's alone and is audited."""
    var fake = Fake()
    var store = ops_on_fake(fake, _acked(_names("d1", "d2")))
    drop_ack(store, String(WEB), "d1", "why", Write.BEFORE_MEMORY)
    var marks = store.marks(String(WEB))
    assert_equal(len(marks.failure_acked), 1)
    assert_equal(marks.failure_acked[0].node_id, "d2")
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.audit()[0].action, "drop_failure_ack")


# Proves: a host that is to be ordered has its ack dropped before the order may go, and one with no ack may be ordered with
# nothing written; when the write fails the ack stands, in memory and in the backend, and the answer is no.
# Catches: an order given while the ack is on disk (a crash would bring the failure back hidden), and a write for a host with
# no ack.
def test_an_ack_is_released_before_the_host_is_ordered_and_stands_when_it_cannot_be() raises:
    """An ack is released before the host is ordered, and stands when it cannot be."""
    var fake = Fake()
    var store = ops_on_fake(fake, _acked(_names("d1", "d2")))
    assert_true(release_ack(store, String(WEB), id("d3")))
    assert_equal(fake.commits(), 0)
    assert_true(release_ack(store, String(WEB), id("d1")))
    assert_equal(len(store.marks(String(WEB)).failure_acked), 1)
    assert_equal(len(fake.ops().services.get(String(WEB)).value().failure_acked), 1)
    fake.fail()
    assert_false(release_ack(store, String(WEB), id("d2")))
    assert_equal(len(store.marks(String(WEB)).failure_acked), 1)
    assert_equal(len(fake.ops().services.get(String(WEB)).value().failure_acked), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
