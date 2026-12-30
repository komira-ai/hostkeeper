# =============================================================================
# test_repository_ports_paths.mojo -- the path helpers of the repository ports (`parent_path`, `beside`) and the table of the drift
# each service's `activate` repaired (`Repaired`).
# =============================================================================
#
# The port of `Path::parent` and `Path::join` as the Rust uses them on the paths of the repository installer, and of `Repaired` of
# crates/hostkeeper-daemon/src/repository.rs (`record` and `take`, which the Rust tests reach through the activates of
# tests/apt_force.rs and tests/apt_adopt.rs). The Rust has no test of its own for the standard library's `Path`; the test of the
# table here records two drifts for one service and one for another, and takes each.
#
# Deviations from the Rust: Mojo has no `Path`, so `parent_path` is written by hand over the text of a path with the trailing
# line ends dropped; `beside(state, name)` is `<state>/<name>`, and `name` alone for an empty `state`.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.repository import Drift

from hostkeeper_daemon.repository_ports import Repaired, beside, parent_path
from hostkeeper_daemon.testing_assert import name


# Proves the parent of a path is its directory: the path with its last name cut, `/` for a path of the root, empty for a bare name,
# and a trailing `/` is no name of its own. Catches a parent that keeps the slash of a directory or loses the root.
def test_the_parent_of_a_path_is_its_directory() raises:
    assert_equal(parent_path("/var/lib/web"), "/var/lib")
    assert_equal(parent_path("/var/lib/web/"), "/var/lib")
    assert_equal(parent_path("/web"), "/")
    assert_equal(parent_path("web"), "")
    assert_equal(parent_path("web/"), "")
    assert_equal(parent_path("lib/web"), "lib")


# Proves a name is put beside a state directory with one slash, whether or not the directory ends in one, and alone when there is
# no directory. Catches a doubled slash or a name that is lost.
def test_a_name_is_put_beside_a_directory_with_one_slash() raises:
    assert_equal(beside("/state", "web"), "/state/web")
    assert_equal(beside("/state/", "web"), "/state/web")
    assert_equal(beside("", "web"), "web")


# Proves the drift a service's activate repaired is kept once and a later one replaces it, one service's drift never takes
# another's, and a drift is taken once. Catches a table that keeps the earlier drift, or hands one service another's.
def test_the_drift_of_the_last_activate_replaces_the_one_before() raises:
    var repaired = Repaired()
    repaired.record(name("web"), Drift(Optional[String]("1.0-1"), Optional[String]("2.0-1")))
    repaired.record(name("api"), Drift(Optional[String](), Optional[String]("3.0-1")))
    repaired.record(name("web"), Drift(Optional[String]("1.5-1"), Optional[String]("2.0-1")))
    var web = repaired.take(name("web"))
    assert_true(Bool(web), "web has a drift")
    assert_true(web.value() == Drift(Optional[String]("1.5-1"), Optional[String]("2.0-1")))
    assert_false(Bool(repaired.take(name("web"))))
    var api = repaired.take(name("api"))
    assert_true(Bool(api) and api.value() == Drift(Optional[String](), Optional[String]("3.0-1")))
    assert_false(Bool(repaired.take(name("db"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
