# =============================================================================
# test_apt_policy.mojo -- the `policy-rc.d` file held while the package manager runs
# maintainer scripts (packages-native.md section 10.2): present with its exact text during the
# install and during every try of the purge, inside the installer lock, and gone afterwards
# however the run ended.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/policy.rs (all ten tests, under the same
# names), on the scripted apt-get of `hostkeeper_install.fakes_apt`, whose every call records the text
# and the mode of the host root's policy file as it saw it (`Call.policy`, an `Optional` of
# `PolicySeen(text, mode)`). A `Guard` is dropped with `_ = guard^`, as `drop(guard)` is in Rust.
#
# New in the Mojo port: the path `POLICY_RC_D` is asserted by the text test.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, mkdir, mkdir_p, remove_tree, symlink, unlink

from hostkeeper_install.fakes_apt import Call
from hostkeeper_install.fakes_env import (
    REMOVE_SECS,
    RUN1,
    RUN3,
    SERVICE,
    V1,
    V2,
    Env,
    assert_failure,
    deb,
    exists,
    is_link,
    mdm_deb,
    read,
    service,
    write,
)
from hostkeeper_install.repository_outcome import Class, Outcome, Reason
from hostkeeper_install.repository_policy import POLICY_RC_D, TEXT, Guard, clear_stale


def _policy_path(env: Env) -> String:
    return join(env.dirs.root, POLICY_RC_D)


def _make_parent(env: Env) raises:
    mkdir_p(join(env.dirs.root, "usr/sbin"))


def _ours(call: Call) -> Bool:
    """Whether the call saw the policy file with our text at mode 0755."""
    if not call.policy:
        return False
    return call.policy.value().text == TEXT and call.policy.value().mode == 0o755


def _all_ours(calls: List[Call]) -> Bool:
    for call in calls:
        if not _ours(call):
            return False
    return True


# Proves the file's text is exactly the contract: a shell script that answers 101.
# Catches a text another version's `clear_stale` would no longer recognise as ours.
def test_the_policy_text_answers_101() raises:
    assert_equal(
        TEXT,
        "#!/bin/sh\n# Written by hostkeeper while it runs the package manager; removed when it ends.\nexit 101\n",
    )
    assert_equal(POLICY_RC_D, "usr/sbin/policy-rc.d")


# Proves the file is there with its exact text and mode 0755 during the `apt-get install` of an
# activate, with the installer lock held, and absent before and after it.
# Catches an install that runs its scripts with units started, or a file left behind.
def test_the_policy_file_is_present_during_the_install_and_gone_after() raises:
    var env = Env("apt-policy-install")
    var planned = env.staged(deb(V1), RUN1())
    assert_false(exists(_policy_path(env)))
    _ = env.installer().activate(planned.order, planned.dir)
    var installs = env.host.calls_of("apt-get install")
    assert_equal(len(installs), 1)
    assert_true(_ours(installs[0]))
    assert_true(installs[0].locked)
    for call in env.host.calls():
        if call.label != "apt-get install":
            assert_false(Bool(call.policy), call.label + " saw the policy file")
    assert_false(exists(_policy_path(env)))


# Proves the file is gone after an install that fails (a dpkg error from a maintainer script)
# and after a rollback activate.
# Catches a policy file that outlives a failed install, which would keep every later service
# of the host from starting.
def test_the_policy_file_is_gone_after_a_failed_install() raises:
    var env = Env("apt-policy-failed")
    var o1 = env.installed(deb(V1), RUN1())
    var o2 = env.staged(deb(V2), RUN1())
    env.host.set_script_fails_for(V2)
    var failure = env.activate_refusal(o2.order, o2.dir)
    assert_failure(failure, Reason.DPKG_ERROR, Class.RELEASE, Outcome.FAILED)
    assert_true(_ours(env.host.calls_of("apt-get install")[1]))
    assert_false(exists(_policy_path(env)))
    _ = env.installer().activate(o1.order, o1.dir)
    assert_true(_ours(env.host.calls_of("apt-get install")[2]))
    assert_false(exists(_policy_path(env)))


# Proves the file is present during each `dpkg --purge` try of a busy remove, and gone after
# the remove succeeds.
# Catches a purge try that runs without the file, between two tries of the wait.
def test_the_policy_file_is_present_during_each_purge_try_and_gone_after() raises:
    var env = Env("apt-policy-purge")
    _ = env.installed(mdm_deb(V1), RUN3())
    env.host.set_busy("purge", 2)
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    var purges = env.host.calls_of("dpkg --purge")
    assert_equal(len(purges), 3)
    for purge in purges:
        assert_true(_ours(purge))
        assert_true(purge.locked)
    assert_false(exists(_policy_path(env)))


# Proves the file is gone after a purge that stays busy and after one a dependent package
# refuses, and the package is held again.
# Catches a file left by a purge that ends in a failure.
def test_the_policy_file_is_gone_after_a_busy_or_refused_purge() raises:
    var env = Env("apt-policy-busy")
    _ = env.installed(mdm_deb(V1), RUN3())
    env.host.set_busy("purge", 99)
    _ = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(_all_ours(env.host.calls_of("dpkg --purge")))
    assert_false(exists(_policy_path(env)))

    var refused = Env("apt-policy-refused")
    _ = refused.installed(mdm_deb(V1), RUN3())
    refused.host.set_purge_refused(True)
    _ = refused.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(_ours(refused.host.calls_of("dpkg --purge")[0]))
    assert_false(exists(_policy_path(refused)))


# Proves an operator's own `policy-rc.d` is left byte for byte, during the install and the
# purge, and not removed afterwards.
# Catches an operator's policy replaced by ours, or deleted at the end of a run.
def test_an_operators_policy_file_is_left_alone() raises:
    var env = Env("apt-policy-operator")
    var theirs = String("#!/bin/sh\nexit 0\n")
    _make_parent(env)
    write(_policy_path(env), theirs)
    _ = env.installed(deb(V1), RUN1())
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    var labels: List[String] = ["apt-get install", "dpkg --purge"]
    for label in labels:
        for call in env.host.calls_of(label):
            assert_equal(call.policy.value().text, theirs, label)
    assert_equal(read(_policy_path(env)), theirs)


# Proves a file of exactly our text left by a killed run is reused for the install and removed
# at its end.
# Catches a stale file of ours that a run fails on, or leaves for good.
def test_a_stale_policy_file_of_ours_is_reused_and_removed() raises:
    var env = Env("apt-policy-stale")
    _make_parent(env)
    write(_policy_path(env), TEXT)
    var planned = env.staged(deb(V1), RUN1())
    _ = env.installer().activate(planned.order, planned.dir)
    var seen = env.host.calls_of("apt-get install")[0].policy.copy()
    assert_equal(seen.value().text, TEXT)
    assert_false(exists(_policy_path(env)))


# Proves `clear_stale` removes a file of our text and answers true, keeps an operator's file
# and answers false, and answers false when there is no file or a directory is there.
# Catches a start that deletes an operator's file, or a stale file that stays.
def test_clear_stale_removes_only_ours() raises:
    var env = Env("apt-policy-clear")
    var root = env.dirs.root
    assert_false(clear_stale(root), "nothing there")
    _make_parent(env)
    write(_policy_path(env), "#!/bin/sh\nexit 0\n")
    assert_false(clear_stale(root), "foreign")
    assert_true(exists(_policy_path(env)))
    unlink(_policy_path(env))
    mkdir(_policy_path(env))
    assert_false(clear_stale(root), "a directory")
    assert_true(exists(_policy_path(env)))
    remove_tree(_policy_path(env))
    write(_policy_path(env), TEXT)
    assert_true(clear_stale(root), "ours")
    assert_false(exists(_policy_path(env)))


# Proves the guard writes the file with its parent directories, and that a guard over a
# directory or a link at the path takes nothing away and writes nothing; a root that cannot
# hold the file is an error.
# Catches a guard that fails on a root with no `usr/sbin`, or one that replaces a link.
def test_the_guard_makes_its_directories_and_leaves_what_is_not_ours() raises:
    var env = Env("apt-policy-guard")
    var root = env.dirs.root
    var guard = Guard.hold(root)
    assert_equal(read(_policy_path(env)), TEXT)
    _ = guard^
    assert_false(exists(_policy_path(env)))

    symlink("/bin/true", _policy_path(env))
    var over_link = Guard.hold(root)
    _ = over_link^
    assert_true(is_link(_policy_path(env)))
    unlink(_policy_path(env))

    write(join(root, "blocked"), "x")
    var failed = False
    try:
        var blocked = Guard.hold(join(root, "blocked"))
        _ = blocked^
    except e:
        failed = True
    assert_true(failed, "a file is not a root")


# Proves the guard takes away only a file that is still its own when it ends: a policy file a
# package of the run put in its place stays, byte for byte.
# Catches the guard deleting a file dpkg installed and still lists.
def test_a_policy_file_a_package_put_in_place_during_the_run_stays() raises:
    var env = Env("apt-policy-replaced")
    var guard = Guard.hold(env.dirs.root)
    var packaged = String("#!/bin/sh\nexit 0\n")
    write(_policy_path(env), packaged)
    _ = guard^
    assert_equal(read(_policy_path(env)), packaged)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
