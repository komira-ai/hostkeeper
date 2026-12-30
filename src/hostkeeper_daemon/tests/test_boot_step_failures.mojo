# =============================================================================
# test_boot_step_failures.mojo -- the refusals of the boot step before it launches anything that the Rust tests of the daemon do
# not make, and the words of a boot step that exited with no code.
# =============================================================================
#
# crates/hostkeeper-daemon/tests/boot_steps.rs is ported in test_boot_steps.mojo (a missing or garbled seal, a changed tree, a
# missing hook, an unreadable entry, a unit that cannot be stopped, params that cannot be written or removed). It has no test of
# a tree that cannot be sealed, of a manifest whose params the boot step refuses, of a state directory that is a file, or of an
# exit with no code (a step killed by a signal); `boot_step.run` is called here directly, as the start pass calls it, and the
# reason of each failure is compared by exact equality or by the part the library chooses (the error text of the system).
# Not ported: none (no Rust test of these paths exists).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import mkdir_p, symlink, write_private
from hostkeeper_steps.launcher import StepExit

from hostkeeper_daemon.boot_step import Caller, NotRun, failed_exit, run
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_manifest import manifest_with

comptime RESTORE = 'boot = "restore"'


# `service` at 1.0.0 runs from a sealed package whose manifest names the boot step `restore` and adds `tail` at its end.
def _restoring(rig: StdHost, service: String, tail: String) raises:
    var extra = List[String]()
    extra.append(String(RESTORE))
    rig.add_with(service, "1.0.0", manifest_with(service, "1.0.0", extra) + tail)
    rig.link(service, "current", "1.0.0")


# What `boot_step.run` raises for `service` at a start; a boot step that runs is an error of the test.
def _not_run(rig: StdHost, service: String) raises -> NotRun:
    mkdir_p(rig.state)
    var daemon = rig.daemon()
    try:
        _ = run(daemon.ctx, name(service), Caller.START)
    except failed:
        return failed.copy()
    raise Error("the boot step of " + service + " ran")


# Proves a tree the seal cannot be taken of (a link that leaves `tree/`, which a sealed tree never holds) fails the boot step with
# the library's words for it, launching nothing. Catches a boot step that goes on to the hook of a tree it could not seal.
def test_a_tree_that_cannot_be_sealed_fails_the_boot_step() raises:
    var rig = StdHost.new("boot-step-unsealable")
    _restoring(rig, "alpha", "")
    symlink(String("/"), rig.rig.packages_dir + "/alpha/1.0.0/escape")
    var failed = _not_run(rig, "alpha")
    assert_equal(failed.kind, NotRun.FAILED)
    assert_true(failed.why.startswith("the staged release holds "), failed.why)
    assert_true("which is neither a regular file nor a directory" in failed.why, failed.why)
    assert_equal(len(rig.launcher.additive_ran()), 0)
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves a manifest whose params use the updater's namespace fails the boot step with the params' refusal by exact equality,
# launching nothing. Catches a boot step that runs with params the update mechanism refuses.
def test_a_manifest_whose_params_the_boot_step_refuses_fails_it() raises:
    var rig = StdHost.new("boot-step-bad-params")
    _restoring(rig, "alpha", '\n[params]\n"updater.a" = 1\n')
    var failed = _not_run(rig, "alpha")
    assert_equal(failed.kind, NotRun.FAILED)
    assert_equal(
        failed.why,
        String('params key "updater.a" is in the namespace `updater.`, which only the updater writes'),
    )
    assert_equal(len(rig.launcher.additive_ran()), 0)
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves a file where the service's state directory belongs fails the boot step naming that it is not a directory, launching
# nothing. Catches a boot step that writes its params where it cannot, or that swallows the refusal.
def test_a_file_where_the_state_directory_belongs_fails_the_boot_step() raises:
    var rig = StdHost.new("boot-step-state-file")
    _restoring(rig, "alpha", "")
    mkdir_p(rig.state)
    write_private(rig.state + "/alpha", String("in the way").as_bytes())
    var failed = _not_run(rig, "alpha")
    assert_equal(failed.kind, NotRun.FAILED)
    assert_true("is not a directory" in failed.why, failed.why)
    assert_true((rig.state + "/alpha") in failed.why, failed.why)
    assert_equal(len(rig.launcher.additive_ran()), 0)


# Proves the words of a boot step that ended with no exit code (killed) say `None`, with or without a last line. Catches a code
# printed as a value when there is none.
def test_a_boot_step_that_ended_with_no_code_says_none() raises:
    var killed = StepExit(Optional[Int](), Optional[String](), List[String]())
    assert_equal(failed_exit(killed), String("the boot step ended with code None: "))
    var said = StepExit(Optional[Int](), Optional[String]("bye"), List[String]())
    assert_equal(failed_exit(said), String("the boot step ended with code None: bye"))
    var coded = StepExit(Optional[Int](3), Optional[String]("no"), List[String]())
    assert_equal(failed_exit(coded), String("the boot step ended with code Some(3): no"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
