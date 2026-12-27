# =============================================================================
# test_apt_commands.mojo -- how every run of the apt installer is made: its options, its
# network, its confinement, its environment and the modes of what it keeps.
# =============================================================================
#
# The port of the first seven tests of crates/hostkeeper-install/tests/apt/commands.rs (from
# `every_apt_run_carries_every_option_of_the_work_directory` to
# `dpkg_deb_runs_write_only_the_tree_and_read_no_control_members`, under the same names). The
# other seven, which hold no apt run (the reasons' table, the tools, the output's last line, the
# host's pause, the record's JSON), are in test_apt_types.mojo.
#
# New in the Mojo port: the lock timeout of the options is the only option that changes with it,
# also at 0.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, mkdir_p

from hostkeeper_install.apt import options
from hostkeeper_install.fakes_env import (
    ACTIVATE_SECS,
    LOCK_WAIT_SECS,
    REMOVE_SECS,
    RUN1,
    RUN3,
    STAGE_SECS,
    SERVICE,
    V1,
    Env,
    deb,
    exists,
    files_in,
    mdm_deb,
    mode_of,
    service,
)
from hostkeeper_install.repository_tools import EnvVar, Network, Tool


def _full_install() raises -> Env:
    """Every call of one full install (the stage, then the activate) of a package with a run unit."""
    var env = Env("apt-commands")
    _ = env.installed(mdm_deb(V1), RUN3())
    return env^


def _starts_with(args: List[String], prefix: List[String]) -> Bool:
    if len(args) < len(prefix):
        return False
    for i in range(len(prefix)):
        if args[i] != prefix[i]:
            return False
    return True


def _pair(name: String, value: String) -> EnvVar:
    return EnvVar(name, value)


def _env_is(got: List[EnvVar], want: List[EnvVar]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


# Proves every apt run of a stage and an activate starts with exactly the options of section
# 4.2 for the service's work directory, whose dpkg lock timeout is the step's bound, but for
# the install, whose timeout is the installer's `lock_wait_secs` and whose run is bounded by the
# step's bound and that wait together; and that no argument names a host path for the lists,
# the caches or the sources.
# Catches a run that falls back to the host's `/etc/apt` or `/var/lib/apt`, or an install that
# waits for the lock for the step's bound rather than the daemon's setting.
def test_every_apt_run_carries_every_option_of_the_work_directory() raises:
    var env = _full_install()
    var work = env.work()
    var seen = 0
    for call in env.host.calls():
        if call.run.tool != Tool.APT_GET and call.run.tool != Tool.APT_CACHE:
            continue
        seen += 1
        var lock_secs = call.run.bound_secs
        if call.label == "apt-get install":
            assert_equal(call.run.bound_secs, ACTIVATE_SECS + LOCK_WAIT_SECS)
            lock_secs = LOCK_WAIT_SECS
        assert_true(_starts_with(call.run.args, options(work, lock_secs)), call.label)
        var host_paths: List[String] = ["/var/lib/apt", "/var/cache/apt", "/etc/apt", "/var/lib/dpkg"]
        for arg in call.run.args:
            for host_path in host_paths:
                assert_false(host_path in arg, call.label + ": " + arg)
    assert_equal(seen, 5, "update, show, simulate, download and install")


# Proves the options are the ones section 4.2 lists: the work directory's copy of the one entry
# as the only source, no trusted key, no preference, lists and archives in the work directory,
# no package cache, no unauthenticated or insecure repository, no recommends or suggests, the
# lock timeout of the bound, and apt kept as root (no sandbox user, who could not read a closed
# mirror or work directory).
# Catches an option that is dropped, respelled or reordered.
def test_the_options_are_those_of_section_4_2() raises:
    var w = String("/w/mdm")
    var wanted: List[String] = [
        "Dir::Etc::SourceList=/dev/null",
        "Dir::Etc::SourceParts=" + w + "/sources",
        "Dir::Etc::Trusted=/dev/null",
        "Dir::Etc::TrustedParts=" + w + "/empty",
        "Dir::Etc::Preferences=/dev/null",
        "Dir::Etc::PreferencesParts=" + w + "/empty",
        "Dir::State::Lists=" + w + "/lists",
        "Dir::Cache::Archives=" + w + "/archives",
        "Dir::Cache::pkgcache=",
        "Dir::Cache::srcpkgcache=",
        "APT::Get::AllowUnauthenticated=false",
        "Acquire::AllowInsecureRepositories=false",
        "Acquire::AllowDowngradeToInsecureRepositories=false",
        "APT::Install-Recommends=false",
        "APT::Install-Suggests=false",
        "DPkg::Lock::Timeout=77",
        "APT::Sandbox::User=root",
    ]
    var expected = List[String]()
    for option in wanted:
        expected.append("-o")
        expected.append(option)
    var got = options(w, 77)
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])


# New in the Mojo port. Proves the lock timeout is the number it is given, also 0, and no other
# option changes with it. Catches a timeout that is left out when it is 0.
def test_the_lock_timeout_is_the_only_option_that_changes() raises:
    var none = options("/w/mdm", 0)
    var some = options("/w/mdm", 5)
    assert_equal(len(none), len(some))
    var differing = 0
    for i in range(len(none)):
        if none[i] != some[i]:
            differing += 1
            assert_equal(none[i], "DPkg::Lock::Timeout=0")
            assert_equal(some[i], "DPkg::Lock::Timeout=5")
    assert_equal(differing, 1)


# Proves only `apt-get update` and `apt-get download` may reach the network, each confined to
# writing the work directory, and the download runs in the work directory's archives; every
# other run, the install and the purge included, is offline.
# Catches a run that keeps the network it has no use for, or a fetch that may write the host.
def test_only_the_update_and_the_download_fetch_and_both_are_confined() raises:
    var env = _full_install()
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    var work = env.work()
    var calls = env.host.calls()
    assert_equal(len(calls), 16)
    for call in calls:
        var fetching = call.label == "apt-get update" or call.label == "apt-get download"
        var expected = Network.FETCH if fetching else Network.OFFLINE
        assert_true(call.run.network == expected, call.label)
        if fetching:
            var writable = call.run.writable.value().copy()
            assert_equal(len(writable), 1, call.label)
            assert_equal(writable[0], work)
    var download = env.host.calls_of("apt-get download")[0].run.copy()
    assert_equal(download.working_dir.value(), join(work, "archives"))
    var labels: List[String] = ["apt-get install", "dpkg --purge"]
    for label in labels:
        var run = env.host.calls_of(label)[0].run.copy()
        assert_false(Bool(run.writable), label + " writes the host")
        var found = False
        for item in run.env:
            if item == _pair("DEBIAN_FRONTEND", "noninteractive"):
                found = True
        assert_true(found, label)
    for call in calls:
        var found = False
        for item in call.run.env:
            if item == _pair("LC_ALL", "C"):
                found = True
        assert_true(found, call.label)


# Proves the two runs that run package scripts, the install of an activate and the purge of a
# remove, run with exactly `LC_ALL=C`, `DEBIAN_FRONTEND=noninteractive`, `NEEDRESTART_SUSPEND=1`
# and `NEEDRESTART_MODE=l` (needrestart's apt hook does not run, and a needrestart that runs all
# the same restarts nothing), and that every other run has `LC_ALL=C` alone, so none of them
# carries the package-script environment it has no use for.
# Catches an install that lets needrestart restart the service's units on its own while the
# update drains one and starts another (Ubuntu's default after an `apt-get install`).
def test_only_the_install_and_the_purge_suspend_needrestart() raises:
    var env = _full_install()
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    var scripts: List[EnvVar] = [
        _pair("LC_ALL", "C"),
        _pair("DEBIAN_FRONTEND", "noninteractive"),
        _pair("NEEDRESTART_SUSPEND", "1"),
        _pair("NEEDRESTART_MODE", "l"),
    ]
    var plain: List[EnvVar] = [_pair("LC_ALL", "C")]
    var seen = List[String]()
    for call in env.host.calls():
        if call.label == "apt-get install" or call.label == "dpkg --purge":
            seen.append(call.label)
            assert_true(_env_is(call.run.env, scripts), call.label)
        else:
            assert_true(_env_is(call.run.env, plain), call.label)
    assert_equal(len(seen), 2)
    assert_equal(seen[0], "apt-get install")
    assert_equal(seen[1], "dpkg --purge")


# Proves what a stage and an activate keep of an apt package is closed to every user but its
# owner, from its creation: the version's copy (`apt/`, its `lists/` and `archives/`) is 0700
# and every file in it (the entry, the indexes, the kept package) 0600; and the work
# directories' parent, the work directory and each directory the backend makes in it are 0700,
# with the entry and the package the activate copied back 0600.
# Catches a staged or restored `.deb`, which holds a secret file of the package as it is,
# readable by another user.
def test_a_staged_and_activated_apt_package_is_closed_to_other_users() raises:
    var env = Env("apt-closed")
    var done = env.installed(deb(V1), RUN1())
    var meta = join(done.dir, "apt")
    var dirs: List[String] = [meta, join(meta, "lists"), join(meta, "archives")]
    for kept in dirs:
        assert_equal(mode_of(kept), 0o700, kept)
    var kept_files = files_in(meta)
    kept_files.extend(files_in(join(meta, "lists")))
    kept_files.extend(files_in(join(meta, "archives")))
    assert_equal(len(kept_files), 4, "the entry, two indexes, the package")
    for file in kept_files:
        assert_equal(mode_of(file), 0o600, file)
    var work = env.work()
    var made: List[String] = [
        env.dirs.work,
        work,
        join(work, "sources"),
        join(work, "empty"),
        join(work, "lists"),
        join(work, "lists/partial"),
        join(work, "archives"),
        join(work, "archives/partial"),
    ]
    for dir in made:
        assert_equal(mode_of(dir), 0o700, dir)
    var restored = files_in(join(work, "sources"))
    restored.extend(files_in(join(work, "archives")))
    assert_equal(len(restored), 2, "the entry and the package")
    for file in restored:
        assert_equal(mode_of(file), 0o600, file)


# Proves a work directories' parent an earlier release left open (0755) is closed (0700) by the
# next stage, and the stage goes on.
# Catches a parent that is made closed only when it is new.
def test_a_work_directories_parent_left_open_is_closed_by_the_next_stage() raises:
    var env = Env("apt-closed-parent")
    mkdir_p(env.dirs.work)
    chmod(env.dirs.work, 0o755)
    _ = env.staged(deb(V1), RUN1())
    assert_equal(mode_of(env.dirs.work), 0o700)
    assert_equal(mode_of(env.work()), 0o700)


# Proves the dpkg-deb runs are confined: reading the fields writes nothing and the extraction
# writes the tree only, each run's bound is the stage's, and no run reads the control members.
# Catches an extraction that may write beside the tree, or a run that reads the control members.
def test_dpkg_deb_runs_write_only_the_tree_and_read_no_control_members() raises:
    var env = Env("apt-confined")
    var staged = env.staged(deb(V1), RUN1())
    var field = env.host.calls_of("dpkg-deb --field")[0].run.copy()
    assert_equal(len(field.writable.value()), 0)
    assert_equal(len(env.host.calls_of("dpkg-deb --control")), 0)
    assert_false(exists(join(env.work(), "control")))
    var extract = env.host.calls_of("dpkg-deb --extract")[0].run.copy()
    var writable = extract.writable.value().copy()
    assert_equal(len(writable), 1)
    assert_equal(writable[0], join(staged.dir, "tree"))
    var labels: List[String] = ["dpkg-deb --field", "dpkg-deb --extract"]
    for label in labels:
        assert_equal(env.host.calls_of(label)[0].run.bound_secs, STAGE_SECS)
    var arch = env.host.calls_of("dpkg --print-architecture")[0].run.copy()
    assert_equal(len(arch.writable.value()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
