# =============================================================================
# device_check.mojo -- the checks the device program makes of launchd on a Mac, as functions over the package's own ports.
# =============================================================================
#
# The port of the launchd half of crates/hostkeeper-privileged/tests/device_mac.rs (the checks of `macos-device`, which runs as
# root under launchd). Each check is a function over the port it judges and gives a `Finding`; `run_device` builds the real ports
# and runs the four checks: the launcher (a step that exits 75 and prints `ready`, and whose job is gone after it), the service
# manager (a label launchd does not hold is `NotFound`), the boot id (a UUID) and the process probe (this process's identity and
# the digest of the file it runs).
#
# Deviations from the Rust: the checks are functions that report a `Finding` where the Rust asserts, so that they are measured on
# Linux on fakes; the program's report has one line for each check, `<name>: ok: <detail>` or `<name>: FAILED: <detail>`, and its
# exit is 1 when a check failed; the program's own pid is that of the parent of a `/bin/sh` child (komira's `macos_sys` has no
# `getpid`), and the file it runs is the path `ps` gives for it.
#
# Not ported: the Rust test's check of `Platform` and the `uninstall` and `install` flows of the package; those belong to the
# packages that use them.
# =============================================================================

from hostkeeper_hook import Step

from crypto import sha256
from hostkeeper_config.debug_text import debug_str
from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_launchd.label import Label
from hostkeeper_launchd.launchctl import Launchctl, LaunchctlProcess, print_job
from hostkeeper_launchd.launcher import LaunchdLauncher, SystemPace
from hostkeeper_launchd.manager import LaunchdServiceManager
from hostkeeper_launchd.procid import LaunchdProcessProbe, MacPidInfo, StdFileIdentity
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_observe.limits import hex_digest
from hostkeeper_observe.ports import ActiveState, ProcessProbe, ServiceManager
from hostkeeper_steps._sys import chmod, join, mkdir_p, read_file, write_atomic
from hostkeeper_steps.clock import BootIdSource
from hostkeeper_steps.launcher import Bound, Invocation, StepCall, StepLauncher
from hostkeeper_steps.step_log import NoLog

comptime STEP_UNIT = "updater-hkci-prepare-5"
"""The unit of the step the launcher check runs: a step unit, so its label is `dev.hostkeeper.hostkeeper.step.hkci.prepare.5`."""
comptime ABSENT_JOB = "dev.hostkeeper.no-such-job"
"""A label no launchd holds."""
comptime PS = "/bin/ps"
comptime _SH = "/bin/sh"
comptime _DEADLINE_MS: UInt64 = 30_000
comptime _OUTPUT_MAX = 4096


@fieldwise_init
struct Finding(Copyable, Movable):
    """What one check found."""

    var name: String
    var ok: Bool
    var detail: String


@fieldwise_init
struct DeviceRun(Copyable, Movable):
    """The program's result: its exit code and the report it printed."""

    var code: Int
    var text: String


def hook_script() -> String:
    """The hook the launcher check runs: it prints `ready` and exits 75, the code of a deferred step."""
    return "#!/bin/sh\necho ready\nexit 75\n"


def _launcher_finding[L: StepLauncher, V: Launchctl](launcher: L, hook: String, unit: String, verifier: V) raises -> Finding:
    var name = String("launcher")
    var call = StepCall(
        "hkci",
        Invocation(Step.PREPARE, Optional[String](), Optional[String]()),
        List[String](),
        hook,
        unit,
        Bound.seconds(60),
    )
    var done = launcher.run(call)
    var code = String("None")
    if done.code:
        code = "Some(" + String(done.code.value()) + ")"
    var last = String("None")
    if done.last_line:
        last = "Some(" + debug_str(done.last_line.value()) + ")"
    if not done.code or done.code.value() != 75 or not done.last_line or done.last_line.value() != "ready":
        return Finding(name, False, "the step exited " + code + " and printed " + last + ", not 75 and ready")
    var label = Label.from_unit(unit)
    if print_job(verifier, label).is_loaded:
        return Finding(name, False, "the job is still loaded after the step")
    return Finding(name, True, "the step exited 75 and printed ready; its job is booted out")


def check_launcher[L: StepLauncher, V: Launchctl](launcher: L, hook: String, unit: String, verifier: V) -> Finding:
    """Runs `hook` as the step `unit` through `launcher`: it must exit 75 with the last line `ready`, and `verifier` (a `launchctl`
    that is asked, after the run, about the step's job) must no longer hold the job."""
    try:
        return _launcher_finding(launcher, hook, unit, verifier)
    except e:
        return Finding("launcher", False, "the launcher failed: " + String(e))


def check_service_manager[M: ServiceManager](manager: M, label: String) -> Finding:
    """A job launchd does not hold is `NotFound`, with the words `not loaded`."""
    var name = String("service manager")
    try:
        var state = manager.unit_state(label)
        if state.active == ActiveState.NOT_FOUND and state.sub == "not loaded":
            return Finding(name, True, "a job that is not loaded is NotFound with the words not loaded")
        return Finding(name, False, "the state is " + String(state.active) + ", sub " + state.sub)
    except e:
        return Finding(name, False, "the service manager failed: " + String(e))


def check_boot_id[S: BootIdSource](source: S) -> Finding:
    """The boot id of the host reads, and is a UUID."""
    var name = String("boot id")
    try:
        return Finding(name, True, source.read().as_str())
    except e:
        return Finding(name, False, "the boot id cannot be read: " + String(e))


def check_process[P: ProcessProbe](probe: P, pid: UInt32, exe_path: String) -> Finding:
    """The probe names `pid` with a start time, and its digest of the file `pid` runs is the digest of the file at `exe_path`."""
    var name = String("process")
    try:
        return _process_finding(probe, pid, exe_path)
    except e:
        return Finding(name, False, String(e))


def _process_finding[P: ProcessProbe](probe: P, pid: UInt32, exe_path: String) raises -> Finding:
    var name = String("process")
    var identity = probe.identity(pid)
    var digest = hex_digest(probe.exe_digest(pid))
    var expected = hex_digest(sha256(Span(read_file(exe_path))))
    if digest != expected:
        return Finding(name, False, "the probe's digest " + digest + " is not that of " + exe_path + ", " + expected)
    return Finding(
        name,
        True,
        "pid "
        + String(identity.pid)
        + " started at "
        + String(identity.start_time)
        + " microseconds and runs "
        + exe_path
        + " with digest "
        + digest,
    )


def report(findings: List[Finding]) -> String:
    """One line for each finding: `<name>: ok: <detail>` or `<name>: FAILED: <detail>`."""
    var text = String()
    for finding in findings:
        text += finding.name + (": ok: " if finding.ok else ": FAILED: ") + finding.detail + "\n"
    return text^


def all_held(findings: List[Finding]) -> Bool:
    """Whether every finding holds."""
    for finding in findings:
        if not finding.ok:
            return False
    return True


def _own_pid(runner: ProcessRunner) raises -> UInt32:
    """The pid of this process: the parent of the `/bin/sh` the runner starts."""
    var argv = List[String]()
    argv.append(String(_SH))
    argv.append("-c")
    argv.append("echo $PPID")
    var output = runner.run(argv, _DEADLINE_MS)
    var text = String(unsafe_from_utf8=Span(output.stdout)).strip()
    return UInt32(Int(text))


def _this_process(runner: ProcessRunner) raises -> Finding:
    var pids = MacPidInfo[ProcessRunner](runner.copy())
    var pid = _own_pid(runner)
    var path = pids.path(pid)
    var probe = LaunchdProcessProbe[MacPidInfo[ProcessRunner], StdFileIdentity](pids^, StdFileIdentity())
    return check_process(probe, pid, path)


def _check_this_process(runner: ProcessRunner) -> Finding:
    try:
        return _this_process(runner)
    except e:
        return Finding("process", False, "this process cannot be read: " + String(e))


def run_device(work_dir: String, jobs_dir: String, launchctl_program: String) -> DeviceRun:
    """The program: the four checks over the real ports, `launchctl_program` being the `launchctl` to run, the hook written in
    `work_dir` and the step's job kept in `jobs_dir`. The exit is 0 when every check held and 1 otherwise."""
    var findings = List[Finding]()
    var runner = ProcessRunner(_OUTPUT_MAX)
    var launchctl = LaunchctlProcess(launchctl_program, 60_000)
    var hook = join(work_dir, "hook")
    var prepared = True
    try:
        mkdir_p(work_dir)
        write_atomic(work_dir, "hook", hook_script().as_bytes())
        chmod(hook, 0o755)
    except e:
        prepared = False
        findings.append(Finding("launcher", False, "the launcher failed: the hook cannot be written: " + String(e)))
    if prepared:
        var launcher = LaunchdLauncher[LaunchctlProcess, SystemPace, NoLog](
            launchctl.copy(), SystemPace(), jobs_dir, NoLog()
        )
        findings.append(check_launcher(launcher, hook, String(STEP_UNIT), launchctl.copy()))
    findings.append(
        check_service_manager(LaunchdServiceManager[LaunchctlProcess](launchctl.copy()), String(ABSENT_JOB))
    )
    findings.append(check_boot_id(SysctlBootId[ProcessRunner](runner.copy())))
    findings.append(_check_this_process(runner))
    return DeviceRun(0 if all_held(findings) else 1, report(findings))
