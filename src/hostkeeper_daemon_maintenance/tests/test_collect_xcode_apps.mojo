# =============================================================================
# test_collect_xcode_apps.mojo -- the Xcodes a Mac holds in `/Applications`: `xcode_apps` over a root.
# =============================================================================
#
# The port of `a_host_without_applications_has_no_xcode`, `the_xcodes_are_the_xcode_app_directories_sorted` and
# `an_applications_that_cannot_be_listed_is_an_error` of crates/hostkeeper-daemon/src/maintenance_collect_tests.rs (lines 327 to
# 378), with the same inputs and expected values.
#
# Tests:
#   * test_a_host_without_applications_has_no_xcode -- no `/Applications`: an empty list. Catches a host with no directory failed.
#   * test_the_xcodes_are_the_xcode_app_directories_sorted -- only the directories named `Xcode*.app`, byte-sorted: not another
#     application, a name without `.app`, a file with an Xcode's name, nor the staging directory. Catches another app listed, or the
#     names in directory order.
#   * test_an_applications_that_cannot_be_listed_is_an_error -- an `/Applications` that is a file fails with the reason. Catches an
#     unlistable directory read as no Xcode.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_steps._sys import IoError

from hostkeeper_daemon_maintenance.collect import APPLICATIONS, xcode_apps
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.testing_look import mkdir, put_empty, scratch


# Proves a host with no `/Applications` has no Xcode. Catches a host with no directory failed.
def test_a_host_without_applications_has_no_xcode() raises:
    var root = HostRoot.at(scratch("xcode_apps_none"))
    assert_equal(len(xcode_apps(root)), 0)


# Proves the Xcodes are the directories named `Xcode*.app`, sorted: not another application, a name without `.app`, a file with an
# Xcode's name, nor the staging directory. Catches another application listed, or the names in directory order.
def test_the_xcodes_are_the_xcode_app_directories_sorted() raises:
    var dir = scratch("xcode_apps_listed")
    for path in [
        "/Applications/Xcode-beta.app",
        "/Applications/Xcode.app",
        "/Applications/Xcode-27.2.app",
        "/Applications/Safari.app",
        "/Applications/XcodeHelper",
        "/Applications/.hostkeeper-staging",
    ]:
        mkdir(dir, path)
    put_empty(dir, "/Applications/Xcode-9.app")
    var paths = List[String]()
    var names = xcode_apps(HostRoot.at(dir))
    for i in range(len(names)):
        paths.append(String(APPLICATIONS) + "/" + names[i])
    assert_equal(
        paths,
        [String("/Applications/Xcode-27.2.app"), String("/Applications/Xcode-beta.app"), String("/Applications/Xcode.app")],
    )


# Proves an `/Applications` that is there and cannot be listed (here a file) is the reason, not an empty list. Catches an unlistable
# directory read as no Xcode.
def test_an_applications_that_cannot_be_listed_is_an_error() raises:
    var dir = scratch("xcode_apps_file")
    put_empty(dir, "/Applications")
    var failure = String()
    try:
        _ = xcode_apps(HostRoot.at(dir))
    except e:
        failure = e.copy()
    assert_equal(failure, "/Applications could not be read: " + IoError.os(20).message)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
