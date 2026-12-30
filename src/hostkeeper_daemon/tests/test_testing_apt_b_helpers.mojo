# =============================================================================
# test_testing_apt_b_helpers.mojo -- the helpers of the apt tests of forces and early orders (`testing_apt_b`): what `rig_calls` makes
# of each kind of event of the placed log, and `same_inst` over an absent package.
# =============================================================================
#
# The port of `calls` of crates/hostkeeper-daemon/tests/support/force.rs over an apt rig (`rig_calls`), and of the `assert_eq!` over
# `Option<Inst>` that `same_inst` stands for. The tests that use them see a force make no link (test_apt_force.mojo); none sees the
# calls that do, so these tests put each kind of event in the log and read what the helper says of it.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.fakes_apt import Inst
from hostkeeper_placed.fakes import Event, FsWrite, UnitCall
from hostkeeper_placed.placer import temporary_name

from hostkeeper_daemon.testing_apt import StdApt, held
from hostkeeper_daemon.testing_apt_b import rig_calls, same_inst


# Proves `same_inst` is true for two absent packages and for two that are the same, and false when only one is absent, in either
# order, or the two differ. Catches a comparison that calls a present package equal to an absent one.
def test_same_inst_tells_an_absent_package_from_a_present_one() raises:
    var none = Optional[Inst]()
    assert_true(same_inst(none, none), "both absent")
    assert_false(same_inst(held("1.0.0-1"), none), "only the first is absent")
    assert_false(same_inst(none, held("1.0.0-1")), "only the second is absent")
    assert_true(same_inst(held("1.0.0-1"), held("1.0.0-1")), "the same")
    assert_false(same_inst(held("1.0.0-1"), held("2.0.0-1")), "another version")


# Proves `rig_calls` reads each event of the placed log as the coarse call a test compares: a stop, a start and a reload of the
# service manager, the removal of a link as `unlink <path>`, the rename of `current` as `switch`, a link made as `link <path>`;
# and leaves out a rename of anything else, a link under a temporary name, a plain write, a sync, a look at a unit and a mark.
# Catches a helper that reports a link a force never made, or hides one it did, which the test of a force that makes none relies on.
def test_rig_calls_reads_each_kind_of_event_of_the_log() raises:
    var apt = StdApt.new("testing-apt-b-calls")
    var log = apt.rig.placed_log.log()
    log.clear()
    log.push(Event.unit(UnitCall.stop("web.service")))
    log.push(Event.fs(FsWrite.remove("/p/web/previous")))
    log.push(Event.fs(FsWrite.symlink("2.0.0", "/p/web/" + temporary_name("web"))))
    log.push(Event.fs(FsWrite.rename("/p/web/" + temporary_name("web"), "/p/web/current")))
    log.push(Event.fs(FsWrite.rename("/p/web/a", "/p/web/b")))
    log.push(Event.fs(FsWrite.write("/p/web/placed.json")))
    log.push(Event.fs(FsWrite.sync_dir("/p/web")))
    log.push(Event.fs(FsWrite.symlink("1.0.0", "/p/web/previous")))
    log.push(Event.unit(UnitCall.is_active("web.service")))
    log.push(Event.mark("a note"))
    log.push(Event.unit(UnitCall.daemon_reload()))
    log.push(Event.unit(UnitCall.start("web.service")))
    var want: List[String] = [
        "stop web.service",
        "unlink /p/web/previous",
        "switch",
        "link /p/web/previous",
        "reload",
        "start web.service",
    ]
    assert_equal(rig_calls(apt), want)
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
