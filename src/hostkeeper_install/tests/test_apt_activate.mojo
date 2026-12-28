# =============================================================================
# test_apt_activate.mojo -- `activate` of the apt installer: the install from the version's
# own copy, the hold, the enablement, the record, the rollback and a crash between the install
# and the record.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/activate.rs (all thirteen tests, under the
# same names), on the scripted apt-get of `hostkeeper_install.fakes_apt` and the `Env` of
# `hostkeeper_install.fakes_env`. A fault the Rust test sets through a function pointer in a
# table is the number of its case here (`_fault(env, which)`).
#
# New in the Mojo port: the bound of the install run, which is the step's bound and the installer's
# lock wait together (the Rust test of it is in commands.rs).
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, unlink

from hostkeeper_install.fakes_apt import Deb, Health, served_dir
from hostkeeper_install.fakes_env import (
    ACTIVATE_SECS,
    PACKAGE,
    REMOVE_SECS,
    REPO,
    RUN1,
    RUN3,
    SERVICE,
    URI,
    V1,
    V2,
    V3,
    Env,
    assert_failure,
    at_root,
    deb,
    exists,
    index_of,
    is_dir,
    is_link,
    link_target,
    mdm_deb,
    run3_links,
    service,
)
from hostkeeper_install.repository_outcome import Class, Outcome, Reason
from hostkeeper_install.repository_record import PackageRecord


def _link(env: Env, link: String) raises -> Optional[String]:
    """Where the host's link `link` leads, as written."""
    return link_target(at_root(env, link))


def _unit_names() -> List[String]:
    var out: List[String] = ["mdm.service", "mdm-worker.service", "mdm.timer"]
    return out^


# Proves an activate records the version pending before the install, installs with no download,
# shows the version, holds it, enables the run units by real links under the host's root,
# reloads the service manager, and records it done with its links; every run is offline, under
# the installer lock.
# Catches an install before the pending record, a download in the activate, a hold before the
# database shows the version, or a done record before the reload.
def test_an_activate_installs_holds_enables_and_records() raises:
    var env = Env("apt-activate")
    var planned = env.staged(mdm_deb(V1), RUN3())
    var activated = env.installer().activate(planned.order, planned.dir)
    assert_false(Bool(activated.drift))
    var held = env.host.installed(PACKAGE).value().copy()
    assert_equal(held.version, V1)
    assert_equal(held.state, "i")
    assert_true(held.held)
    var record = env.records.get(SERVICE).value().copy()
    assert_true(record == PackageRecord("apt", PACKAGE, V1, REPO, run3_links(), False))
    var links: List[String] = [
        "multi-user.target.wants/mdm.service",
        "multi-user.target.wants/mdm-worker.service",
        "timers.target.wants/mdm.timer",
    ]
    var units = _unit_names()
    for i in range(3):
        var target = _link(env, "/etc/systemd/system/" + links[i])
        assert_equal(target.value(), "/usr/lib/systemd/system/" + units[i])
    var log = env.event_log()
    assert_true(index_of(log, "save pending " + String(V1)) < index_of(log, "run apt-get install"))
    assert_true(index_of(log, "run apt-get install") < index_of(log, "run apt-mark hold"))
    assert_true(index_of(log, "run apt-mark hold") < index_of(log, "run systemctl daemon-reload"))
    assert_true(index_of(log, "run systemctl daemon-reload") < index_of(log, "save done " + String(V1)))
    var install = env.host.calls_of("apt-get install")[0].copy()
    var flags: List[String] = ["--no-download", "--allow-downgrades", "--allow-change-held-packages", "-y"]
    for flag in flags:
        assert_true(flag in install.run.args, flag)
    assert_true("Dpkg::Options::=--force-confold" in install.run.args)
    var calls = env.host.calls()
    for i in range(8, len(calls)):
        assert_true(calls[i].locked, calls[i].label)
    assert_equal(len(env.host.calls_of("apt-get download")), 1, "the stage's download only")
    assert_equal(len(env.host.calls_of("apt-get update")), 1, "no fetch in the activate")


# Proves an activate run twice is the same as run once: the host's packages, the record and the
# links are equal after the second run, which finds no drift.
# Catches an activate that is not idempotent, which a crash and a re-sent order would expose.
def test_an_activate_twice_is_an_activate_once() raises:
    var env = Env("apt-idempotent")
    var planned = env.staged(mdm_deb(V1), RUN3())
    _ = env.installer().activate(planned.order, planned.dir)
    var once = env.snapshot()
    var second = env.installer().activate(planned.order, planned.dir)
    assert_false(Bool(second.drift))
    assert_true(env.snapshot() == once)


# Proves a later version that adds a run unit has it enabled, and a later one that drops it
# has its link taken away and out of the record, the others kept.
# Catches a link of a dropped unit that outlives its version, or an added unit left unlinked.
def test_a_run_unit_added_is_enabled_and_one_dropped_loses_its_link() raises:
    var env = Env("apt-units-change")
    var p1 = env.staged(mdm_deb(V1), RUN1())
    _ = env.installer().activate(p1.order, p1.dir)
    assert_equal(len(env.records.get(SERVICE).value().links), 1)
    var p2 = env.staged(mdm_deb(V2), RUN3())
    _ = env.installer().activate(p2.order, p2.dir)
    assert_true(env.records.get(SERVICE).value().links == run3_links())
    assert_true(is_link(at_root(env, "/etc/systemd/system/timers.target.wants/mdm.timer")))
    var two: List[String] = ["mdm.service", "mdm-worker.service"]
    var p3 = env.staged(mdm_deb(V3), two)
    _ = env.installer().activate(p3.order, p3.dir)
    assert_equal(len(env.records.get(SERVICE).value().links), 2)
    assert_false(exists(at_root(env, "/etc/systemd/system/timers.target.wants/mdm.timer")))
    assert_true(is_link(at_root(env, "/etc/systemd/system/multi-user.target.wants/mdm-worker.service")))


# Proves a link that is already there and that hostkeeper did not write is left as it is and
# not recorded, a link of another target included, and a recorded link that was replaced by
# something else is no longer claimed.
# Catches a foreign link overwritten or claimed by the record, which a remove would then delete.
def test_a_link_not_written_by_hostkeeper_is_left_and_not_recorded() raises:
    var env = Env("apt-foreign-link")
    var wants = at_root(env, "/etc/systemd/system/multi-user.target.wants")
    mkdir_p(wants)
    symlink("/usr/lib/systemd/system/mdm.service", join(wants, "mdm.service"))
    symlink("/elsewhere", join(wants, "mdm-worker.service"))
    var planned = env.staged(mdm_deb(V1), RUN3())
    _ = env.installer().activate(planned.order, planned.dir)
    var links = env.records.get(SERVICE).value().links.copy()
    assert_equal(len(links), 1)
    assert_true("/etc/systemd/system/timers.target.wants/mdm.timer" in links)
    var kept = _link(env, "/etc/systemd/system/multi-user.target.wants/mdm-worker.service")
    assert_equal(kept.value(), "/elsewhere")
    # A link hostkeeper recorded, replaced since by one that points elsewhere, is not claimed.
    unlink(join(wants, "mdm.service"))
    symlink("/elsewhere", join(wants, "mdm.service"))
    var timer = at_root(env, "/etc/systemd/system/timers.target.wants/mdm.timer")
    unlink(timer)
    symlink("/elsewhere", timer)
    _ = env.installer().activate(planned.order, planned.dir)
    assert_equal(len(env.records.get(SERVICE).value().links), 0)


# Proves a crash between the install and the record resumes to the same state: the second save
# fails after the install, the record stays pending, and an activate again ends exactly where an
# activate that did not crash ends; a pending record is no drift.
# Catches an activate that cannot be run again after a crash, or one that ends elsewhere.
def test_a_crash_between_the_install_and_the_record_resumes() raises:
    var crashed = Env("apt-crash")
    var planned = crashed.staged(mdm_deb(V1), RUN3())
    crashed.records.fail_save_nth(1)
    var failure = crashed.activate_refusal(planned.order, planned.dir)
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_true(failure.detail().startswith("the installed record"))
    assert_true(crashed.records.get(SERVICE).value().pending)
    assert_equal(crashed.host.installed(PACKAGE).value().version, V1)
    var drift = crashed.installer().drift(service(SERVICE), PACKAGE, 5)
    assert_false(Bool(drift))
    var resumed = crashed.installer().activate(planned.order, planned.dir)
    assert_false(Bool(resumed.drift))

    var calm = Env("apt-no-crash")
    var again = calm.staged(mdm_deb(V1), RUN3())
    _ = calm.installer().activate(again.order, again.dir)
    var a = crashed.snapshot()
    var b = calm.snapshot()
    assert_true(a.installed == b.installed)
    assert_true(a.root == b.root)
    var ra = a.record_of(SERVICE).value().copy()
    var rb = b.record_of(SERVICE).value().copy()
    assert_equal(ra.version, rb.version)
    assert_equal(ra.repository, rb.repository)
    assert_equal(ra.pending, rb.pending)


# Proves the links a run wrote before it crashed are the record's after the activate that
# resumes it: the resumed record names every link, so a remove takes them away.
# Catches a resumed record that forgets the links of the crashed run, which a remove leaves behind.
def test_a_resumed_activate_records_the_links_the_crashed_run_wrote() raises:
    var env = Env("apt-crash-links")
    var planned = env.staged(mdm_deb(V1), RUN3())
    env.records.fail_save_nth(1)
    _ = env.activate_refusal(planned.order, planned.dir)
    _ = env.installer().activate(planned.order, planned.dir)
    assert_true(env.records.get(SERVICE).value().links == run3_links())
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    for link in run3_links():
        assert_false(is_link(at_root(env, link)), link + " outlived the remove")


# Proves a maintainer script that fails is `dpkg_error`, failed, release, quoting apt's last
# error line; the rollback is an activate of the previous version's directory, which runs no
# update and no download, works with the repository emptied, and leaves the previous version
# installed, held, enabled and recorded.
# Catches a rollback that needs the repository, or leaves the failed version recorded.
def test_a_failing_maintainer_script_rolls_back_with_no_fetch() raises:
    var env = Env("apt-rollback")
    var o1 = env.installed(mdm_deb(V1), RUN1())
    var o2 = env.staged(mdm_deb(V2), RUN3())
    env.host.set_script_fails_for(V2)
    var failure = env.activate_refusal(o2.order, o2.dir)
    assert_failure(failure, Reason.DPKG_ERROR, Class.RELEASE, Outcome.FAILED)
    assert_true("Sub-process /usr/bin/dpkg returned an error code (1)" in failure.detail())
    assert_equal(env.host.installed(PACKAGE).value().state, "F")
    env.host.empty_repositories()
    var mark = len(env.host.labels())
    _ = env.installer().activate(o1.order, o1.dir)
    var after = List[String]()
    var labels = env.host.labels()
    for i in range(mark, len(labels)):
        after.append(labels[i])
    var fetches: List[String] = ["apt-get update", "apt-get download", "apt-cache show", "apt-get simulate"]
    for fetch in fetches:
        assert_false(fetch in after, fetch + " ran in the rollback")
    assert_true("apt-get install" in after)
    var now = env.host.installed(PACKAGE).value().copy()
    assert_equal(now.version, V1)
    assert_equal(now.state, "i")
    assert_true(now.held)
    var record = env.records.get(SERVICE).value().copy()
    assert_equal(record.version, V1)
    assert_false(record.pending)
    assert_equal(len(record.links), 1)


# Proves a rollback to a version a repository no longer lists, whose index's `Valid-Until` has
# passed, installs from the kept copy: the install is told the validity check is off.
# Catches a rollback that is refused for an expired index it never reads.
def test_a_rollback_does_not_ask_the_repository_or_its_validity() raises:
    var env = Env("apt-rollback-valid")
    var o1 = env.installed(deb(V1), RUN1())
    env.host.empty_repositories()
    env.host.set_health(URI, Health.unreachable())
    _ = env.installer().activate(o1.order, o1.dir)
    var install = env.host.calls_of("apt-get install")[1].run.copy()
    var found = False
    for i in range(len(install.args) - 1):
        if install.args[i] == "-o" and install.args[i + 1] == "Acquire::Check-Valid-Until=false":
            found = True
    assert_true(found, "the install is told the validity check is off")
    assert_equal(len(env.host.calls_of("apt-get update")), 1)


# Proves a first install that fails is taken off with a purge: the failed activate leaves a
# pending record and a half-configured package, and a remove purges it and drops the record.
# Catches a first install that fails and leaves a package nothing removes.
def test_a_first_install_that_fails_is_removed_by_a_purge() raises:
    var env = Env("apt-first-fails")
    var planned = env.staged(deb(V1), RUN1())
    env.host.set_script_fails_for(V1)
    var failure = env.activate_refusal(planned.order, planned.dir)
    assert_true(failure.reason() == Reason.DPKG_ERROR)
    var removed = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_false(Bool(removed.drift), "a pending record names no drift")
    assert_false(Bool(env.host.installed(PACKAGE)))
    assert_false(Bool(env.records.get(SERVICE)))


def _fault(env: Env, which: Int):
    """The fault of case `which` of the install the database does not show: another version
    (0), half-configured (1), no package (2)."""
    if which == 0:
        env.host.set_leaves("0.9-1")
    elif which == 1:
        env.host.set_incomplete(True)
    else:
        env.host.set_noop(True)


# Proves an install that exits 0 but leaves another version, a half-configured package or no
# package is `dpkg_error`, failed, release, naming what the database shows.
# Catches an install taken for done on the word of its exit code.
def test_an_install_the_database_does_not_show_is_a_dpkg_error() raises:
    var whats: List[String] = ["another version", "half-configured", "no package"]
    var shown: List[String] = ["0.9-1 (installed)", "(not fully installed)", "no version"]
    for which in range(3):
        var env = Env("apt-not-shown")
        var planned = env.staged(deb(V1), RUN1())
        _fault(env, which)
        var failure = env.activate_refusal(planned.order, planned.dir)
        assert_failure(failure, Reason.DPKG_ERROR, Class.RELEASE, Outcome.FAILED)
        assert_true(shown[which] in failure.detail(), whats[which] + ": " + String(failure))
        assert_false(env.has_run("apt-mark hold"), whats[which] + ": held")


# Proves the lock held past the bound at the install is `package_manager_busy`, an interrupted
# dpkg is `dpkg_interrupted` and an unmet dependency at the install is `dependency_missing`.
# Catches a host state at the install that is reported as an error of the package.
def test_the_install_reports_the_hosts_state() raises:
    var reasons: List[Reason] = [Reason.PACKAGE_MANAGER_BUSY, Reason.DPKG_INTERRUPTED, Reason.DEPENDENCY_MISSING]
    for which in range(3):
        var env = Env("apt-install-state")
        var planned = env.staged(deb(V1), RUN1())
        if which == 0:
            env.host.set_busy("install", 1)
        elif which == 1:
            env.host.set_interrupted(True)
        else:
            env.host.set_unmet(True)
        var failure = env.activate_refusal(planned.order, planned.dir)
        assert_true(failure.reason() == reasons[which], String(failure))


# Proves a version's copy of the index holds the index's bytes when apt left it as a link to the
# repository's file (an uncompressed index of a `file:` repository): with the served file gone,
# the activate still finds the package in the version directory's copy and installs it.
# Catches a copy that skips a linked index, after which every activate is `Unable to locate
# package` (as on a host whose apt keeps such an index uncompressed).
def test_an_index_apt_left_as_a_link_is_kept_as_its_bytes() raises:
    var env = Env("apt-index-link")
    env.host.set_index_as_link(True)
    var planned = env.staged(deb(V1), RUN1())
    var served = served_dir(env.dirs.work)
    assert_true(is_dir(served), "the fake served the index from outside the work directory")
    remove_tree(served)
    _ = env.installer().activate(planned.order, planned.dir)
    assert_equal(env.host.installed(PACKAGE).value().version, V1)


comptime CONFIG_HOOK = "/usr/lib/mdm/config-hook"
"""Where the config package of `_config_deb` installs its hook program."""


def _config_deb(version: String) -> Deb:
    """A config package of the service (hostgroups.md section 6.1): files under `/etc/mdm/` and a hook program, and no
    unit file."""
    return (
        Deb.new(PACKAGE, version, "amd64")
        .file("etc/mdm/mdm.toml", 0o644, "level = 1\n")
        .file("usr/lib/mdm/config-hook", 0o755, "#!/bin/sh\nexit 0\n")
        .member("md5sums")
    )


# Proves a config package, a hook command and no `run` unit, stages with its hook program found
# in the tree, and its activate installs, holds and records it done with no link: nothing is
# written under the service manager's directory and the record names no link.
# Catches an activate that needs a run unit to finish, or writes a link for none.
def test_a_hook_only_package_activates_with_no_link() raises:
    var env = Env("apt-activate-hook-only")
    var package = _config_deb(V1)
    var order = env.publish(package)
    order.run = List[String]()
    order.hook = Optional[String](String(CONFIG_HOOK))
    var result = env.stage(order)
    assert_true(result.ok().hook)
    var activated = env.installer().activate(order, result.dir)
    assert_false(Bool(activated.drift))
    var held = env.host.installed(PACKAGE).value().copy()
    assert_equal(held.version, V1)
    assert_true(held.held)
    var record = env.records.get(SERVICE).value().copy()
    assert_equal(len(record.links), 0)
    assert_false(record.pending)
    assert_false(exists(at_root(env, "/etc/systemd/system")))
    assert_true(env.has_run("systemctl daemon-reload"))


# New in the Mojo port. Proves the install run of an activate is bounded by the step's bound
# and the lock wait together, so apt waits for the lock the whole of the wait and the tool is
# not killed first. Catches an install bounded by the step's bound alone.
def test_the_install_run_is_bounded_by_the_step_bound_and_the_lock_wait() raises:
    var env = Env("apt-activate-bound")
    var planned = env.staged(deb(V1), RUN1())
    _ = env.installer().activate(planned.order, planned.dir)
    var install = env.host.calls_of("apt-get install")[0].run.copy()
    assert_equal(install.bound_secs, ACTIVATE_SECS + env.lock_wait_secs)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
