# =============================================================================
# test_macos_apply.mojo -- the apply of the `macos` kind on a fake Mac: what `cutover` checks and keeps, what the restart runs and
# what is on its standard input, and what `verify` checks and removes.
# =============================================================================
#
# The port of the behaviour of crates/hostkeeper-daemon/src/maintenance_hook/macos/apply_tests.rs and choose_tests.rs. The Mac's
# programs answer by program and exact arguments (`KeyedToolRunner`); the install programs are `FakeInstallers`, which keep the
# program, deadline, step, arguments and input of each call; the update account's file, the run directory and the installer apps are
# in the test's scratch directory. What ran is asserted by equality of the whole list of calls, each failure by equality of its
# reason and whole detail.
#
# Deviations from the Rust: the Rust's tests drive the whole hook (the run record, the reboot), here the kind's steps are called
# directly; `test_macos_kind` runs them through the kind. The 986 lines of the Rust's apply tests are these tests.
#
# Tests:
#   test_an_order_whose_path_is_not_install_is_refused_before_anything_runs -- `wait` and no path, in `cutover`, the restart and
#       `verify`; `after_reboot` still reads `sw_vers`. Catches an install the order did not ask for.
#   test_a_refused_account_file_stops_the_cutover_before_any_program_runs -- a missing file; no Apple program runs. Catches a look
#       of the Mac before the account is known good.
#   test_cutover_chooses_the_newest_minor_update_and_keeps_its_plan -- FileVault off: the label, the build its label ends with, the
#       plan file, `reboot needed`. Catches a plan with the wrong build or an update of another major.
#   test_cutover_with_filevault_on_plans_an_authenticated_restart -- the three `fdesetup` looks come first and the plan says
#       `authrestart`. Catches a restart that stops at the pre-boot login.
#   test_filevault_that_is_not_ready_fails_before_anything_is_listed -- encrypting, no authrestart, the account not a FileVault user,
#       a password the property list cannot carry. Catches an install a FileVault Mac cannot restart from.
#   test_cutover_chooses_the_installer_app_for_a_major_upgrade -- the one installer app, the build of its listing; an upgrade with
#       FileVault on is refused; no app, two apps, an app with no `startosinstall`. Catches an upgrade run from the wrong app.
#   test_cutover_fails_when_nothing_is_offered_or_the_target_build_is_unknown -- nothing offered, a label with no build, no run
#       directory. Catches a plan nobody can check.
#   test_the_restart_installs_a_minor_update_with_the_password_on_standard_input -- the program, its deadline, the arguments, the
#       input and the one line said. Catches the password in an argument or a log line, or a missing `--restart`.
#   test_the_restart_with_filevault_on_installs_without_restart_then_authrestarts -- both programs, the exact property list. Catches
#       a `--restart` on a Mac that needs the authenticated one, or a property list that carries another password.
#   test_the_restart_runs_startosinstall_of_the_planned_app -- the installer app's own program. Catches an upgrade run through
#       `softwareupdate`.
#   test_a_failed_install_names_its_step_and_exit_code_alone -- non-zero, a signal-less run error and the authenticated restart's
#       failure. Catches a password or an output in an error.
#   test_verify_checks_the_target_build_and_removes_the_installer_app -- the build, the mismatch, the removal of the app, one already
#       gone, a missing plan. Catches a removed installer on a Mac that is not at the target.
#   test_after_reboot_reads_the_build -- the build, and the look's failures. Catches a build read from the wrong line.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_launchd.launchctl import LaunchctlOutput
from hostkeeper_launchd.stdin_process import StdinError
from hostkeeper_steps._sys import join, lstat, mkdir_p, read_text, unlink

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError
from hostkeeper_daemon_maintenance.mac_tools import FDESETUP, SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.macos_apply import Apply, INSTALL_DEADLINE_SECS, UpdateAccountFile, label_build
from hostkeeper_daemon_maintenance.macos_filevault import AUTHRESTART_DEADLINE_SECS
from hostkeeper_daemon_maintenance.macos_installers import FakeInstallers
from hostkeeper_daemon_maintenance.macos_plan import PLAN_FILE, Install, Plan, PlanFile
from hostkeeper_daemon_maintenance.testing_look import scratch
from hostkeeper_daemon_maintenance.testing_macos import (
    ACCOUNT_NAME,
    LIST_NONE,
    SW_VERS_26_6,
    base_mac,
    bytes_of,
    filevault_on,
    macos_params,
    put_installer,
    rig_apply,
)
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall, ToolFailure

comptime APP = "/Applications/Install macOS Tahoe" + ".app"
comptime STARTOSINSTALL = "/Applications/Install macOS Tahoe.app/Contents/Resources/startosinstall"
comptime PASSWORD = "pw-1"

def _failure(reason: String, detail: String) -> KindError:
    return KindError.failed(reason, detail)


def _cutover_error(apply: Apply[KeyedToolRunner, FakeInstallers, KeptSay], major: Bool) raises -> KindError:
    var params = macos_params("run-1", 1, major)
    try:
        _ = apply.cutover(params)
    except e:
        return e^
    return KindError.failed("test_rig", "the cutover succeeded")


def _install_error(apply: Apply[KeyedToolRunner, FakeInstallers, KeptSay]) raises -> KindError:
    var params = macos_params("run-1", 1, False)
    try:
        _ = apply.install(params)
    except e:
        return e^
    return KindError.failed("test_rig", "the install succeeded")


def _verify_error(apply: Apply[KeyedToolRunner, FakeInstallers, KeptSay]) raises -> KindError:
    var params = macos_params("run-1", 1, False)
    try:
        apply.verify(params)
    except e:
        return e^
    return KindError.failed("test_rig", "verify succeeded")


def _programs(tool: KeyedToolRunner) -> List[String]:
    """The program and arguments of each call of `tool`, one text each."""
    var out = List[String]()
    for call in tool.calls():
        out.append(call.program + " " + " ".join(call.args))
    return out^


def _list(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(String(word))
    return out^


def _plan_of(dir: String) raises -> Plan:
    return PlanFile(Optional[String](join(dir, "run"))).load("run-1")


def _save(dir: String, plan: Plan) raises:
    PlanFile(Optional[String](join(dir, "run"))).save("run-1", plan)


# Proves an order whose macOS path is `wait` or none is refused `macos_path_not_built` by `cutover`, the restart and `verify`, with
# nothing read or run, while `after_reboot` still reads `sw_vers`. Catches an install the order did not ask for.
def test_an_order_whose_path_is_not_install_is_refused_before_anything_runs() raises:
    var tool = base_mac()
    var apply = rig_apply(scratch("macos_apply_path"), tool, FakeInstallers(), KeptSay(), PASSWORD)
    for path in [2, 0]:
        var named = String("unspecified")
        if path == 2:
            named = "wait"
        var expected = _failure(
            "macos_path_not_built",
            "the order's macOS path is "
            + named
            + ", and this hostkeeper installs a macOS update only on the path install",
        )
        var params = macos_params("run-1", path, False)
        try:
            _ = apply.cutover(params)
        except e:
            assert_equal(e, expected)
        try:
            _ = apply.install(params)
        except e:
            assert_equal(e, expected)
        try:
            apply.verify(params)
        except e:
            assert_equal(e, expected)
    assert_equal(len(tool.calls()), 0)
    assert_equal(apply.after_reboot(macos_params("run-1", 2, False)), "25G62")


# Proves a missing update-account file fails `update_account_refused` naming the file, before any Apple program runs. Catches a look
# of the Mac before the account is known good.
def test_a_refused_account_file_stops_the_cutover_before_any_program_runs() raises:
    var dir = scratch("macos_apply_refused")
    var tool = base_mac()
    var apply = rig_apply(dir, tool, FakeInstallers(), KeptSay(), PASSWORD)
    unlink(join(dir, "update-account"))
    var failure = _cutover_error(apply, False)
    assert_equal(failure.reason, "update_account_refused")
    assert_false(failure.is_deferred)
    assert_true(join(dir, "update-account") in failure.detail)
    assert_true("is missing" in failure.detail)
    assert_equal(len(tool.calls()), 0)


# Proves with FileVault off `cutover` lists once, chooses the newest macOS update of the running major, keeps its label and the build
# its label ends with, and says the Mac needs a reboot; the full installers are not asked for when the order forbids a major
# upgrade. Catches a plan with the wrong build or an update of another major.
def test_cutover_chooses_the_newest_minor_update_and_keeps_its_plan() raises:
    var dir = scratch("macos_apply_minor")
    var tool = base_mac()
    var apply = rig_apply(dir, tool, FakeInstallers(), KeptSay(), PASSWORD)
    var done = apply.cutover(macos_params("run-1", 1, False))
    assert_equal(done, Cutover.reboot_needed())
    assert_equal(
        _programs(tool),
        _list(
            "/usr/bin/fdesetup status",
            "/usr/bin/sw_vers ",
            "/usr/sbin/softwareupdate --list",
        ),
    )
    assert_equal(_plan_of(dir), Plan("25H62", Install.update("macOS Tahoe 26.7-25H62", False)))
    assert_equal(
        read_text(join(join(dir, "run"), PLAN_FILE)), '{"build":"25H62","label":"macOS Tahoe 26.7-25H62","runId":"run-1"}'
    )


# Proves with FileVault on the three `fdesetup` looks come before any listing and the plan carries `authrestart`. Catches a restart
# that stops at the pre-boot login.
def test_cutover_with_filevault_on_plans_an_authenticated_restart() raises:
    var dir = scratch("macos_apply_authrestart")
    var tool = base_mac()
    filevault_on(tool)
    var apply = rig_apply(dir, tool, FakeInstallers(), KeptSay(), PASSWORD)
    _ = apply.cutover(macos_params("run-1", 1, False))
    assert_equal(
        _programs(tool),
        _list(
            "/usr/bin/fdesetup status",
            "/usr/bin/fdesetup supportsauthrestart",
            "/usr/bin/fdesetup list",
            "/usr/bin/sw_vers ",
            "/usr/sbin/softwareupdate --list",
        ),
    )
    assert_equal(_plan_of(dir), Plan("25H62", Install.update("macOS Tahoe 26.7-25H62", True)))


# Proves FileVault encrypting, decrypting or in no state, an authenticated restart not supported, an update account that is no
# FileVault user and a password the property list cannot carry each fail `filevault_not_ready` with their own words, before any
# listing and with no plan written. Catches an install a FileVault Mac cannot restart from.
def test_filevault_that_is_not_ready_fails_before_anything_is_listed() raises:
    var tail = ", so the update is not installed"
    var dir = scratch("macos_apply_not_ready")
    var tool = base_mac()
    var apply = rig_apply(dir, tool, FakeInstallers(), KeptSay(), PASSWORD)
    var outputs = List[String]()
    outputs.append("FileVault is On.\nEncryption in progress: Percent completed = 42.1\n")
    outputs.append("FileVault is On.\nDecryption in progress: Percent completed = 7\n")
    outputs.append("nothing useful\n")
    var named = List[String]()
    named.append("encrypting")
    named.append("decrypting")
    named.append("in no state fdesetup names")
    for i in range(len(outputs)):
        tool.always(FDESETUP, args("status"), success(outputs[i]))
        var detail = "FileVault is " + named[i] + " (fdesetup status), neither on nor off" + tail
        assert_equal(_cutover_error(apply, False), _failure("filevault_not_ready", detail))
    filevault_on(tool)
    tool.always(FDESETUP, args("supportsauthrestart"), success("false\n"))
    assert_equal(
        _cutover_error(apply, False),
        _failure("filevault_not_ready", "FileVault is on and fdesetup supportsauthrestart does not say true" + tail),
    )
    tool.always(FDESETUP, args("supportsauthrestart"), success("true\n"))
    tool.always(FDESETUP, args("list"), success("admin,6F1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D\nhkupdate2,2A3B\n"))
    assert_equal(
        _cutover_error(apply, False),
        _failure(
            "filevault_not_ready",
            "FileVault is on and the update account hkupdate is not a FileVault user (fdesetup list)" + tail,
        ),
    )
    var dir2 = scratch("macos_apply_odd_password")
    var odd = rig_apply(dir2, tool, FakeInstallers(), KeptSay(), "tab\there\x01")
    tool.always(FDESETUP, args("list"), success("hkupdate,2A3B\n"))
    assert_equal(
        _cutover_error(odd, False),
        _failure(
            "filevault_not_ready",
            "FileVault is on and the update account's password is not UTF-8 or holds a control character, which the property"
            " list of fdesetup authrestart cannot carry" + tail,
        ),
    )
    for call in tool.calls():
        assert_true(call.program != SW_VERS and call.program != SOFTWAREUPDATE)
    assert_false(Bool(lstat(join(join(dir, "run"), PLAN_FILE))))


# Proves a major upgrade the order allows is planned by the one installer app on the Mac with its `startosinstall` and the build
# its listing gives; it is refused with FileVault on, with no app, with two apps and with an app that has no `startosinstall`.
# Catches an upgrade run from the wrong app.
def test_cutover_chooses_the_installer_app_for_a_major_upgrade() raises:
    var dir = scratch("macos_apply_upgrade")
    var tool = base_mac()
    var apply = rig_apply(dir, tool, FakeInstallers(), KeptSay(), PASSWORD)
    var none = _cutover_error(apply, True)
    assert_equal(
        none,
        _failure("macos_installer_not_found", "/Applications holds 0 apps named Install macOS *.app (), not one"),
    )
    put_installer(dir, "Install macOS Tahoe" + ".app")
    var done = apply.cutover(macos_params("run-1", 1, True))
    assert_equal(done, Cutover.reboot_needed())
    assert_equal(_plan_of(dir), Plan("26B70", Install.upgrade(APP)))
    put_installer(dir, "Install macOS Other" + ".app")
    assert_equal(
        _cutover_error(apply, True),
        _failure(
            "macos_installer_not_found",
            "/Applications holds 2 apps named Install macOS *.app (Install macOS Other" + ".app, Install macOS Tahoe" + ".app), not one",
        ),
    )
    var bare = scratch("macos_apply_bare_app")
    var apply2 = rig_apply(bare, tool, FakeInstallers(), KeptSay(), PASSWORD)
    mkdir_p(join(bare, "root/Applications/Install macOS Tahoe" + ".app"))
    assert_equal(
        _cutover_error(apply2, True),
        _failure("macos_installer_not_found", STARTOSINSTALL + " is not a file"),
    )
    var vault = base_mac()
    filevault_on(vault)
    var apply3 = rig_apply(dir, vault, FakeInstallers(), KeptSay(), PASSWORD)
    assert_equal(
        _cutover_error(apply3, True),
        _failure(
            "filevault_not_ready",
            "FileVault is on and the order allows the major upgrade to macOS 27.1: that startosinstall restarts a Mac with"
            " FileVault on authenticated is not shown, so the upgrade is not installed",
        ),
    )


# Proves nothing offered fails `macos_update_not_listed`, a label that ends in no build fails `macos_target_unknown`, and a hook
# with no run directory fails `macos_plan_failed`. Catches a plan nobody can check.
def test_cutover_fails_when_nothing_is_offered_or_the_target_build_is_unknown() raises:
    var tool = base_mac()
    tool.always(SOFTWAREUPDATE, args("--list"), success(LIST_NONE))
    var apply = rig_apply(scratch("macos_apply_none"), tool, FakeInstallers(), KeptSay(), PASSWORD)
    assert_equal(
        _cutover_error(apply, False),
        _failure("macos_update_not_listed", "softwareupdate offers no update of macOS 26 the order allows"),
    )
    var odd = String(
        "Software Update Tool\n\nFinding available software\nSoftware Update found the following new or updated software:\n",
        "* Label: macOS Tahoe 26.7\n",
        "\tTitle: macOS Tahoe 26.7, Version: 26.7, Size: 1KiB, Recommended: YES, Action: restart, \n",
    )
    tool.always(SOFTWAREUPDATE, args("--list"), success(odd))
    assert_equal(
        _cutover_error(apply, False),
        _failure("macos_target_unknown", 'the label "macOS Tahoe 26.7" names no build after its last \'-\''),
    )
    assert_true(label_build("x-25H62").value() == "25H62")
    assert_false(Bool(label_build("x-")))
    assert_false(Bool(label_build("x-25 H62")))
    assert_false(Bool(label_build("x")))
    tool.always(SOFTWAREUPDATE, args("--list"), success(String("")))
    var loose = Apply[KeyedToolRunner, FakeInstallers, KeptSay](
        base_mac(),
        FakeInstallers(),
        rig_apply(scratch("macos_apply_no_dir"), tool, FakeInstallers(), KeptSay(), PASSWORD).account.copy(),
        Optional[String](),
        HostRoot.at(scratch("macos_apply_no_dir_root")),
        KeptSay(),
    )
    assert_equal(
        _cutover_error(loose, False),
        _failure(
            "macos_plan_failed", "the hook has no run directory: its parameters came on standard input"
        ),
    )


def _input() -> List[UInt8]:
    return bytes_of(PASSWORD + "\n")


# Proves the restart of a minor update runs `softwareupdate` with its deadline, the exact arguments with `--restart`, the password
# and a newline alone on its standard input, and says one line naming the step and the exit code. Catches the password in an
# argument or a log line, or a missing `--restart`.
def test_the_restart_installs_a_minor_update_with_the_password_on_standard_input() raises:
    var dir = scratch("macos_apply_install")
    var tool = base_mac()
    var installers = FakeInstallers()
    var say = KeptSay()
    var apply = rig_apply(dir, tool, installers, say, PASSWORD)
    _save(dir, Plan("25H62", Install.update("macOS Tahoe 26.7-25H62", False)))
    var wanted = _list(
        "--install", "macOS Tahoe 26.7-25H62", "--agree-to-license", "--restart", "--user", ACCOUNT_NAME, "--stdinpass"
    )
    installers.then(wanted, LaunchctlOutput.success(""))
    assert_true(apply.install(macos_params("run-1", 1, False)))
    var programs = installers.programs()
    assert_equal(len(programs), 1)
    assert_equal(programs[0][0], SOFTWAREUPDATE)
    assert_equal(programs[0][1], INSTALL_DEADLINE_SECS)
    var calls = installers.calls()
    assert_equal(calls[0].step, "softwareupdate --install")
    assert_true(calls[0].args == wanted)
    assert_true(calls[0].input == _input())
    assert_equal(say.lines(), _list("softwareupdate --install: exited with code 0"))
    assert_equal(len(tool.calls()), 0)


# Proves with FileVault on the install runs without `--restart`, then `fdesetup authrestart -inputplist` with its deadline and the
# exact property list on its standard input; a password the list cannot carry fails before the install runs. Catches a `--restart` on
# a Mac that needs the authenticated one, or a property list that carries another password.
def test_the_restart_with_filevault_on_installs_without_restart_then_authrestarts() raises:
    var dir = scratch("macos_apply_authrestart_install")
    var installers = FakeInstallers()
    var say = KeptSay()
    var apply = rig_apply(dir, base_mac(), installers, say, "p&<>\"'q")
    _save(dir, Plan("25H62", Install.update("L-25H62", True)))
    installers.then(
        _list("--install", "L-25H62", "--agree-to-license", "--user", ACCOUNT_NAME, "--stdinpass"),
        LaunchctlOutput.success(""),
    )
    installers.then(_list("authrestart", "-inputplist"), LaunchctlOutput.success(""))
    assert_true(apply.install(macos_params("run-1", 1, False)))
    var programs = installers.programs()
    assert_equal(programs[1][0], FDESETUP)
    assert_equal(programs[1][1], AUTHRESTART_DEADLINE_SECS)
    var plist = String(
        '<?xml version="1.0" encoding="UTF-8"?>\n',
        '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n',
        '<plist version="1.0">\n<dict>\n\t<key>Username</key>\n\t<string>hkupdate</string>\n',
        "\t<key>Password</key>\n\t<string>p&amp;&lt;&gt;&quot;&apos;q</string>\n</dict>\n</plist>\n",
    )
    var calls = installers.calls()
    assert_equal(calls[1].step, "fdesetup authrestart")
    assert_true(calls[1].input == bytes_of(plist))
    assert_equal(
        say.lines(),
        _list("softwareupdate --install: exited with code 0", "fdesetup authrestart: exited with code 0"),
    )
    var odd_dir = scratch("macos_apply_authrestart_odd")
    var odd_installers = FakeInstallers()
    var odd = rig_apply(odd_dir, base_mac(), odd_installers, KeptSay(), "a\x01b")
    _save(odd_dir, Plan("25H62", Install.update("L-25H62", True)))
    assert_equal(_install_error(odd).reason, "filevault_not_ready")
    assert_equal(len(odd_installers.calls()), 0)


# Proves the restart of a major upgrade runs the installer app's own `startosinstall` under the host's files with its arguments and
# the password on standard input. Catches an upgrade run through `softwareupdate`.
def test_the_restart_runs_startosinstall_of_the_planned_app() raises:
    var dir = scratch("macos_apply_startosinstall")
    var installers = FakeInstallers()
    var apply = rig_apply(dir, base_mac(), installers, KeptSay(), PASSWORD)
    _save(dir, Plan("26B70", Install.upgrade(APP)))
    var wanted = _list("--agreetolicense", "--nointeraction", "--user", ACCOUNT_NAME, "--stdinpass")
    installers.then(wanted, LaunchctlOutput.success(""))
    assert_true(apply.install(macos_params("run-1", 1, True)))
    assert_equal(installers.programs()[0][0], join(join(dir, "root"), "Applications/Install macOS Tahoe.app/Contents/Resources/startosinstall"))
    assert_equal(installers.calls()[0].step, "startosinstall")
    assert_true(installers.calls()[0].input == _input())


# Proves an install that exits non-zero, does not start or is killed fails `macos_install_failed` naming the step and the exit code
# alone, and a failed authenticated restart fails `filevault_authrestart_failed` the same way; a plan of another run fails
# `macos_plan_failed`. Catches a password or an output in an error.
def test_a_failed_install_names_its_step_and_exit_code_alone() raises:
    var dir = scratch("macos_apply_install_failed")
    var installers = FakeInstallers()
    var say = KeptSay()
    var apply = rig_apply(dir, base_mac(), installers, say, PASSWORD)
    _save(dir, Plan("25H62", Install.update("L-25H62", False)))
    var wanted = _list("--install", "L-25H62", "--agree-to-license", "--restart", "--user", ACCOUNT_NAME, "--stdinpass")
    installers.then(wanted, LaunchctlOutput.exit(3, PASSWORD))
    assert_equal(
        _install_error(apply),
        _failure("macos_install_failed", "softwareupdate --install: the program exited with code 3"),
    )
    installers.then_error(wanted, StdinError.timed_out("softwareupdate --install"))
    assert_equal(
        _install_error(apply),
        _failure(
            "macos_install_failed",
            "softwareupdate --install: the program did not finish within its deadline and was killed",
        ),
    )
    assert_equal(say.lines()[0], "softwareupdate --install: the program exited with code 3")
    _save(dir, Plan("25H62", Install.update("L-25H62", True)))
    installers.then(
        _list("--install", "L-25H62", "--agree-to-license", "--user", ACCOUNT_NAME, "--stdinpass"),
        LaunchctlOutput.success(""),
    )
    installers.then(_list("authrestart", "-inputplist"), LaunchctlOutput.exit(1, PASSWORD))
    assert_equal(
        _install_error(apply),
        _failure("filevault_authrestart_failed", "fdesetup authrestart: the program exited with code 1"),
    )
    for line in say.lines():
        assert_false(PASSWORD in line)
    var other = KeyedToolRunner()
    var apply2 = rig_apply(scratch("macos_apply_no_plan"), other, installers, KeptSay(), PASSWORD)
    var missing = _install_error(apply2)
    assert_equal(missing.reason, "macos_plan_failed")
    assert_true(missing.detail.endswith(" could not be read: " + String("No such file or directory (os error 2)")))


# Proves `verify` passes only on the plan's build, fails `macos_build_not_target` with both builds named otherwise and removes the
# major upgrade's installer app only after that; an app already gone is fine and a missing plan fails `macos_plan_failed`. Catches a
# removed installer on a Mac that is not at the target.
def test_verify_checks_the_target_build_and_removes_the_installer_app() raises:
    var dir = scratch("macos_apply_verify")
    var tool = base_mac()
    var apply = rig_apply(dir, tool, FakeInstallers(), KeptSay(), PASSWORD)
    _save(dir, Plan("25G62", Install.update("L-25G62", False)))
    apply.verify(macos_params("run-1", 1, False))
    _save(dir, Plan("26B70", Install.upgrade(APP)))
    put_installer(dir, "Install macOS Tahoe" + ".app")
    var app = join(join(dir, "root"), "Applications/Install macOS Tahoe" + ".app")
    assert_equal(
        _verify_error(apply),
        _failure("macos_build_not_target", "sw_vers reports the build 25G62, not the target build 26B70"),
    )
    assert_true(Bool(lstat(app)))
    tool.always(SW_VERS, List[String](), success("ProductVersion:\t27.1\nBuildVersion:\t26B70\n"))
    apply.verify(macos_params("run-1", 1, False))
    assert_false(Bool(lstat(app)))
    apply.verify(macos_params("run-1", 1, False))


# Proves `after_reboot` answers the build `sw_vers` reports and fails `macos_look_failed` when it fails or names no build. Catches
# a build read from the wrong line.
def test_after_reboot_reads_the_build() raises:
    var tool = base_mac()
    var apply = rig_apply(scratch("macos_apply_after"), tool, FakeInstallers(), KeptSay(), PASSWORD)
    var params = macos_params("run-1", 1, False)
    assert_equal(apply.after_reboot(params), "25G62")
    tool.always(SW_VERS, List[String](), success("ProductVersion:\t26.6\n"))
    var seen = KindError.failed("", "")
    try:
        _ = apply.after_reboot(params)
    except e:
        seen = e^
    assert_equal(seen, _failure("macos_look_failed", "sw_vers named no build"))
    tool.always_failure(SW_VERS, List[String](), ToolFailure.timed_out())
    try:
        _ = apply.after_reboot(params)
    except e:
        seen = e^
    assert_equal(seen, _failure("macos_look_failed", "sw_vers did not finish within its deadline"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
