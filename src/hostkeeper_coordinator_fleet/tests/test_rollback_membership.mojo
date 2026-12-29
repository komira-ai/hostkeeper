# =============================================================================
# test_rollback_membership.mojo -- the automatic rollback counts the hosts the service counts.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/rollback_membership_tests.rs, all five tests, as `test_<rust_name>`: a host an
# operator excluded, or one the selector leaves out, neither fails the release nor makes the threshold larger.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_wire import Health, Platform

from hostkeeper_coordinator_store.ops_state import Exclusion, HostOps, OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.host import Node
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.consts import HEARTBEAT_V2
from hostkeeper_decide.testing import LEGACY, desired, id

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.reconcile import changes_text
from hostkeeper_coordinator_fleet.testing_rollback import AUTO, NOW, ROLLED_BACK, farm, good, planned, release


def _zoned(extra: String) raises -> ServiceDef:
    """`kbf` as a service of daemons chosen by the label `zone = "a"`, with the definition lines `extra` in its table."""
    var text = String(
        '[[service]]\nname = "kbf"\n', AUTO, "\n", extra, '\nroles = ["daemon"]\n[service.selector]\nlabels = { zone = "a" }\n'
    )
    return Services.parse(text).get(String("kbf")).value().copy()


def _fleet(n: Int) raises -> FleetState:
    """`n` daemons at 1.0, the first two of which failed their update to 2.0, each known as a node that announced `kbf` and
    `heartbeat-v2`."""
    var shape = release()
    var state = farm(n, 2, shape[0], shape[1])
    for i in range(n):
        var node = Node("daemon", Platform.LINUX_X86_64, NOW)
        node.features.append(String(HEARTBEAT_V2))
        node.announced.put(String("kbf"), Health.HEALTHY)
        state.note_node(id(String("d", i)), node^)
    return state^


def _zone_a(names: List[String]) raises -> OpsState:
    """The operator's state in which the daemons `names` are in zone a."""
    var ops = OpsState()
    for i in range(len(names)):
        var labels = OrderedMap[String]()
        _ = labels.insert("zone", "a")
        _ = ops.hosts.insert(names[i], HostOps(labels^))
    return ops^


def _hosts(count: Int) -> List[String]:
    var out = List[String]()
    for i in range(count):
        out.append(String("d", i))
    return out^


def _from(first: Int, count: Int) -> List[String]:
    var out = List[String]()
    for i in range(first, count):
        out.append(String("d", i))
    return out^


def _exclude(mut ops: OpsState, name: String):
    ops.excluded.append(Exclusion(String("kbf"), name, String("disk replaced")))


def _plan_with(def_: ServiceDef, state: FleetState, ops: OpsState) raises -> String:
    return changes_text(planned(def_, desired("2.0", 0, 0), good(), state, ops, NOW))


# Proves: two of six hosts failed, but an operator excluded both: the six are four to the service, none of them failed, and
# nothing rolls back.
# Catches: the failure of an excluded host counted toward a rollback.
def test_failures_of_excluded_hosts_do_not_roll_back() raises:
    """Failures of excluded hosts do not roll back."""
    var ops = _zone_a(_hosts(6))
    _exclude(ops, "d0")
    _exclude(ops, "d1")
    assert_equal(_plan_with(_zoned(""), _fleet(6), ops), "")


# Proves: two of six hosts failed, and the selector does not choose either of them: they are not the service's hosts, and
# nothing rolls back.
# Catches: the failure of a host the selector leaves out counted toward a rollback.
def test_failures_of_unselected_hosts_do_not_roll_back() raises:
    """Failures of unselected hosts do not roll back."""
    var ops = _zone_a(_from(2, 6))
    assert_equal(_plan_with(_zoned(""), _fleet(6), ops), "")


# Proves: two selected hosts failed, among two healthy selected ones, an unselected one and an excluded one: the threshold
# (two) is reached by the service's own hosts, and it rolls back.
# Catches: a rollback that the hosts around the failures hold off.
def test_failures_of_selected_hosts_still_roll_back() raises:
    """Failures of selected hosts still roll back."""
    var ops = _zone_a(_hosts(5))
    _exclude(ops, "d4")
    assert_equal(_plan_with(_zoned(""), _fleet(6), ops), ROLLED_BACK)


# Proves: at 50% two failures of four selected hosts are enough, whatever else is on the farm: four healthy hosts the selector
# leaves out do not raise the threshold to four.
# Catches: hosts the selector leaves out counted in the percentage.
def test_unselected_hosts_do_not_dilute_the_failures_of_selected_ones() raises:
    """Unselected hosts do not dilute the failures of selected ones."""
    var ops = _zone_a(_hosts(4))
    var def_ = _zoned("rollback_after_failed = { percent = 50 }")
    assert_equal(_plan_with(def_, _fleet(8), ops), ROLLED_BACK)


# Proves: the same at 50% with excluded hosts: four healthy excluded hosts are not in the count either.
# Catches: excluded hosts counted in the percentage.
def test_excluded_hosts_do_not_dilute_the_failures_of_selected_ones() raises:
    """Excluded hosts do not dilute the failures of selected ones."""
    var ops = _zone_a(_hosts(8))
    for i in range(4, 8):
        _exclude(ops, String("d", i))
    var def_ = _zoned("rollback_after_failed = { percent = 50 }")
    assert_equal(_plan_with(def_, _fleet(8), ops), ROLLED_BACK)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
