# =============================================================================
# test_verbs_prepare_orders.mojo -- the two refusals of a prepared order that follow the package's stage: a manifest that cannot be
# read for the version, and the release the order replaces not sealing.
# =============================================================================
#
# The refusals of a prepared order that crates/hostkeeper-daemon/tests/orders.rs does not drive: its
# the_release_an_order_replaces_is_current_or_previous, ported in test_orders_b.mojo, refuses a `current` whose directory is gone
# (the installer check) and not a `previous` that cannot be sealed. These tests are written for the two refusals.
#
# Deviations: the param that holds no value is built with `Param(0, ..)` (the proto oneof with no case), which the Rust builds with
# `Param::default()`. The Rust receipt check (`hostkeeper_release::receipt::check`, through `check_for`) refuses such a param in the
# entry of the order, before the version is staged, as `manifest_invalid`; the manifest reader of the staged version
# (`target::of_entry`) checks the same rule again, but an entry that passed the receipt check never reaches it with a param that
# holds no value, so the first test drives the receipt check.
# Not ported: nothing; there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Manifest, Param
from hostkeeper_steps._sys import join, lstat
from hostkeeper_steps.record import RECORD_FILE

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import update_order, with_entry


def _no_record(state: String, service: String) raises -> Bool:
    return not Bool(lstat(join(join(state, service), RECORD_FILE)))


# Proves an order whose entry holds a manifest with a param with no value is refused `manifest_invalid` with the manifest checker's
# text (the params key and that it holds no value) before the version is staged, before any step runs and with no record
# written. Catches an entry with a param that holds no value going on to the step runner.
def test_a_manifest_that_cannot_be_read_for_its_version_is_refused() raises:
    var rig = StdHost.new("prepare-manifest-unread")
    rig.seeded("web", "1.0.0")
    var entry = rig.stage_native("web", "2.0.0", rig.text("web", "2.0.0"))
    var broken = entry.copy()
    var made = broken.manifest.take()
    made.params["broken"] = Param(0, Optional[String](), Optional[Int64](), Optional[Float64](), Optional[Bool]())
    broken.manifest = Optional[Manifest](made^)
    var reply = rig.daemon().order(with_entry(update_order("web", "2.0.0", entry.digest, 1), broken))
    assert_true(reply.refusal() == Optional(Refusal.MANIFEST_INVALID), String(reply))
    assert_equal(
        reply.detail,
        'the params key "broken" holds no value: a string, an integer, a float or a boolean',
    )
    assert_equal(len(rig.launcher.runs()), 0)
    assert_true(_no_record(rig.state, "web"))


# Proves that when `current` already names the target, and the `previous` it falls back to as the release replaced is a version
# whose directory is gone (1.5.0), the order is refused `release_unreadable` with the reason of the seal in its text, before any
# step runs and with no record written. Catches a release that cannot be sealed taken as the one the order replaces.
def test_a_previous_release_that_does_not_seal_is_release_unreadable() raises:
    var rig = StdHost.new("prepare-previous-unsealed")
    rig.seeded("web", "1.0.0")
    rig.seeded("web", "2.0.0")
    rig.link("web", "previous", "1.5.0")
    var reply = rig.daemon().order(rig.update("web", "2.0.0", 1))
    assert_true(reply.refusal() == Optional(Refusal.RELEASE_UNREADABLE), String(reply))
    assert_true(reply.detail.byte_length() > 0, String(reply))
    assert_equal(len(rig.launcher.runs()), 0)
    assert_true(_no_record(rig.state, "web"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
