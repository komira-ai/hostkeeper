# =============================================================================
# test_uninstall_resume_hook.mojo -- the hook step of an uninstall: the arguments of the hook's command, the params and the state
# directory it runs with, and a halt whose tombstone cannot be written.
# =============================================================================
#
# The port of `stop_and_run_hook` and `run_hook` of crates/hostkeeper-daemon/src/uninstall.rs for the cases tests/uninstall.rs and
# tests/uninstall_faults.rs do not run: a manifest whose hook command has arguments after the program, a manifest whose params
# the boot params refuse, a state directory that is a link, and the write of a halt's tombstone that fails after the hook exited
# 76.
#
# Deviations from the Rust:
#   * A release is put on the host with its entry's manifest changed (`entry_of`, then `Versions.add_entry`), where the Rust
#     writes the manifest text: the entry's command and params are the changed fields.
#   * The write that fails is the placed filesystem's own: the writes of an uninstall whose hook exits 1 are counted (the tombstone
#     alone), and the same uninstall with a hook that halts has its next write fail (`FaultFs.failing_at`), as a disk that fills
#     up at that write does.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict
from hostkeeper_placed.fakes import FaultFs, Log
from hostkeeper_placed.rig import there
from hostkeeper_proto.release import Hook, Manifest, Param
from hostkeeper_steps._sys import join, mkdir_p, symlink

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_host import StdHost, placed_manifest
from hostkeeper_daemon.testing_orders import d, uninstall_order
from hostkeeper_daemon.testing_versions import entry_of


def _release(farm: StdHost, tail: List[String], param: Optional[String]) raises:
    """`web` at 1.0.0 runs from a sealed package with an `uninstall` bound of 300 seconds, whose hook command is its program and
    then `tail`, and which declares the param `param` when given."""
    var made = entry_of("web", "1.0.0", placed_manifest("web", "1.0.0", Optional[UInt64](300)))
    var entry = made.entry.copy()
    var manifest = entry.manifest.take()
    var hook = manifest.hook.take()
    for arg in tail:
        hook.command.append(arg.copy())
    manifest.hook = Optional[Hook](hook^)
    if param:
        manifest.params[param.value()] = Param(
            1, Optional[String]("x"), Optional[Int64](), Optional[Float64](), Optional[Bool]()
        )
    entry.manifest = Optional[Manifest](manifest^)
    _ = farm.rig.store.add_entry("web", "1.0.0", entry, made.hook)
    farm.seal("web", "1.0.0", d())
    farm.link("web", "current", "1.0.0")


def _installed(name: String) raises -> StdHost:
    """A host with `web` installed from a package that runs a unit, with an `uninstall` bound, on a host whose tests may delete it."""
    var farm = StdHost.new(name)
    _ = farm.publish_placed("web", "1.0.0", Optional[UInt64](300))
    assert_equal(farm.daemon().order(farm.install("web", "1.0.0", 1)), succeeded())
    farm.open_up()
    return farm^


def _writes_of(name: String, exit_code: Int) raises -> UInt64:
    """How many writes the placed filesystem is asked for by the uninstall of `web` whose hook exits `exit_code`."""
    var farm = _installed(name)
    farm.launcher.additive_exits("web", Step.UNINSTALL, exit_code)
    var counting = FaultFs.new(farm.rig.dir.path, Log())
    _ = farm.daemon_with(counting, farm.rig.units).order(uninstall_order("web", 1))
    var writes = counting.writes()
    _ = farm.state  # the host's directory goes with its last use: keep it until here
    return writes


# Proves the arguments of the hook's command after its program are given to every run of the step: a command of the program and
# `--drain now` runs the `uninstall` step from the program in the sealed tree with the arguments `--drain` and `now` before the
# step's name, and the uninstall ends `Succeeded` with the package gone. Catches a hook run without the arguments its manifest
# names.
def test_the_arguments_of_the_hook_command_are_given_to_the_uninstall_step() raises:
    var farm = StdHost.new("uninstall-resume-args")
    var tail: List[String] = ["--drain", "now"]
    _release(farm, tail, None)
    assert_equal(farm.daemon().order(uninstall_order("web", 1)), succeeded())
    var ran = farm.launcher.additive_ran()
    assert_equal(len(ran), 1)
    assert_equal(ran[0].call.step, "uninstall")
    assert_equal(ran[0].call.hook_args, tail)
    assert_equal(ran[0].call.executable, join(farm.packages_dir, "web/1.0.0/tree/usr/lib/web/hostkeeper-hook"))
    assert_false(there(join(farm.packages_dir, "web")))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a manifest whose params the boot params refuse ends the uninstall `manifest_mismatch` before the hook runs: a param in the
# namespace the updater alone writes is no params file, so the step is not started, the tombstone stands and the package is still
# there. Catches a hook run with params the updater would never have written.
def test_a_manifest_whose_params_are_refused_ends_the_uninstall_before_the_hook() raises:
    var farm = StdHost.new("uninstall-resume-params")
    _release(farm, List[String](), Optional[String]("updater.note"))
    var reply = farm.daemon().order(uninstall_order("web", 1))
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(reply.refusal() == Optional(Refusal.MANIFEST_MISMATCH), String(reply))
    assert_true(reply.detail.startswith("params key "), reply.detail)
    assert_equal(len(farm.launcher.additive_runs()), 0)
    var tombstone = farm.rig.placed_record().tombstone("web")
    assert_true(Bool(tombstone), "the tombstone stands")
    assert_false(tombstone.value().hook_done)
    assert_true(there(join(farm.packages_dir, "web")))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a state directory that is a link ends the uninstall interrupted `store_failed` before the hook runs: the directory the
# params file goes in must be a directory, so the step is not started, the reply says the path is no directory, the tombstone stands
# and the package is still there. Catches a params file written through a link the service's owner may have put in the state's place.
def test_a_state_directory_that_is_a_link_interrupts_the_uninstall_before_the_hook() raises:
    var farm = StdHost.new("uninstall-resume-state-link")
    _release(farm, List[String](), None)
    var elsewhere = join(farm.rig.dir.path, "elsewhere")
    mkdir_p(elsewhere)
    mkdir_p(farm.state)
    symlink(elsewhere, join(farm.state, "web"))
    var reply = farm.daemon().order(uninstall_order("web", 1))
    assert_equal(reply, Reply.interrupted(Refusal.STORE_FAILED, join(farm.state, "web") + " is not a directory"))
    assert_equal(len(farm.launcher.additive_runs()), 0)
    assert_true(Bool(farm.rig.placed_record().tombstone("web")), "the tombstone stands")
    assert_true(there(join(farm.packages_dir, "web")))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a halt whose tombstone cannot be written is not lost: the hook exits 76, the write of `placed.json` that records the halt
# fails, and the order ends interrupted `link_failed` with the hook run once and the tombstone not yet halted; the next order runs
# the step again and ends `Halt`, the tombstone halted. Catches an uninstall that ends `Halt` while its tombstone says it may go on,
# or one that does not run the step again.
def test_a_halt_whose_tombstone_cannot_be_written_is_interrupted_and_run_again() raises:
    var without = _writes_of("uninstall-resume-writes-fail", 1)
    var with_halt = _writes_of("uninstall-resume-writes-halt", 76)
    assert_true(with_halt > without, String(with_halt) + " writes with a halt, " + String(without) + " without")

    var farm = _installed("uninstall-resume-halt-write")
    farm.launcher.additive_exits("web", Step.UNINSTALL, 76)
    var failing = FaultFs.failing_at(farm.rig.dir.path, without + 1, Log())
    var first = farm.daemon_with(failing, farm.rig.units).order(uninstall_order("web", 1))
    assert_true(first.kind == Reply.INTERRUPTED, String(first))
    assert_true(first.refusal() == Optional(Refusal.LINK_FAILED), String(first))
    assert_equal(len(farm.launcher.additive_runs()), 1)
    var tombstone = farm.rig.placed_record().tombstone("web")
    assert_true(Bool(tombstone), "the tombstone stands")
    assert_false(tombstone.value().halted)
    assert_false(tombstone.value().hook_done)

    farm.launcher.additive_exits("web", Step.UNINSTALL, 76)
    var second = farm.daemon().order(uninstall_order("web", 2))
    assert_equal(second, Reply.finished(Verdict.halt(), Optional[String]()))
    assert_equal(len(farm.launcher.additive_runs()), 2)
    assert_true(farm.rig.placed_record().tombstone("web").value().halted)
    _ = farm.state  # the host's directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
