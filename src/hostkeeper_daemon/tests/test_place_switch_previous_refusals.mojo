# =============================================================================
# test_place_switch_previous_refusals.mojo -- what the daemon's switch back of a hooked order refuses about the release it replaces:
# a version that is no version, and a `target.json` that cannot be read.
# =============================================================================
#
# The port of the `Toward::Back` arm of `repository_switch` of crates/hostkeeper-daemon/src/place.rs. The Rust tests of the switch
# (ported in test_place_switch.mojo) refuse a previous release with no `target.json` and one named by half; these two refusals have
# no Rust test, and these tests assert the text of each by exact equality with what the failing call itself says.
#
# The switch is `place.hooked_switch`, called directly with an `UpdateOrder` whose staged tree and previous release are built by the
# test, as test_place_switch.mojo does.
# Not ported: none.
# =============================================================================

from hostkeeper_config.names import Version
from hostkeeper_hook import Params
from hostkeeper_placed.rig import put, scratch
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.place import hooked_switch
from hostkeeper_daemon.target import read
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
    var order = UpdateOrder(
        "web",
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
    order.previous = Optional[Staged](previous^)
    order.previous_version = previous_version.copy()
    return order^


# Proves a rollback whose order names a previous version that is no version fails with the text of the version's own grammar, and no
# installer runs. Catches a switch back to a release whose version cannot be told, which would be activated as another.
def test_a_rollback_to_a_previous_version_that_is_no_version_fails() raises:
    var host = StdHost.new("place-previous-version")
    var sealed = _sealed(host.rig.dir.path, "previous-version", Optional[String]("{}"))
    var order = _rollback(host, sealed[1].copy(), Optional[String]("not a version"))
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    var expected = String()
    try:
        _ = Version.parse("not a version")
    except e:
        expected = String(e)
    assert_true(expected.byte_length() > 0, "the grammar refuses the text")
    assert_equal(_failed(switch, Toward.BACK, order), expected)
    assert_equal(len(host.tools()), 0, "no installer ran")


# Proves a rollback to a previous release whose `target.json` is damaged fails with the text of the read, and no installer runs.
# Catches a switch back that goes on with an entry it could not read, or reads it as none.
def test_a_rollback_to_a_previous_release_with_a_damaged_target_json_fails() raises:
    var host = StdHost.new("place-previous-damaged")
    var sealed = _sealed(host.rig.dir.path, "previous-damaged", Optional[String]("{"))
    var order = _rollback(host, sealed[1].copy(), Optional[String]("1.0.0"))
    var daemon = host.daemon()
    var switch = hooked_switch(daemon.ctx.ports.copy(), daemon.ctx.repository())
    var expected = String()
    try:
        _ = read(sealed[0])
    except e:
        expected = String(e)
    assert_true(expected.byte_length() > 0, "the read of the damaged file fails")
    assert_equal(_failed(switch, Toward.BACK, order), expected)
    assert_equal(len(host.tools()), 0, "no installer ran")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
