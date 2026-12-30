# =============================================================================
# test_apt_resume.mojo -- an `apt` update the daemon did not finish is finished by its next start, and an entry whose manifest names a
# hook command has its steps run by that command's program, taken from the version's sealed tree.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_resume.rs, all four of its tests:
# an_apt_update_killed_after_any_write_of_its_record_is_finished_by_the_next_start,
# a_manifest_hook_command_runs_the_packages_program_from_the_sealed_tree,
# a_hook_command_naming_a_program_the_package_lacks_fails_the_stage and
# a_package_file_at_the_old_fixed_path_is_never_its_hook_and_resumes_on_the_built_in_steps.
# Not ported: none.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * Rust `crash_at(Some(point), count)` is `StoreSeam.crashing(CrashGate.across(point))`; the count of writes the Rust reads from
#     its counter is `gate.before_writes()`.
#   * The Rust `seen::{install_of, update_of, install_hooked, update_hooked}` are private functions here (they take the
#     package version, the pin and the try, as the Rust ones do), over `testing_orders.with_entry` and `testing_apt.apt_entry`.
#   * The hook runs are `Ran`s of the rig's launcher; the program of the tree is compared through `real_path` on both sides, as the
#     Rust compares through `canonicalize`.
#   * The Rust `Option<Finished>` of the record is the record's `State.finished(verdict, reason)`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind
from hostkeeper_install.fakes_apt import Deb
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import join, real_path
from hostkeeper_steps.record import CrashPoint, State
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    HOOK_PROGRAM,
    StdApt,
    apt_entry,
    held,
    hooked_entry,
    hooked_package,
    linked,
    package,
)
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_launcher_script import Ran
from hostkeeper_daemon.testing_orders import install_order, update_order, with_entry
from hostkeeper_daemon.testing_rig_boot import booted_on

comptime SERVICE = APT_SERVICE

# Where a version staged by an older daemon carries its hook, read for such a version.
comptime LEGACY_HOOK = "usr/lib/web/hostkeeper-hook"


def _install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to install `version` from `package_version`, pinned to `pin`."""
    return with_entry(install_order(SERVICE, version, pin, order_try), apt_entry(package_version, pin))


def _update_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to update to `version` from `package_version`, pinned to `pin`."""
    return with_entry(update_order(SERVICE, version, pin, order_try), apt_entry(package_version, pin))


def _install_hooked(
    version: String, package_version: String, pin: String, order_try: UInt64, command: List[String]
) -> Order:
    """`_install_of` whose manifest names `command` as its hook."""
    return with_entry(install_order(SERVICE, version, pin, order_try), hooked_entry(package_version, pin, command))


def _update_hooked(
    version: String, package_version: String, pin: String, order_try: UInt64, command: List[String]
) -> Order:
    """`_update_of` whose manifest names `command` as its hook."""
    return with_entry(update_order(SERVICE, version, pin, order_try), hooked_entry(package_version, pin, command))


def _is_held(apt: StdApt, version: String) -> Bool:
    """Whether the fake has the package installed and held at `version`."""
    var found = apt.host.installed(SERVICE)
    return Bool(found) and found.value() == held(version).value()


def _command(program: String) -> List[String]:
    """The hook command `[program, "update-hook"]`."""
    var out = List[String]()
    out.append(program.copy())
    out.append(String("update-hook"))
    return out^


def _real(path: String) -> String:
    """The real path of `path`, or `path` itself when it has none."""
    try:
        return real_path(path)
    except:
        return path.copy()


def _starts_within(path: String, dir: String) -> Bool:
    """Whether `path` is `dir` or below it, by whole components."""
    return path == dir or path.startswith(dir + "/")


def _hook_runs(apt: StdApt, version: String) -> List[Ran]:
    """The runs of the hook of `version` the launcher was given: its steps, the executable and the arguments given before each
    step."""
    var tree = _real(join(apt.version_dir(version), "tree"))
    var out = List[Ran]()
    var all = apt.rig.launcher.ran()
    for i in range(len(all)):
        if _starts_within(all[i].executable, tree):
            out.append(all[i].copy())
    return out^


def _carrying(version: String) -> Deb:
    """The package at `version` that also ships a file at the old fixed hook path."""
    return package(version).file(String(LEGACY_HOOK), 0o755, "#!/bin/sh\nexit 0\n")


# Proves an `apt` update with the built-in steps that the daemon died in, after any write of its step record, is finished by the
# daemon's next start in the same boot without a new order: the start pass rebuilds the order from the sealed version's
# `target.json`, runs the step it stopped at again (the installer's `activate` is run again where the switch had not been
# confirmed), and the update ends `Succeeded` with the package at the target version, held, and `current` naming it; the order sent
# again is answered from the record. A death before the first write leaves nothing to resume, and the order sent again runs it.
#
# Catches: an `apt` update that the start pass cannot rebuild (a version directory with no `target.json`), that it resumes with the
# hook path instead of the built-in steps, or that it ends with the package and `current` disagreeing.
def test_an_apt_update_killed_after_any_write_of_its_record_is_finished_by_the_next_start() raises:
    var writes = 0
    var n = 1
    while True:
        var apt = StdApt.new("apt-resume-" + String(n))
        var one = apt.publish(package("1.0.0-1"))
        var two = apt.publish(package("2.0.0-1"))
        # The host's first start writes the boot id: the restart below is in the same boot.
        var started = booted_on(apt.rig.state, apt.daemon())
        var first = started[0].copy()
        assert_true(started[1].boot_id_written)
        assert_equal(first.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
        var gate = CrashGate.across(CrashPoint.after_write(UInt64(n)))
        var dying = apt.daemon().with_stores(StoreSeam.crashing(gate.copy()))
        var order = _update_of("2.0.0", "2.0.0-1", two, 2)
        var reply = dying.order(order)
        if gate.before_writes() < n:
            # Every write of the update was made before the gate: it ran to its end.
            assert_equal(reply, succeeded(), "after " + String(n) + " writes")
            writes = n - 1
            break
        assert_true(reply.kind == Reply.INTERRUPTED, "the daemon died after write " + String(n) + ": " + String(reply))

        var daemon = apt.daemon()
        _ = boot_pass(daemon)
        var ended = apt.rig.record(SERVICE)
        assert_true(
            ended.state == State.finished(Verdict.succeeded(False), Optional[String]()),
            "after write " + String(n),
        )
        assert_true(_is_held(apt, "2.0.0-1"), "after write " + String(n))
        assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))
        assert_equal(apt.rig.launcher.steps(SERVICE), List[Step]())
        var resent = daemon.order(order)
        assert_true(
            resent.kind == Reply.FINISHED and resent.verdict.kind == VerdictKind.SUCCEEDED and resent.resent,
            "after write " + String(n) + ": " + String(resent),
        )
        # The rig's scratch directory lives as long as `apt`: the order sent again reads it.
        _ = apt^
        n += 1
    assert_true(writes >= 4, "the update wrote its record " + String(writes) + " times")


# Proves an entry whose manifest names the hook command `[<program>, "update-hook"]` has each step of its update launched as the
# sealed copy of that program in the version's tree, with `update-hook` given before the step, in order (`prepare`, `cutover`,
# `verify`, `cleanup`), whether `<program>` is the file itself or a link to it; and when `verify` fails, `rollback` runs the same
# program with the same arguments and the package stays at the previous version.
#
# Catches: a hook command that is ignored (the built-in steps run), launched from a path of the host instead of the sealed tree,
# launched without its leading arguments, or a link left unfollowed.
def test_a_manifest_hook_command_runs_the_packages_program_from_the_sealed_tree() raises:
    var names = [String("file"), String("link")]
    var programs = [String("/usr/lib/web/web"), String("/usr/bin/web")]
    for k in range(2):
        var name = names[k].copy()
        var apt = StdApt.new("apt-hook-" + name)
        var daemon = apt.daemon()
        var command = _command(programs[k])
        var one = apt.publish(hooked_package("1.0.0-1"))
        var two = apt.publish(hooked_package("2.0.0-1"))
        var three = apt.publish(hooked_package("3.0.0-1"))
        assert_equal(daemon.order(_install_hooked("1.0.0", "1.0.0-1", one, 1, command)), succeeded())
        assert_equal(daemon.order(_update_hooked("2.0.0", "2.0.0-1", two, 2, command)), succeeded())
        var program_in_tree = _real(join(join(apt.version_dir("2.0.0"), "tree"), String(HOOK_PROGRAM)))
        var ran = _hook_runs(apt, "2.0.0")
        var steps = List[Step]()
        for r in ran:
            steps.append(r.step)
        var want = [Step.PREPARE, Step.CUTOVER, Step.VERIFY, Step.CLEANUP]
        assert_equal(len(steps), len(want), name)
        for i in range(len(want)):
            assert_true(steps[i] == want[i], name + ": step " + String(i))
        for r in ran:
            assert_equal(_real(r.executable), program_in_tree, name)
            assert_equal(r.hook_args, [String("update-hook")], name)
        assert_true(_is_held(apt, "2.0.0-1"))

        apt.rig.launcher.exits(SERVICE, Step.VERIFY, 1)
        assert_equal(
            daemon.order(_update_hooked("3.0.0", "3.0.0-1", three, 3, command)),
            Reply.finished(Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE), Optional[String](), False),
        )
        var rolled = _hook_runs(apt, "3.0.0")
        assert_true(len(rolled) > 0, "a run")
        var last = rolled[len(rolled) - 1].copy()
        assert_true(last.step == Step.ROLLBACK, name)
        assert_equal(
            _real(last.executable),
            _real(join(join(apt.version_dir("3.0.0"), "tree"), String(HOOK_PROGRAM))),
            name,
        )
        assert_equal(last.hook_args, [String("update-hook")], name)
        assert_true(_is_held(apt, "2.0.0-1"))
        assert_equal(linked(apt, "current"), Optional[String]("2.0.0"))


# Proves an entry whose hook command names a program the package does not install ends the stage `Failed` with the reason
# `manifest_invalid`, the alert names the command, and nothing is installed, no version directory is made and no step runs.
#
# Catches: a hook program that is not checked against the package (the order would run built-in steps or fail later at `prepare`),
# or a stage that leaves the package installed.
def test_a_hook_command_naming_a_program_the_package_lacks_fails_the_stage() raises:
    var apt = StdApt.new("apt-hook-missing")
    var pair = alerting(apt.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var one = apt.publish(package("1.0.0-1"))
    var command = _command("/usr/lib/web/absent")
    var reply = daemon.order(_install_hooked("1.0.0", "1.0.0-1", one, 1, command))
    assert_true(reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.FAILED, "not a failed verdict: " + String(reply))
    assert_equal(reply.reason, Optional[String]("manifest_invalid"))
    var said = String("\n").join(lines(log))
    assert_true("/usr/lib/web/absent" in said, said)
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_equal(linked(apt, "current"), Optional[String]())
    assert_equal(len(apt.rig.launcher.ran()), 0)


# Proves a version this daemon stages with an empty command runs the built-in steps, resumed after a crash at every write of its
# record, even when its package ships a file at the old fixed path `usr/lib/<package>/hostkeeper-hook`: that file is read only for
# a version an older daemon staged (no `manifest-hook` beside `target.json`; the target tests hold that reader).
#
# Catches: a package's content choosing a hook the manifest did not name.
def test_a_package_file_at_the_old_fixed_path_is_never_its_hook_and_resumes_on_the_built_in_steps() raises:
    var n = 1
    while True:
        var apt = StdApt.new("apt-legacy-hook-" + String(n))
        var one = apt.publish(_carrying("1.0.0-1"))
        var two = apt.publish(_carrying("2.0.0-1"))
        var started = booted_on(apt.rig.state, apt.daemon())
        var first = started[0].copy()
        assert_equal(first.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
        var gate = CrashGate.across(CrashPoint.after_write(UInt64(n)))
        var dying = apt.daemon().with_stores(StoreSeam.crashing(gate.copy()))
        var reply = dying.order(_update_of("2.0.0", "2.0.0-1", two, 2))
        if gate.before_writes() < n:
            assert_equal(reply, succeeded())
            break
        var daemon = apt.daemon()
        _ = boot_pass(daemon)
        assert_equal(len(apt.rig.launcher.ran()), 0, "no hook ran, after write " + String(n))
        assert_true(_is_held(apt, "2.0.0-1"), "after write " + String(n))
        n += 1


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
