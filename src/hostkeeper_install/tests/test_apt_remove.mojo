# =============================================================================
# test_apt_remove.mojo -- `remove` and `retire` of the apt installer: the package released and
# purged whatever version is installed, the purge tried again while the lock is held, the links
# taken away and the record dropped.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/remove.rs (all thirteen tests, under the same
# names), on the scripted apt-get of `hostkeeper_install.fakes_apt`.
#
# New in the Mojo port: a remove whose record names links that are all gone already (a remove
# with nothing to take away).
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, mkdir_p, remove_tree, symlink, unlink

from hostkeeper_install.fakes_apt import Answer
from hostkeeper_install.fakes_env import (
    LOCK_WAIT_SECS,
    PACKAGE,
    REMOVE_SECS,
    RUN3,
    SERVICE,
    V1,
    Env,
    assert_failure,
    at_root,
    exists,
    is_file,
    is_link,
    mdm_deb,
    run3_links,
    service,
    write,
)
from hostkeeper_install.repository import Drift
from hostkeeper_install.repository_outcome import Class, Outcome, Reason
from hostkeeper_install.repository_tools import LockWait, Tool, ToolOutput


def _installed_env(name: String) raises -> Env:
    var env = Env(name)
    _ = env.installed(mdm_deb(V1), RUN3())
    return env^


def _some(text: String) -> Optional[String]:
    return Optional[String](text)


def _twos(n: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(n):
        out.append(2)
    return out^


def _same(got: List[UInt64], want: List[UInt64]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


# Proves a remove lifts the hold and then purges, takes away the links hostkeeper wrote,
# reloads, and drops the record, in that order; it reports no drift for the recorded version.
# Catches a purge before the unhold, a record dropped before the links are gone, or a drift
# reported for a package at the version the record names.
def test_a_remove_unholds_purges_unlinks_and_clears() raises:
    var env = _installed_env("apt-remove")
    var mark = len(env.event_log())
    var removed = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_false(Bool(removed.drift))
    var log = env.event_log()
    var want: List[String] = [
        "run dpkg-query",
        "run apt-mark unhold",
        "run dpkg --purge",
        "run systemctl daemon-reload",
        "clear",
    ]
    assert_equal(len(log) - mark, len(want))
    for i in range(len(want)):
        assert_equal(log[mark + i], want[i])
    assert_false(Bool(env.host.installed(PACKAGE)))
    assert_false(Bool(env.records.get(SERVICE)))
    for link in run3_links():
        assert_false(exists(at_root(env, link)))
    var calls = env.host.calls()
    for i in range(13, len(calls)):
        assert_true(calls[i].locked, "under the installer lock: " + calls[i].label)


# Proves a remove purges whatever version is installed and reports the drift: the version found
# and the one recorded.
# Catches a remove that refuses a package a person moved, or purges it unreported.
def test_a_remove_purges_a_version_it_did_not_set_and_reports_it() raises:
    var env = _installed_env("apt-remove-drift")
    env.host.set_installed(PACKAGE, "9.9-1", "i", False)
    var removed = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_true(removed.drift.value() == Drift(_some("9.9-1"), _some(V1)))
    assert_false(Bool(env.host.installed(PACKAGE)))


# Proves a service with no record is a no-op: no tool runs, nothing is changed.
# Catches a remove of a service that was never installed that runs apt.
def test_a_remove_without_a_record_does_nothing() raises:
    var env = Env("apt-remove-nothing")
    var removed = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_false(Bool(removed.drift))
    assert_equal(len(env.host.calls()), 0)


# Proves a recorded package that is no longer installed is purged all the same, with no
# `unhold`, and reported as drift with `found` none.
# Catches an unhold of a package the database does not hold, which apt-mark refuses.
def test_a_remove_of_a_package_already_gone_skips_the_unhold() raises:
    var env = _installed_env("apt-remove-gone")
    env.host.clear_installed()
    var removed = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_true(removed.drift.value() == Drift(Optional[String](), _some(V1)))
    assert_equal(len(env.host.calls_of("apt-mark unhold")), 0)
    assert_equal(len(env.host.calls_of("dpkg --purge")), 1)


# Proves the purge is tried again while the lock is held: dpkg holding the lock for three
# tries is three pauses of two seconds on the installer's clock, then the purge that gets it,
# and the package is gone; the wait is reported once, at its start, naming dpkg, the bound and
# the holder dpkg printed.
# Catches a purge that gives up at the first lock it finds, or a wait that is never reported.
def test_a_purge_is_tried_again_while_busy() raises:
    var env = _installed_env("apt-remove-busy")
    env.host.set_busy("purge", 3)
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_true(_same(env.pause.calls(), _twos(3)))
    assert_equal(len(env.host.calls_of("dpkg --purge")), 4)
    assert_false(Bool(env.host.installed(PACKAGE)))
    var waits = env.pause.waits()
    assert_equal(len(waits), 1)
    assert_true(
        waits[0]
        == LockWait(
            Tool.DPKG,
            0,
            LOCK_WAIT_SECS,
            "dpkg: error: dpkg frontend lock was locked by another process with pid 4321",
        )
    )


# Proves a purge that stays busy for all of `lock_wait_secs` is `package_manager_busy`,
# deferred, environment, after a try at every two seconds of the wait (six tries, five pauses
# for ten seconds), with the record and the links still there; a wait of one second is two
# tries one second apart, the wait reported once.
# Catches a wait that runs past its bound, or a lock held to the end that is a failure of the
# release.
def test_a_purge_busy_past_its_tries_defers() raises:
    var env = _installed_env("apt-remove-busy-long")
    env.host.set_busy("purge", 99)
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_failure(failure, Reason.PACKAGE_MANAGER_BUSY, Class.ENVIRONMENT, Outcome.DEFERRED)
    assert_equal(
        failure.detail(),
        "the package manager's lock was held for 10s of 10s (dpkg): dpkg: error: dpkg frontend "
        "lock was locked by another process with pid 4321",
    )
    assert_true(_same(env.pause.calls(), _twos(5)), "six tries, five pauses")
    assert_equal(len(env.host.calls_of("dpkg --purge")), 6)
    assert_true(Bool(env.records.get(SERVICE)))
    assert_true(Bool(env.host.installed(PACKAGE)))
    for link in run3_links():
        assert_true(is_link(at_root(env, link)))

    var short = _installed_env("apt-remove-busy-short")
    short.lock_wait_secs = 1
    short.host.set_busy("purge", 99)
    var again = short.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(again.reason() == Reason.PACKAGE_MANAGER_BUSY)
    assert_true(
        again.detail().startswith("the package manager's lock was held for 1s of 1s (dpkg): "),
        String(again),
    )
    var one: List[UInt64] = [1]
    assert_true(_same(short.pause.calls(), one), "the whole second is waited")
    assert_equal(len(short.host.calls_of("dpkg --purge")), 2)
    assert_equal(len(short.pause.waits()), 1, "and the wait is reported")


# Proves a purge refused by a dependent package is `dependency_changes`, failed, environment,
# and an interrupted dpkg is `dpkg_interrupted`; the record stays.
# Catches a refused purge that drops the record of a package still installed.
def test_a_purge_refused_or_interrupted_keeps_the_record() raises:
    var env = _installed_env("apt-remove-refused")
    env.host.set_purge_refused(True)
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_failure(failure, Reason.DEPENDENCY_CHANGES, Class.ENVIRONMENT, Outcome.FAILED)
    assert_true(Bool(env.records.get(SERVICE)))
    env.host.set_purge_refused(False)
    env.host.set_interrupted(True)
    var interrupted = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_failure(interrupted, Reason.DPKG_INTERRUPTED, Class.ENVIRONMENT, Outcome.FAILED)
    assert_true(Bool(env.records.get(SERVICE)))


# Proves a remove takes away only what hostkeeper wrote: a link of the recorded set that is
# gone already is no error, a recorded path that is no link any more stays, and a link that was
# never recorded stays.
# Catches a remove that deletes an operator's file or link of the same path.
def test_a_remove_leaves_what_hostkeeper_did_not_write() raises:
    var env = Env("apt-remove-foreign")
    var wants = at_root(env, "/etc/systemd/system/multi-user.target.wants")
    mkdir_p(wants)
    symlink("/usr/lib/systemd/system/mdm.service", join(wants, "mdm.service"))
    _ = env.installed(mdm_deb(V1), RUN3())
    var timer = at_root(env, "/etc/systemd/system/timers.target.wants/mdm.timer")
    unlink(timer)
    var worker = join(wants, "mdm-worker.service")
    unlink(worker)
    write(worker, "an operator's file")
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_true(is_link(join(wants, "mdm.service")), "a link never recorded stays")
    assert_true(is_file(worker), "a file that is no link stays")
    assert_false(exists(timer))


# Proves a service manager that cannot reload fails the remove with `io_error` and keeps the
# record.
# Catches a record dropped for links that are gone while the service manager still has them.
def test_a_failed_reload_keeps_the_record() raises:
    var env = _installed_env("apt-remove-reload")
    env.host.answer("systemctl daemon-reload", 0, Answer.output(ToolOutput.exit(1, "")))
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_true("daemon-reload failed" in failure.detail())
    assert_true(Bool(env.records.get(SERVICE)))


# Proves a retire deletes the version directory, a read-only tree in it included, and its seal
# beside it, runs no tool, and leaves the installed package alone; a directory already gone is
# no error.
# Catches a retire that stops at a read-only tree, leaves the seal, or runs the package manager.
def test_a_retire_deletes_the_directory_and_its_seal_and_runs_no_tool() raises:
    var env = _installed_env("apt-retire")
    var calls = len(env.host.calls())
    var version_dir = join(env.scratch, "versions-1.3.0")
    var inner = join(version_dir, "tree/usr/bin")
    mkdir_p(inner)
    write(join(inner, "mdm"), "x")
    write(join(version_dir, "tree/link-target"), "x")
    symlink("link-target", join(version_dir, "tree/link"))
    var dirs: List[String] = [inner, join(version_dir, "tree/usr"), join(version_dir, "tree"), version_dir]
    for dir in dirs:
        chmod(dir, 0o555)
    var seal = join(env.scratch, "versions-1.3.0.seal")
    write(seal, "seal")
    env.installer().retire(version_dir)
    assert_false(exists(version_dir))
    assert_false(exists(seal))
    assert_equal(len(env.host.calls()), calls, "no tool ran")
    assert_equal(env.host.installed(PACKAGE).value().version, V1)
    env.installer().retire(version_dir)


# Proves a recorded link that cannot be inspected (its directory is a file now) fails the remove
# with `io_error` and keeps the record.
# Catches an error of the host's files that is read as a link that is gone.
def test_a_link_that_cannot_be_inspected_fails_the_remove() raises:
    var env = _installed_env("apt-remove-link-error")
    var wants = at_root(env, "/etc/systemd/system/multi-user.target.wants")
    remove_tree(wants)
    write(wants, "a file")
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_true(failure.detail().startswith("the units' enablement links"))
    assert_true(Bool(env.records.get(SERVICE)))


# Proves a purge that fails leaves the package held again, so nothing but hostkeeper moves it
# while its removal waits: a purge refused by a dependent and one stopped by an interrupted
# dpkg each end with the package installed and held.
# Catches a remove that releases the hold, fails to purge, and leaves the package to
# unattended upgrades.
def test_a_purge_that_fails_holds_the_package_again() raises:
    var names: List[String] = ["refused", "interrupted"]
    var reasons: List[Reason] = [Reason.DEPENDENCY_CHANGES, Reason.DPKG_INTERRUPTED]
    for which in range(2):
        var env = _installed_env("apt-remove-rehold-" + names[which])
        assert_true(env.host.installed(PACKAGE).value().held)
        if which == 0:
            env.host.set_purge_refused(True)
        else:
            env.host.set_interrupted(True)
        var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
        assert_true(failure.reason() == reasons[which], names[which])
        var left = env.host.installed(PACKAGE).value().copy()
        assert_true(left.held, names[which] + ": held again")


# Proves a failed purge of a package that is no longer installed holds nothing: the package
# was removed by hand, the purge is stopped by an interrupted dpkg, and no `apt-mark` runs.
# Catches a remove that marks a package hold that the database does not hold.
def test_a_failed_purge_of_a_package_gone_holds_nothing() raises:
    var env = _installed_env("apt-remove-gone-fails")
    env.host.remove_installed(PACKAGE)
    env.host.set_interrupted(True)
    var before = len(env.host.calls())
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(failure.reason() == Reason.DPKG_INTERRUPTED)
    assert_false(Bool(env.host.installed(PACKAGE)))
    var calls = env.host.calls()
    for i in range(before, len(calls)):
        assert_true(calls[i].run.tool != Tool.APT_MARK, "no hold or unhold ran")


# New in the Mojo port. Proves a remove whose recorded links are all gone already still purges,
# reloads and drops the record, and the second remove of the same service is the no-op of a
# service with no record. Catches a remove that needs a link to finish.
def test_a_remove_with_every_link_gone_still_finishes_and_a_second_does_nothing() raises:
    var env = _installed_env("apt-remove-no-links")
    for link in run3_links():
        unlink(at_root(env, link))
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_false(Bool(env.host.installed(PACKAGE)))
    assert_false(Bool(env.records.get(SERVICE)))
    var calls = len(env.host.calls())
    var again = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_false(Bool(again.drift))
    assert_equal(len(env.host.calls()), calls)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
