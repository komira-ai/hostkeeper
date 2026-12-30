# =============================================================================
# test_own.mojo -- the packages hostkeeper itself installs, which a maintenance look never reports due: its own native package
# and the package of each service the repository installer recorded in `placed.json`.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_own_tests.rs (three tests), over a scratch state directory holding a
# written `placed.json`, read through `RealFs` as the daemon reads it. Two tests are new (the Mojo `placed_own` and the constant).
#
# Deviations from the Rust: `PlacedPackages` is built from the `Roots` and the `Fs` (the daemon's `Placement` is a type of the
# package above this one); the names are a byte-sorted unique list where the Rust holds a `BTreeSet`; the corrupt record's
# reason is the text of `PlacedError`.
#
# Tests:
#   test_the_names_are_the_own_package_and_the_recorded_packages  -- own package + each recorded package, once each, no
#       package on an entry that names none. Catches an entry with no package that adds an empty name, a package of two services
#       listed twice, the own package left out, names not byte-sorted.
#   test_no_record_holds_the_own_package_alone  -- no `placed.json` gives [hostkeeper]. Catches a missing record failing the
#       names, or an empty set that lets the look report hostkeeper's own package due.
#   test_a_corrupt_record_fails_the_names  -- an unreadable record fails with the record's own words naming the file. Catches
#       a corrupt record read as empty, so a look reports an own package due.
#   test_an_entry_without_a_package_adds_nothing  -- a record whose only entry names no package gives the own package alone.
#       Catches an installer entry with no package contributing a name.
#   test_placed_own_is_the_constructor  -- `placed_own(roots, fs)` reads the same names as `PlacedPackages(roots, fs)`, and
#       the own package is named hostkeeper. Catches a wiring function that reads another directory than the roots' state
#       directory.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.own import OWN_PACKAGE, PlacedPackages, placed_own
from hostkeeper_daemon_maintenance.testing_look import put, scratch
from hostkeeper_placed.fs import RealFs
from hostkeeper_placed.roots import Roots


def _roots(dir: String) -> Roots:
    return Roots(dir, dir + "/units", dir + "/packages")


def _names_failure(packages: PlacedPackages[RealFs]) raises -> String:
    try:
        _ = packages.names()
    except e:
        return String(e)
    raise Error("the names were read, a failure was expected")


# Proves the names are hostkeeper's own package and the package of each installed entry that names one: an entry with no package
# adds nothing, and two entries of one package add it once, in byte order.
#
# Catches a record entry without a package that adds an empty name, a package of two services listed twice, or the own package
# missing.
def test_the_names_are_the_own_package_and_the_recorded_packages() raises:
    var dir = scratch("own-recorded")
    put(
        dir,
        "placed.json",
        String(
            '{"schema":1,"installed":{'
            '"web":{"installer":"apt","package":"nginx"},'
            '"web2":{"installer":"apt","package":"nginx"},'
            '"db":{"installer":"apt","package":"postgresql-16"},'
            '"tool":{"installer":"archive"}}}'
        ),
    )
    var packages = PlacedPackages(_roots(dir), RealFs("/"))
    var expected: List[String] = ["hostkeeper", "nginx", "postgresql-16"]
    assert_equal(packages.names(), expected)


# Proves a state directory with no `placed.json` holds hostkeeper's own package alone.
#
# Catches a missing record that fails the names, or gives an empty set.
def test_no_record_holds_the_own_package_alone() raises:
    var dir = scratch("own-no-record")
    var packages = PlacedPackages(_roots(dir), RealFs("/"))
    var expected: List[String] = [String(OWN_PACKAGE)]
    assert_equal(packages.names(), expected)


# Proves a `placed.json` that cannot be read fails the names with the record's own words, which name the file.
#
# Catches a corrupt record taken for an empty one.
def test_a_corrupt_record_fails_the_names() raises:
    var dir = scratch("own-corrupt")
    put(dir, "placed.json", "not json")
    var why = _names_failure(PlacedPackages(_roots(dir), RealFs("/")))
    var prefix = dir + "/placed.json is not a placed-path record: "
    assert_true(why.startswith(prefix), why)


# Proves a record whose only entry names no package gives the own package alone.
#
# Catches an installer entry with no package that contributes a name.
def test_an_entry_without_a_package_adds_nothing() raises:
    var dir = scratch("own-no-package")
    put(dir, "placed.json", String('{"schema":1,"installed":{"tool":{"installer":"archive"}}}'))
    var packages = PlacedPackages(_roots(dir), RealFs("/"))
    var expected: List[String] = ["hostkeeper"]
    assert_equal(packages.names(), expected)


# Proves `placed_own` reads the same record as the constructor, and the own package is `hostkeeper`.
#
# Catches a wiring function that reads another directory than the roots' state directory, or a renamed own package.
def test_placed_own_is_the_constructor() raises:
    var dir = scratch("own-wired")
    put(dir, "placed.json", String('{"schema":1,"installed":{"web":{"installer":"apt","package":"nginx"}}}'))
    var wired = placed_own(_roots(dir), RealFs("/"))
    var expected: List[String] = ["hostkeeper", "nginx"]
    assert_equal(wired.names(), expected)
    assert_equal(String(OWN_PACKAGE), "hostkeeper")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
