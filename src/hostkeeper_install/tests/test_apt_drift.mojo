# =============================================================================
# test_apt_drift.mojo -- drift (packages-repositories.md section 4.4): a package at a version
# hostkeeper did not set, reported by the heartbeat's check and repaired by the next activate.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/drift.rs (all six tests, under the same names),
# on the scripted apt-get of `hostkeeper_install.fakes_apt`. `Drift` is a struct of two
# `Optional[String]`s with `==`, so the Rust `Option<Drift>` comparisons are `drift_is`.
#
# New in the Mojo port: a package half-configured at another version than the recorded one.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.fakes_env import PACKAGE, REPO, RUN1, SERVICE, V1, V2, Env, deb, service
from hostkeeper_install.repository import Drift
from hostkeeper_install.repository_record import PackageRecord


def _record(version: String, pending: Bool) -> PackageRecord:
    return PackageRecord("apt", PACKAGE, version, REPO, List[String](), pending)


def _check(env: Env) raises -> Optional[Drift]:
    return env.installer().drift(service(SERVICE), PACKAGE, 5)


def _drift_is(got: Optional[Drift], found: Optional[String], recorded: Optional[String]) -> Bool:
    """Whether `got` is the drift of `found` against `recorded`."""
    if not got:
        return False
    return got.value() == Drift(found, recorded)


def _some(text: String) -> Optional[String]:
    return Optional[String](text)


# Proves a package moved by hand to another version is reported with the version found and the
# one recorded, and the next activate of the desired version installs it over the other (a
# downgrade here), names the drift in `Activated.drift`, holds and records it, and the check
# then reports none.
# Catches a drift that is not reported, or repaired without being named.
def test_a_version_moved_by_hand_is_reported_and_repaired() raises:
    var env = Env("apt-drift-moved")
    var done = env.installed(deb(V1), RUN1())
    assert_false(Bool(_check(env)))
    env.host.set_installed(PACKAGE, "2.0-1", "i", False)
    assert_true(_drift_is(_check(env), _some("2.0-1"), _some(V1)))
    var activated = env.installer().activate(done.order, done.dir)
    assert_true(_drift_is(activated.drift, _some("2.0-1"), _some(V1)))
    var now = env.host.installed(PACKAGE).value().copy()
    assert_equal(now.version, V1)
    assert_true(now.held)
    assert_false(Bool(_check(env)))


# Proves a package installed with no record is drift with `recorded` none, and an activate
# repairs it and records the version.
# Catches a package of the host's own, installed before the service, left unrecorded.
def test_a_package_with_no_record_is_drift() raises:
    var env = Env("apt-drift-unrecorded")
    var planned = env.staged(deb(V1), RUN1())
    env.host.set_installed(PACKAGE, "0.5-1", "i", False)
    assert_true(_drift_is(_check(env), _some("0.5-1"), Optional[String]()))
    var activated = env.installer().activate(planned.order, planned.dir)
    assert_true(_drift_is(activated.drift, _some("0.5-1"), Optional[String]()))
    assert_equal(env.records.get(SERVICE).value().version, V1)


# Proves a recorded package that is not installed any more is drift with `found` none.
# Catches a package removed by hand that goes unseen.
def test_a_package_removed_by_hand_is_drift() raises:
    var env = Env("apt-drift-removed")
    _ = env.installed(deb(V1), RUN1())
    env.host.clear_installed()
    assert_true(_drift_is(_check(env), Optional[String](), _some(V1)))


# Proves a pending record is no drift, whatever the database shows: the install it belongs to
# is being run again.
# Catches a drift reported while an install is pending, which a retry would then repair.
def test_a_pending_record_is_no_drift() raises:
    var env = Env("apt-drift-pending")
    env.records.put(SERVICE, _record(V2, True))
    env.host.set_installed(PACKAGE, V1, "i", True)
    assert_false(Bool(_check(env)))


# Proves no record and no package is no drift, and that without a record the check asks about
# the package the manifest names.
# Catches a check that reports a package never installed, or asks about the wrong package.
def test_nothing_recorded_and_nothing_installed_is_no_drift() raises:
    var env = Env("apt-drift-none")
    assert_false(Bool(_check(env)))
    var args = env.host.calls()[0].run.args.copy()
    assert_equal(args[len(args) - 1], PACKAGE)


# Proves a package that is half-configured at the recorded version is still that version (the
# check compares versions; a half-installed package is the install's to report).
# Catches a half-configured package reported as drift.
def test_the_check_compares_versions() raises:
    var env = Env("apt-drift-version")
    env.records.put(SERVICE, _record(V1, False))
    env.host.set_installed(PACKAGE, V1, "F", True)
    assert_false(Bool(_check(env)))


# New in the Mojo port. Proves a package half-configured at another version than the recorded
# one is drift, with the version found. Catches a check that compares only the state letter.
def test_a_half_configured_package_of_another_version_is_drift() raises:
    var env = Env("apt-drift-half-other")
    env.records.put(SERVICE, _record(V1, False))
    env.host.set_installed(PACKAGE, V2, "F", True)
    assert_true(_drift_is(_check(env), _some(V2), _some(V1)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
