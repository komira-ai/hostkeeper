# =============================================================================
# test_place_switch.mojo -- what the daemon's switch of a hooked order refuses before it asks the installer for anything.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/place_switch.rs, all five of its tests:
# a_staged_tree_with_no_target_json_is_not_switched, a_staged_tree_with_a_damaged_target_json_is_not_switched,
# a_rollback_to_a_version_with_no_target_json_fails, a_rollback_whose_order_names_half_of_the_previous_release_fails and
# an_update_of_hostkeeper_with_an_unreadable_placed_json_is_not_switched.
#
# The switch is `place.hooked_switch` (the switch of one try, below the retry), called directly with an `UpdateOrder` whose staged
# tree is built by the test: a staged tree it cannot read, one this daemon did not stage, and a previous release it cannot
# activate again. `_failed` is the Rust `failed` helper: the text of a `SwitchError.FAILED`, any other end being a failure of the
# test.
# =============================================================================

from hostkeeper_hook import Params
from hostkeeper_placed.rig import put, scratch
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.place import hooked_switch
from hostkeeper_daemon.testing_host import StdHost, placed_manifest
from hostkeeper_daemon.testing_orders import d
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.order import Bounds, UpdateOrder
from hostkeeper_steps.switch import SwitchError, SwitchPort, Toward

comptime TARGET_FILE = "target.json"


def _sealed(base: String, name: String, target_json: Optional[String]) raises -> Tuple[String, Staged]:
    """A sealed tree in the directory `name` of `base` that holds `target_json` as its `target.json`, when given; the
    directory's path and the sealed tree."""
    var dir = scratch(base, name)
    put(dir + "/hook", "#!hook\n")
    if target_json:
        put(dir + "/" + TARGET_FILE, target_json.value())
    return (dir^, Staged.seal(dir))


def _order(service: String, var staged: Staged) -> UpdateOrder:
    return UpdateOrder(
        service,
        "2.0.0",
        Optional[String](),
        d(),
        staged^,
        Optional[Staged](),
        "hook",
        List[String](),
        None,
        Bounds(1, 1, 1, 1, 1, 1, 1, 0, 1),
        Params(),
        None,
        None,
        False,
    )


def _failed[S: SwitchPort](switch: S, toward: Toward, order: UpdateOrder) raises -> String:
    """The reason the switch failed; a switch that returns, or ends the step, is an error of the test."""
    try:
        switch.call(toward, order)
    except e:
        if e.kind != SwitchError.FAILED:
            raise Error("a failed switch, got " + String(e))
        return e.text.copy()
    raise Error("a failed switch, got Ok")


def _rollback(host: StdHost, var previous: Staged, previous_version: Optional[String]) raises -> UpdateOrder:
    """The order to switch back from the staged `web` 2.0.0, whose previous release is the sealed tree in `previous` (version
    `previous_version`)."""
    _ = host.stage_native("web", "2.0.0", placed_manifest("web", "2.0.0", None))
    var staged = Staged.seal(host.version_dir("web", "2.0.0"))
    var order = _order("web", staged^)
    order.previous = Optional[Staged](previous^)
    order.previous_version = previous_version.copy()
    return order^


# Proves a version directory with no `target.json` is none this daemon staged: the switch fails naming the directory, for an
# ordinary service and for hostkeeper itself with no installer recorded. Catches a tree no installer of this daemon staged being
# switched to.
def test_a_staged_tree_with_no_target_json_is_not_switched() raises:
    var host = StdHost.new("place-switch-none")
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    var services = List[String]()
    services.append("web")
    services.append("hostkeeper")
    for service in services:
        var sealed = _sealed(host.rig.dir.path, "none-" + service, None)
        var order = _order(service, sealed[1].copy())
        assert_equal(
            _failed(switch, Toward.TARGET, order),
            sealed[0] + " holds no target.json: it was not staged by an installer of this daemon",
        )


# Proves a `target.json` that does not parse fails the switch before any installer runs. Catches a damaged `target.json` being
# read as no entry, or an installer asked on it.
def test_a_staged_tree_with_a_damaged_target_json_is_not_switched() raises:
    var host = StdHost.new("place-switch-damaged")
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    var sealed = _sealed(host.rig.dir.path, "damaged", Optional[String]("{"))
    var order = _order("web", sealed[1].copy())
    assert_true(_failed(switch, Toward.TARGET, order).byte_length() > 0)
    assert_equal(len(host.tools()), 0, "no installer ran")


# Proves a rollback to a previous version whose directory holds no `target.json` fails naming that directory: it cannot be
# activated again. Catches a switch back to a release no installer can activate being tried.
def test_a_rollback_to_a_version_with_no_target_json_fails() raises:
    var host = StdHost.new("place-switch-previous")
    var sealed = _sealed(host.rig.dir.path, "previous", None)
    var order = _rollback(host, sealed[1].copy(), Optional[String]("1.0.0"))
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    assert_equal(
        _failed(switch, Toward.BACK, order),
        sealed[0] + " holds no target.json: it cannot be activated again",
    )
    # The host is used again after the switch: its scratch directory, which holds the staged tree, is removed with its last use.
    assert_equal(len(host.tools()), 0, "no installer ran")


# Proves an order that names the directory of the release it replaces but not its version cannot be switched back. Catches half
# of a release being switched back to.
def test_a_rollback_whose_order_names_half_of_the_previous_release_fails() raises:
    var host = StdHost.new("place-switch-half")
    var sealed = _sealed(host.rig.dir.path, "half", None)
    var order = _rollback(host, sealed[1].copy(), Optional[String]())
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    assert_equal(
        _failed(switch, Toward.BACK, order),
        "the order for web names only half of the release it replaces",
    )
    # The host is used again after the switch: its scratch directory, which holds the staged tree, is removed with its last use.
    assert_equal(len(host.tools()), 0, "no installer ran")


# Proves an update of hostkeeper itself, which reads `placed.json` to learn whether its switch is left to the new binary, fails
# the switch when the record cannot be read, and no installer runs. Catches an unreadable record being read as an empty one.
def test_an_update_of_hostkeeper_with_an_unreadable_placed_json_is_not_switched() raises:
    var host = StdHost.new("place-switch-record")
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    put(host.placed_record_path(), "{")
    var sealed = _sealed(host.rig.dir.path, "record", None)
    var order = _order("hostkeeper", sealed[1].copy())
    var why = _failed(switch, Toward.TARGET, order)
    assert_true("placed.json" in why, why)
    assert_equal(len(host.tools()), 0, "no installer ran")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
