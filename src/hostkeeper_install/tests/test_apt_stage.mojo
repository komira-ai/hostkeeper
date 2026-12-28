# =============================================================================
# test_apt_stage.mojo -- `stage` of the apt installer: each row of packages-repositories.md
# section 4.5, and the order of its checks, on a scripted apt-get.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/stage.rs (all twenty-two tests, under the same
# names). The scripted apt-get, apt-cache, dpkg, dpkg-deb and systemctl are the `FakeHost` of
# `hostkeeper_install.fakes_apt` (the port of tests/support/apt_fake.rs); the host of one test
# (scratch directory, the fake, the records port, the lock, the recording pause) is the `Env` of
# `hostkeeper_install.fakes_env` (the port of tests/apt/harness.rs). A Rust closure given to
# `host.edit` is a named setter of the fake here (`set_download`, `set_unmet`, `set_busy`, ...),
# and `each_entry` is one setter per field (`set_entries_arch`, ...).
#
# New in the Mojo port: `pin_of` of an order whose version the index lists for another
# architecture only, and the text of its failure.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join

from hostkeeper_install.fakes_apt import Deb, Download, Health, Sig
from hostkeeper_install.fakes_env import (
    MAX,
    PACKAGE,
    REPO,
    RUN1,
    URI,
    V1,
    V2,
    Env,
    assert_failure,
    deb,
    exists,
    is_file,
    listing,
    order,
    read,
)
from hostkeeper_install.repository import Order
from hostkeeper_install.repository_outcome import Class, Failure, Outcome, Reason
from hostkeeper_install.repository_record import PackageRecord
from hostkeeper_install.repository_tools import Network


def _refused(env: Env, order: Order) raises -> Failure:
    """Stages `order` in a fresh staging directory, expects a refusal and that the host is as it was."""
    var before = env.snapshot()
    var result = env.stage(order)
    var failure = result.refusal()
    env.assert_unchanged(before)
    assert_false(exists(join(result.dir, "apt")), "a copy of the index was kept")
    return failure^


def _zeros() -> String:
    var out = String()
    for _ in range(64):
        out += "0"
    return out^


# Proves a stage of a good package writes the tree and the backend's copy of the index and the
# package into the staging directory, keeps no lock file of apt's, and changes nothing else.
# Catches a stage that leaves apt's lock or partial directory in the kept copy, or writes to the
# host's records, packages or root.
def test_a_good_package_stages_its_tree_and_its_copy_of_the_index() raises:
    var env = Env("apt-stage-ok")
    var package = deb(V1)
    var order = env.publish(package)
    var result = env.stage(order)
    var staged = result.ok()
    assert_false(staged.hook)
    var staging = result.dir
    assert_true(is_file(join(staging, "tree/usr/bin/mdm")))
    assert_true(is_file(join(staging, "tree/usr/lib/systemd/system/mdm.service")))
    assert_true(is_file(join(staging, "apt/main.sources")))
    assert_true(is_file(join(staging, "apt/archives/mdm_1.4.0-1_amd64.deb")))
    var lists = listing(join(staging, "apt/lists"))
    assert_equal(len(lists), 2)
    for name in lists:
        assert_true(name != "lock" and name != "partial/")
    assert_equal(len(env.records.saved()), 0)
    assert_equal(len(env.host.all_installed()), 0)
    assert_equal(len(listing(env.dirs.root)), 0)
    assert_true(String(URI) in read(join(staging, "apt/main.sources")))


# Proves the checks run in section 4.3's order: the update, the architecture, the stanza, the
# dependency check under the installer lock, then the download and the package's own checks;
# only the dependency check holds the lock; nothing is downloaded before it.
# Catches a download before the simulation, or a run of the stage under the host-wide lock that
# does not need it.
def test_the_simulation_runs_before_any_download_and_under_the_installer_lock() raises:
    var env = Env("apt-order")
    _ = env.installed(deb(V1), RUN1())
    var calls = env.host.calls()
    var want: List[String] = [
        "apt-get update",
        "dpkg --print-architecture",
        "apt-cache show",
        "apt-get simulate",
        "apt-get download",
        "dpkg-deb --field",
        "dpkg-deb --extract",
    ]
    for i in range(7):
        assert_equal(calls[i].label, want[i])
        assert_equal(calls[i].locked, calls[i].label == "apt-get simulate", calls[i].label)
    for i in range(8, len(calls)):
        assert_true(calls[i].locked, calls[i].label + " ran without the installer lock")


# Proves a package that is installed and held is updated: the simulation passes the option that
# lets it change a held package.
# Catches a stage that refuses an update of a held package.
def test_a_held_package_is_updated() raises:
    var env = Env("apt-held")
    _ = env.installed(deb(V1), RUN1())
    assert_true(env.host.installed(PACKAGE).value().held)
    var planned = env.staged(deb(V2), RUN1())
    _ = env.installer().activate(planned.order, planned.dir)
    var now = env.host.installed(PACKAGE).value().copy()
    assert_equal(now.version, V2)
    assert_true(now.held)


# Proves an order whose repository is not an entry of the host's configuration is
# `repository_unknown`, failed, environment, before any tool runs.
# Catches an unknown repository that reaches apt, or is a failure of the release.
def test_an_unknown_repository_is_refused_before_anything_runs() raises:
    var env = Env("apt-repo-unknown")
    var order = env.publish(deb(V1))
    order.repository = "elsewhere"
    var failure = _refused(env, order)
    assert_failure(failure, Reason.REPOSITORY_UNKNOWN, Class.ENVIRONMENT, Outcome.FAILED)
    assert_equal(len(env.host.calls()), 0)


# Proves a repository that cannot be reached is `fetch_failed`, deferred, after the update and
# before any other run.
# Catches an unreachable repository that fails the release instead of deferring it.
def test_an_unreachable_repository_defers() raises:
    var env = Env("apt-unreachable")
    var order = env.publish(deb(V1))
    env.host.set_health(URI, Health.unreachable())
    var failure = _refused(env, order)
    assert_failure(failure, Reason.FETCH_FAILED, Class.ENVIRONMENT, Outcome.DEFERRED)
    var labels = env.host.labels()
    assert_equal(len(labels), 1)
    assert_equal(labels[0], "apt-get update")


# Proves a repository the host has no entry for in its configuration as seen by apt (the work
# directory's sources name a URI the fake does not serve) is also a fetch failure.
# Catches a URI nobody serves that is read as an empty index.
def test_a_uri_nobody_serves_defers() raises:
    var env = Env("apt-nobody")
    var order = env.publish(deb(V1))
    env.host.clear_repos()
    var failure = _refused(env, order)
    assert_failure(failure, Reason.FETCH_FAILED, Class.ENVIRONMENT, Outcome.DEFERRED)


# Proves each form of apt's signature failure, gpgv's four tokens, sqv's two and the two
# `Valid-Until` and "no longer signed" lines, is `signature`, failed, environment, and that
# nothing is downloaded.
# Catches a signature failure read from one spelling only, or one that is deferred.
def test_every_signature_failure_is_a_signature_reason() raises:
    var sigs = Sig.all()
    assert_equal(len(sigs), 8)
    for sig in sigs:
        var env = Env("apt-signature")
        var order = env.publish(deb(V1))
        env.host.set_health(URI, Health.signature(sig))
        var failure = _refused(env, order)
        assert_failure(failure, Reason.SIGNATURE, Class.ENVIRONMENT, Outcome.FAILED)
        var labels = env.host.labels()
        assert_equal(len(labels), 1, sig.name())
        assert_equal(labels[0], "apt-get update")


# Proves a version the index does not list is `not_in_repository`, deferred, before any
# download.
# Catches a missing version that is a failure of the release, or a download of nothing.
def test_a_missing_version_is_not_in_the_repository() raises:
    var env = Env("apt-missing")
    _ = env.publish(deb(V2))
    var wanted = order(deb(V1), RUN1())
    var failure = _refused(env, wanted)
    assert_failure(failure, Reason.NOT_IN_REPOSITORY, Class.ENVIRONMENT, Outcome.DEFERRED)
    assert_false(env.has_run("apt-get download"))


# Proves a version listed for another architecture only is `not_in_repository` too, and the
# same stanza for `all` is accepted.
# Catches an architecture that is not compared, or `all` refused.
def test_a_stanza_of_another_architecture_only_is_not_in_the_repository() raises:
    var env = Env("apt-arch")
    var package = deb(V1)
    var order = env.publish(package)
    env.host.set_entries_arch("arm64")
    var failure = _refused(env, order)
    assert_failure(failure, Reason.NOT_IN_REPOSITORY, Class.ENVIRONMENT, Outcome.DEFERRED)
    env.host.set_entries_arch("all")
    _ = env.stage(order).ok()


# Proves a package whose index digest is not the order's pin is `package_digest_mismatch`,
# failed, release, and nothing is downloaded.
# Catches a pin that is not compared with the index before the download.
def test_an_index_digest_other_than_the_pin_is_refused() raises:
    var env = Env("apt-digest")
    var order = env.publish(deb(V1))
    env.host.set_entries_sha256(_zeros())
    var failure = _refused(env, order)
    assert_failure(failure, Reason.PACKAGE_DIGEST_MISMATCH, Class.RELEASE, Outcome.FAILED)
    assert_false(env.has_run("apt-get download"))


# Proves a downloaded file that is not the pin is `store_digest_mismatch`, deferred.
# Catches a file taken for the package without being hashed against the pin.
def test_downloaded_bytes_that_are_not_the_pin_defer() raises:
    var env = Env("apt-store")
    var order = env.publish(deb(V1))
    env.host.set_download(Download.WRONG_BYTES)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.STORE_DIGEST_MISMATCH, Class.ENVIRONMENT, Outcome.DEFERRED)
    assert_false(env.has_run("dpkg-deb --field"))


# Proves apt's own hash failure on the download is `store_digest_mismatch`, deferred.
# Catches apt's `Hash Sum mismatch` read as a fetch failure.
def test_apts_hash_failure_defers() raises:
    var env = Env("apt-hash")
    var order = env.publish(deb(V1))
    env.host.set_download(Download.HASH_FAILURE)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.STORE_DIGEST_MISMATCH, Class.ENVIRONMENT, Outcome.DEFERRED)


# Proves a download that fails otherwise is `fetch_failed`, deferred.
# Catches a failed download that is a failure of the release.
def test_a_download_that_cannot_reach_the_repository_defers() raises:
    var env = Env("apt-download-fails")
    var order = env.publish(deb(V1))
    env.host.set_download(Download.UNREACHABLE)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.FETCH_FAILED, Class.ENVIRONMENT, Outcome.DEFERRED)


# Proves an index size one over `max_package_bytes` is `package_too_large`, failed, release,
# with nothing downloaded, and a size of exactly `max_package_bytes` is accepted.
# Catches a limit that is exclusive, or one checked after the download.
def test_the_size_limit_is_inclusive() raises:
    var env = Env("apt-size")
    var order = env.publish(deb(V1))
    env.host.set_entries_size(MAX + 1)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.PACKAGE_TOO_LARGE, Class.RELEASE, Outcome.FAILED)
    assert_false(env.has_run("apt-get download"))
    env.host.set_entries_size(MAX)
    _ = env.stage(order).ok()


def _wrong_field(which: Int) -> Deb:
    """The package `mdm 1.4.0-1 amd64` with the field `which` (0 Package, 1 Version, 2 Architecture) changed."""
    if which == 0:
        return deb(V1).with_package("other")
    if which == 1:
        return deb(V1).with_version("9.9-1")
    return deb(V1).with_arch("arm64")


# Proves a package whose control fields are not the order's is `manifest_invalid`, failed,
# release, one case for each of Package, Version and Architecture, and architecture `all` is
# accepted.
# Catches a control field that is not compared with the order, or `all` refused.
def test_each_control_field_is_checked_and_all_is_accepted() raises:
    var names: List[String] = ["Package", "Version", "Architecture"]
    for which in range(3):
        var env = Env("apt-fields")
        var package = _wrong_field(which)
        var order = env.publish(package)
        # The index says what the order asks; the file says otherwise.
        env.host.set_entries_identity(PACKAGE, V1, "amd64")
        order.package = PACKAGE
        order.package_version = V1
        var failure = _refused(env, order)
        assert_failure(failure, Reason.MANIFEST_INVALID, Class.RELEASE, Outcome.FAILED)
        assert_true("not mdm 1.4.0-1" in failure.detail(), names[which] + ": " + String(failure))
    var env = Env("apt-fields-all")
    var all = deb(V1).with_arch("all")
    var order = env.publish(all)
    env.host.set_entries_arch("amd64")
    _ = env.stage(order).ok()


# Proves another service's record of the package is `package_conflict`, failed, release, before
# any tool runs.
# Catches two services installing one package, or a conflict found after a tool ran.
def test_a_package_another_service_records_is_a_conflict() raises:
    var env = Env("apt-conflict")
    var order = env.publish(deb(V1))
    env.records.put("web", PackageRecord("apt", PACKAGE, V1, REPO, List[String](), False))
    var before = env.snapshot()
    var result = env.stage(order)
    var failure = result.refusal()
    assert_failure(failure, Reason.PACKAGE_CONFLICT, Class.RELEASE, Outcome.FAILED)
    assert_equal(len(env.host.calls()), 0)
    assert_true(env.snapshot() == before)


# Proves an unmet dependency in the simulation is `dependency_missing`, failed, environment,
# and nothing is downloaded.
# Catches an unmet dependency that is downloaded and installed anyway.
def test_an_unmet_dependency_is_missing() raises:
    var env = Env("apt-unmet")
    var order = env.publish(deb(V1))
    env.host.set_unmet(True)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.DEPENDENCY_MISSING, Class.ENVIRONMENT, Outcome.FAILED)
    assert_false(env.has_run("apt-get download"))


# Proves a simulation that would install, configure, remove or downgrade another package is
# `dependency_changes`, failed, environment, one case for each verb, nothing downloaded.
# Catches a verb of apt's simulation that is not read as a change of another package.
def test_a_simulation_that_touches_another_package_changes_dependencies() raises:
    var extras: List[String] = [
        "Inst libfoo (2.0 main [amd64])",
        "Remv libold [1.0]",
        "Conf libbar (3.1 main [amd64])",
        "Inst other [2.0] (1.0 main [amd64])",
        "Purg libgone [1.0]",
    ]
    for extra in extras:
        var env = Env("apt-changes")
        var order = env.publish(deb(V1))
        var lines: List[String] = [extra]
        env.host.set_sim_extra(lines^)
        var failure = _refused(env, order)
        assert_failure(failure, Reason.DEPENDENCY_CHANGES, Class.ENVIRONMENT, Outcome.FAILED)
        assert_false(env.has_run("apt-get download"), extra)


# Proves a dpkg lock held at the simulation is `package_manager_busy`, deferred, environment.
# Catches a held lock that fails the release.
def test_a_held_dpkg_lock_defers() raises:
    var env = Env("apt-busy")
    var order = env.publish(deb(V1))
    env.host.set_busy("simulate", 1)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.PACKAGE_MANAGER_BUSY, Class.ENVIRONMENT, Outcome.DEFERRED)


# Proves an interrupted dpkg is `dpkg_interrupted`, failed, environment, and hostkeeper runs
# nothing host-wide to mend it.
# Catches a stage that runs `dpkg --configure -a` or goes on to download.
def test_an_interrupted_dpkg_is_refused() raises:
    var env = Env("apt-interrupted")
    var order = env.publish(deb(V1))
    env.host.set_interrupted(True)
    var failure = _refused(env, order)
    assert_failure(failure, Reason.DPKG_INTERRUPTED, Class.ENVIRONMENT, Outcome.FAILED)
    assert_false(env.has_run("apt-get download"))


# Proves no stage run is allowed the network but the two fetches, also when the stage fails.
# Catches a run of a failed stage that keeps the network.
def test_a_failed_stage_still_fetches_only_with_its_two_commands() raises:
    var env = Env("apt-fail-network")
    var order = env.publish(deb(V1))
    env.host.set_unmet(True)
    _ = _refused(env, order)
    for call in env.host.calls():
        var fetch = call.run.network == Network.FETCH
        assert_equal(fetch, call.label == "apt-get update" or call.label == "apt-get download")


# Proves `pin_of` answers the index's SHA-256 of the order's package version whatever pin the
# order carries, downloads nothing and changes nothing on the host, and refuses a version the
# index does not list with `not_in_repository`.
# Catches a pin read from the order instead of the index, which would pin an adopted package to
# a digest nobody checked, and a lookup that fetches the package.
def test_the_pin_of_a_version_is_the_indexs_digest_and_nothing_is_downloaded() raises:
    var env = Env("apt-pin-of")
    var package = deb(V1)
    var order = env.publish(package)
    var pin = order.pin
    order.pin = _zeros()
    var before = env.snapshot()
    assert_equal(env.installer().pin_of(order), pin)
    env.assert_unchanged(before)
    assert_false(env.has_run("apt-get download"))
    order.package_version = V2
    var failure = env.pin_of_refusal(order)
    assert_true(failure.reason() == Reason.NOT_IN_REPOSITORY)


# New in the Mojo port. Proves a `pin_of` of a version listed for another architecture only is
# `not_in_repository` as the stage is, with its token first in the text, and `all` is the host's. Catches a `pin_of` that ignores the architecture the
# stage checks.
def test_pin_of_checks_the_architecture_the_stage_checks() raises:
    var env = Env("apt-pin-of-arch")
    var order = env.publish(deb(V1))
    env.host.set_entries_arch("arm64")
    var failure = env.pin_of_refusal(order)
    assert_true(failure.reason() == Reason.NOT_IN_REPOSITORY)
    assert_true(String(failure).startswith("not_in_repository: "))
    env.host.set_entries_arch("all")
    assert_equal(env.installer().pin_of(order), order.pin)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
