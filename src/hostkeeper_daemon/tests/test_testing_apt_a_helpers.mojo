# =============================================================================
# test_testing_apt_a_helpers.mojo -- the helpers of the apt tests of the lifecycle and the adoption (`testing_apt_a`) on the inputs the
# daemon's tests do not give them: no package state on one side, a service the record does not list, a path that cannot be looked at.
# =============================================================================
#
# The port of nothing in the Rust tests: these are the Mojo harness's own helpers (`same_inst` is `assert_eq!` over `Option<Inst>`,
# `recorded_version` reads `placed.json`, `is_file`, `is_dir` and `is_link` are `Path::is_file` and its siblings without following a
# link). A helper that says "equal" or "there" wrongly would let a test pass for the wrong reason, so each answer is asserted.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.fakes_apt import Inst
from hostkeeper_steps._sys import join, mkdir_p, symlink

from hostkeeper_daemon.testing_apt import StdApt, held, package
from hostkeeper_daemon.testing_apt_a import install_of, is_dir, is_file, is_link, recorded_version, same_inst
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon_health.testing_scratch import Scratch


# Proves `same_inst` is true for two absent packages and for two that are the same, and false when only one is absent, in either
# order, or the two differ. Catches a comparison that calls a present package equal to an absent one, so a test of a purge passes
# over a package that is still installed.
def test_same_inst_tells_an_absent_package_from_a_present_one() raises:
    var none = Optional[Inst]()
    assert_true(same_inst(none, none), "both absent")
    assert_false(same_inst(held("1.0.0-1"), none), "only the first is absent")
    assert_false(same_inst(none, held("1.0.0-1")), "only the second is absent")
    assert_true(same_inst(held("1.0.0-1"), held("1.0.0-1")), "the same")
    assert_false(same_inst(held("1.0.0-1"), held("2.0.0-1")), "another version")


# Proves `recorded_version` is none before the service has an entry in `placed.json` and the package version the install recorded
# after it. Catches a read that answers a version for a service nothing installed.
def test_the_recorded_version_is_none_until_the_service_is_installed() raises:
    var apt = StdApt.new("testing-apt-a-recorded")
    var daemon = apt.daemon()
    assert_false(Bool(recorded_version(daemon)), "nothing is recorded")
    var pin = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(install_of("1.0.0", "1.0.0-1", pin, 1)), succeeded())
    assert_equal(recorded_version(daemon), Optional[String]("1.0.0-1"))
    _ = apt^


# Proves the kind helpers answer for what is at a path, a link not followed: a file is a file and nothing else, a directory a
# directory, a link a link; a path below a file, which cannot be looked at, and a missing path, are none of them. Catches a helper
# that raises, or answers yes, for a path that cannot be looked at.
def test_a_path_that_cannot_be_looked_at_is_none_of_the_kinds() raises:
    var scratch = Scratch.new("testing_apt_a_kinds")
    var dir = scratch.join("dir")
    mkdir_p(dir)
    var file = scratch.join("file")
    with open(file, "w") as f:
        f.write("text")
    var link = scratch.join("link")
    symlink(file, link)
    assert_true(is_file(file) and not is_dir(file) and not is_link(file), "a file")
    assert_true(is_dir(dir) and not is_file(dir) and not is_link(dir), "a directory")
    assert_true(is_link(link) and not is_file(link) and not is_dir(link), "a link")
    var below = join(file, "below")
    assert_false(is_file(below) or is_dir(below) or is_link(below), "below a file")
    var missing = scratch.join("missing")
    assert_false(is_file(missing) or is_dir(missing) or is_link(missing), "missing")
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
