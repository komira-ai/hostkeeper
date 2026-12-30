# =============================================================================
# test_device_check.mojo -- the device program's checks of launchd, the service manager, the boot id and the process probe, over
# fakes, and the program's report.
# =============================================================================
#
# The launchd half of crates/hostkeeper-privileged/tests/device_mac.rs. `release.yml`'s job `macos-device` runs the program as
# root on a Mac; these tests run its decisions over the scripted launchd on any host, and the program itself against a launchctl
# that is not there, where every check that needs launchd fails and the exit is 1.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_launchd.device_check import (
    Finding,
    all_held,
    check_boot_id,
    check_launcher,
    check_process,
    check_service_manager,
    hook_script,
    report,
    run_device,
)
from hostkeeper_launchd.launcher import LaunchdLauncher
from hostkeeper_launchd.launchctl import LaunchctlOutput, print_args
from hostkeeper_launchd.label import Label
from hostkeeper_launchd.manager import LaunchdServiceManager
from hostkeeper_launchd.procid import FileId, LaunchdProcessProbe, StdFileIdentity
from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_launchd.testing import Ending, FakeFileIdentity, FakeLaunchd, FakeLaunchctl, FakePace, FakePidInfo
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_steps._sys import chmod, join, write_atomic
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.step_log import NoLog

comptime UNIT = "updater-hkci-prepare-5"
comptime LABEL = "dev.hostkeeper.hostkeeper.step.hkci.prepare.5"


def _launcher(
    launchd: FakeLaunchd, dir: String
) -> LaunchdLauncher[FakeLaunchd, FakePace, NoLog]:
    return LaunchdLauncher[FakeLaunchd, FakePace, NoLog](launchd.copy(), FakePace(), join(dir, "jobs"), NoLog())


def _hook(dir: String) raises -> String:
    write_atomic(dir, "hook", hook_script().as_bytes())
    chmod(join(dir, "hook"), 0o755)
    return join(dir, "hook")


# Proves the hook the device program runs prints `ready` and exits 75, the code a deferred step gives. Catches a hook that
# would end the launcher check on another code.
def test_the_hook_script_prints_ready_and_exits_75() raises:
    assert_equal(hook_script(), "#!/bin/sh\necho ready\nexit 75\n")


# Proves the launcher check holds when the step ended 75 with the last line `ready` and its job is no longer loaded, and fails
# naming what differed when the code, the report or the unload is wrong. Catches a check that passes a step that did not run.
def test_the_launcher_check_judges_the_code_the_report_and_the_unload() raises:
    var dir = scratch(test_tmpdir(), "launchd_device_launcher")
    var hook = _hook(dir)
    var good = FakeLaunchd()
    good.always_ends(LABEL, 1, Ending.exit(75, "ready\n", ""))
    var gone = FakeLaunchctl()
    gone.always(print_args(Label.parse(LABEL)), LaunchctlOutput.not_loaded())
    var found = check_launcher(_launcher(good, dir), hook, UNIT, gone)
    assert_true(found.ok)
    assert_equal(found.name, "launcher")
    assert_equal(found.detail, "the step exited 75 and printed ready; its job is booted out")
    var wrong_code = FakeLaunchd()
    wrong_code.always_ends(LABEL, 1, Ending.exit(3, "ready\n", ""))
    found = check_launcher(_launcher(wrong_code, dir), hook, UNIT, gone)
    assert_false(found.ok)
    assert_equal(found.detail, "the step exited Some(3) and printed Some(\"ready\"), not 75 and ready")
    var wrong_line = FakeLaunchd()
    wrong_line.always_ends(LABEL, 1, Ending.exit(75, "other\n", ""))
    found = check_launcher(_launcher(wrong_line, dir), hook, UNIT, gone)
    assert_false(found.ok)
    var failing = FakeLaunchd()
    failing.fail_bootstrap(LABEL)
    found = check_launcher(_launcher(failing, dir), hook, UNIT, gone)
    assert_false(found.ok)
    assert_true(found.detail.startswith("the launcher failed: "))
    var held = FakeLaunchd()
    held.always_ends(LABEL, 1, Ending.exit(75, "ready\n", ""))
    var still = FakeLaunchctl()
    still.always(
        print_args(Label.parse(LABEL)), LaunchctlOutput.success("system/x = {\n\tstate = running\n\tpid = 3\n}\n")
    )
    found = check_launcher(_launcher(held, dir), hook, UNIT, still)
    assert_false(found.ok)
    assert_equal(found.detail, "the job is still loaded after the step")


# Proves the service-manager check holds for a label launchd does not hold (not found) and fails for one it does. Catches a
# manager that reads another label's job.
def test_the_service_manager_check() raises:
    var absent = FakeLaunchctl()
    absent.always(print_args(Label.parse("dev.hostkeeper.no-such-job")), LaunchctlOutput.not_loaded())
    var found = check_service_manager(LaunchdServiceManager[FakeLaunchctl](absent), "dev.hostkeeper.no-such-job")
    assert_true(found.ok)
    assert_equal(found.detail, "a job that is not loaded is NotFound with the words not loaded")
    var present = FakeLaunchctl()
    present.always(
        print_args(Label.parse("dev.hostkeeper.no-such-job")),
        LaunchctlOutput.success("system/x = {\n\tstate = running\n\tpid = 3\n}\n"),
    )
    found = check_service_manager(LaunchdServiceManager[FakeLaunchctl](present), "dev.hostkeeper.no-such-job")
    assert_false(found.ok)
    assert_equal(found.detail, "the state is Active, sub running")
    var broken = FakeLaunchctl()
    found = check_service_manager(LaunchdServiceManager[FakeLaunchctl](broken), "dev.hostkeeper.no-such-job")
    assert_false(found.ok)
    assert_true(found.detail.startswith("the service manager failed: "))


# Proves the boot-id check holds for a UUID the sysctl gives and fails for what it cannot read. Catches a boot id that is empty
# taken as read.
def test_the_boot_id_check() raises:
    var runner = FakeCommandRunner()
    runner.then(
        CommandOutput(Optional[Int32](Int32(0)), List[UInt8](String("6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64\n").as_bytes()), False)
    )
    var found = check_boot_id(SysctlBootId[FakeCommandRunner](runner.copy()))
    assert_true(found.ok)
    assert_equal(found.detail, "6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64")
    found = check_boot_id(SysctlBootId[FakeCommandRunner](runner.copy()))
    assert_false(found.ok)
    assert_true(found.detail.startswith("the boot id cannot be read"))


# Proves the process check holds when the probe's identity names the pid with a start time and its digest is that of the file
# given, and fails when the digest differs or the probe cannot read the pid. Catches a probe that digests another file.
def test_the_process_check() raises:
    var dir = scratch(test_tmpdir(), "launchd_device_process")
    write_atomic(dir, "exe", String("abc").as_bytes())
    var path = join(dir, "exe")
    var pids = FakePidInfo()
    var id = StdFileIdentity().device_inode(path)
    pids.set(UInt32(9), path, UInt64(1234), id)
    var probe = LaunchdProcessProbe[FakePidInfo, FakeFileIdentity](pids.copy(), FakeFileIdentity())
    var hex = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    var found = check_process(probe, UInt32(9), path)
    assert_true(found.ok)
    assert_equal(found.detail, "pid 9 started at 1234 microseconds and runs " + path + " with digest " + hex)
    found = check_process(probe, UInt32(10), path)
    assert_false(found.ok)
    assert_equal(found.detail, "process 10 cannot be read: no such process")
    write_atomic(dir, "other", String("abd").as_bytes())
    found = check_process(probe, UInt32(9), join(dir, "other"))
    assert_false(found.ok)
    assert_true(found.detail.startswith("the probe's digest " + hex + " is not that of "))


# Proves the report names each finding with ok or FAILED and its detail, one line each, and is held only when every finding is.
# Catches a report that hides a failure.
def test_the_report() raises:
    var findings = List[Finding]()
    findings.append(Finding("launcher", True, "fine"))
    findings.append(Finding("boot id", False, "no uuid"))
    assert_equal(report(findings), "launcher: ok: fine\nboot id: FAILED: no uuid\n")
    assert_false(all_held(findings))
    findings[1].ok = True
    assert_true(all_held(findings))
    assert_true(all_held(List[Finding]()))


# Proves the program against a host where launchctl is not there: every check that needs launchd fails, nothing is left in the
# jobs directory, and the exit is 1 with a line for each check. Catches a device run that passes without launchd.
def test_the_program_fails_where_there_is_no_launchctl() raises:
    var dir = scratch(test_tmpdir(), "launchd_device_run")
    var run = run_device(join(dir, "work"), join(dir, "jobs"), join(dir, "no-launchctl"))
    assert_equal(run.code, 1)
    assert_true("launcher: FAILED: the launcher failed: " in run.text)
    assert_true("service manager: FAILED: " in run.text)
    assert_true("boot id: " in run.text)
    assert_true("process: " in run.text)
    assert_equal(len(run.text.splitlines()), 4)


# Proves a work directory that cannot be made is a failed launcher check that says the hook cannot be written, and the other
# three checks still run. Catches a device run that stops, or passes, when its own files cannot be written.
def test_the_program_fails_where_the_hook_cannot_be_written() raises:
    var dir = scratch(test_tmpdir(), "launchd_device_no_work")
    write_atomic(dir, "file", String("x").as_bytes())
    var run = run_device(join(join(dir, "file"), "work"), join(dir, "jobs"), join(dir, "no-launchctl"))
    assert_equal(run.code, 1)
    assert_true("launcher: FAILED: the launcher failed: the hook cannot be written: " in run.text)
    assert_equal(len(run.text.splitlines()), 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
