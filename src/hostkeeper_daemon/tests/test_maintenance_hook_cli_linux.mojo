# =============================================================================
# test_maintenance_hook_cli_linux.mojo -- the Linux kinds' `prepare` from the hook's command line to its report: the stage of the
# `linux` kind over a fake host's programs and disk, and the `reboot` kind's `prepare`, each as `main_with` reports it.
# =============================================================================
#
# The port of the two tests of crates/hostkeeper-daemon/src/maintenance_hook/linux/tests.rs that start from the binary's command line
# (`the_hook_command_line_runs_the_linux_stage_to_its_report`, `the_hook_command_line_prepares_a_reboot_run_to_done`). They live in
# this package, not in `hostkeeper_daemon_maintenance`, because the line is parsed by `cli_parse` and the lock wait is the
# `package_lock_wait_secs` of `HookArgs`; the other `prepare` tests of the stage are `test_linux_prepare` of that package. The host is
# `testing_stage.FakeHost`: its programs, disk, lock waiter and own packages answer what the test scripts and record what they were
# asked, and nothing sleeps (a wait is recorded).
#
# Tests:
#   * test_the_hook_command_line_runs_the_linux_stage_to_its_report: `maintenance-hook prepare --params <file>
#     --package-lock-wait-secs 3` of a `linux` run, parsed by the binary's own command line and run by `main_with` over the stage of
#     a fake host, with room for the download runs apt's download with exactly its arguments, exits done (0) and reports class
#     release with nothing else; one byte short of twice the download runs no download and exits deferred (75) with the report of
#     class environment, reason `free_space_short` and its detail; with the lock held throughout it waits 2 then 1 seconds (the 3 the
#     flag gave) and exits deferred, reason `package_manager_busy`. Catches a prepare whose download is not run from the hook's entry,
#     a deferral reported as a failure (which would halt a host that was never touched), and a flag that does not reach the stage's
#     wait.
#   * test_the_hook_command_line_prepares_a_reboot_run_to_done: `maintenance-hook prepare --params <file>` of a run whose kinds are
#     `reboot`, over the real `reboot` kind whose programs are the fake's, exits done (0) with the report of class release and no
#     reason, and runs no program. Catches a `reboot` run whose stage exits 1 `unsupported_kind: reboot is not supported on this
#     host`, as the daemon reads the hook's exit and report.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Class, Outcome
from hostkeeper_steps._sys import join, write_private

from hostkeeper_daemon.cli_parse import parse
from hostkeeper_daemon.local_args import HookArgs
from hostkeeper_daemon.testing_cli import line
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook import HookPorts, HookStep, main_with
from hostkeeper_daemon_maintenance.hook_input import FileInput
from hostkeeper_daemon_maintenance.hook_ports import Unwired
from hostkeeper_daemon_maintenance.hook_registry import KindSet, stubs
from hostkeeper_daemon_maintenance.host import HostFacts
from hostkeeper_daemon_maintenance.linux_kinds import HostUpgrader, LinuxKind, RebootKind
from hostkeeper_daemon_maintenance.reboot import RebootNeed
from hostkeeper_daemon_maintenance.reboot_check import RebootCheck
from hostkeeper_daemon_maintenance.stage import Stage
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, FakeBootId, done, ending
from hostkeeper_daemon_maintenance.testing_stage import Answer, FakeHost, host_with, joined, joined_lists
from hostkeeper_daemon_maintenance.testing_tool import args

comptime APT: String = "/usr/bin/apt-get"
"""The package manager of the fake host."""

comptime FakeStage = Stage[FakeHost, FakeHost, FakeHost, FakeHost]
"""The stage over the fake host."""

comptime StagedKind = LinuxKind[HostUpgrader[FakeHost], FakeHost, FakeHost, FakeHost, FakeStage]
"""The `linux` kind staging with the fake host, whose own packages are the fake's."""

comptime FakeReboot = RebootKind[FakeHost, FakeHost]
"""The `reboot` kind whose programs are the fake's."""

comptime LINUX_PARAMS = '{"runId":"run-1","kinds":["MAINTENANCE_KIND_LINUX"],"linuxScope":"LINUX_SCOPE_SECURITY"}'
"""The parameters of a security run of `linux`."""

comptime REBOOT_PARAMS = '{"runId":"run-1","kinds":["MAINTENANCE_KIND_REBOOT"],"linuxScope":"LINUX_SCOPE_SECURITY"}'
"""The parameters of a run of `reboot`."""


struct Ended(Movable):
    """How a run of the hook ended: its outcome and what it wrote to standard output."""

    var outcome: Outcome
    var stdout: String

    def __init__(out self, outcome: Outcome, var stdout: String):
        self.outcome = outcome
        self.stdout = stdout^


# A fake host whose apt-get has one security update of 10 bytes to download.
def _apt_host() raises -> FakeHost:
    var fake = FakeHost()
    fake.always(args("update", "-qq"), Answer.ran(0, "", ""))
    fake.always(
        args("--simulate", "-qq", "dist-upgrade"),
        Answer.ran(0, "Inst openssl [3.0.13-0ubuntu3.2] (3.0.13-0ubuntu3.4 Ubuntu:24.04/noble-security [amd64])\n", ""),
    )
    fake.always(
        args("--print-uris", "-qq", "install", "--only-upgrade", "openssl"),
        Answer.ran(0, "'http://archive.example.com/openssl.deb' openssl.deb 10 SHA512:1\n", ""),
    )
    fake.always(
        args("--download-only", "-y", "-qq", "-o", "Dpkg::Options::=--force-confold", "install", "--only-upgrade", "openssl"),
        Answer.ran(0, "", ""),
    )
    return fake^


# The download apt is asked for by `_apt_host`'s stage.
def _download() -> List[String]:
    return args("--download-only", "-y", "-qq", "-o", "Dpkg::Options::=--force-confold", "install", "--only-upgrade", "openssl")


# The arguments of `hostkeeper maintenance-hook prepare --params <file> --package-lock-wait-secs <secs>`, parsed by the binary's own
# command line.
def _parsed(file: String, secs: String) raises -> HookArgs:
    var words = List[String]()
    words.append("maintenance-hook")
    words.append("prepare")
    words.append("--params")
    words.append(file)
    words.append("--package-lock-wait-secs")
    words.append(secs)
    var cli = parse(line(words))
    return cli.command.hook.value().copy()


# The reboot check whose collectors ask `fake`'s programs over the files under `root`.
def _check(fake: FakeHost, root: String) -> RebootCheck[FakeHost, FakeHost]:
    return RebootCheck[FakeHost, FakeHost](
        HostFacts[FakeHost](fake.copy(), HostRoot.at(root)),
        RebootNeed[FakeHost](fake.copy(), fake.copy(), HostRoot.at(root)),
    )


# The `linux` kind staging with `fake`'s stage over `root`, its own packages `fake`'s; its install and reboot check are never run by
# `prepare`.
def _staged(fake: FakeHost, root: String, wait: UInt64) -> StagedKind:
    return StagedKind(Optional[HostUpgrader[FakeHost]](), fake.copy(), _check(fake, root), fake.stage(root, wait))


# Runs `step` over the parameters file `file` through `main_with` over `kinds`, the stand-in record and reboot.
def _run[K: KindSet](var kinds: K, file: String, step: HookStep) -> Ended:
    var ports = HookPorts[K, Unwired, Unwired, FakeBootId](kinds^, Unwired(), Unwired(), FakeBootId(BOOT_A))
    var stdout = String()
    var outcome = main_with(step, FileInput(file), ports, stdout)
    return Ended(outcome, stdout^)


# Runs the hook's entry with the arguments `hook` over a registry whose `linux` kind is the stage of `fake` over `root`, its lock waited
# for the seconds `hook` names.
def _run_hook(fake: FakeHost, root: String, file: String, hook: HookArgs) raises -> Ended:
    var step = HookStep.from_word(hook.step)
    assert_true(Bool(step))
    return _run(stubs().with_linux(_staged(fake, root, hook.package_lock_wait_secs)), file, step.value())


# The report line of an ending of `class_`, `reason` and `detail`, as written to standard output.
def _written(outcome: Outcome, class_: Class, reason: String, detail: String) -> String:
    return ending(outcome, class_, Optional[String](reason), Optional[String](detail)).line + "\n"


# Proves, from the command line to the report: `maintenance-hook prepare --params <file> --package-lock-wait-secs 3` of a `linux` run,
# parsed by the binary's own command line and run by the hook's entry over a fake host's programs and disk,
#   - with room, runs apt's download with exactly its arguments, exits done and reports nothing else;
#   - one byte short of twice the download, runs no download and exits deferred (75) with the report of class `environment`, reason
#     `free_space_short` and its detail;
#   - with the lock held throughout, waits 2 then 1 seconds (the 3 the flag gave) and exits deferred, reason `package_manager_busy`.
# Catches a prepare whose download is not run from the hook's entry, a deferral reported as a failure (which would halt a host that
# was never touched), or a flag that does not reach the stage's wait.
def test_the_hook_command_line_runs_the_linux_stage_to_its_report() raises:
    var root = host_with("cli-linux-hook", APT)
    var file = join(root, "params.json")
    write_private(file, String(LINUX_PARAMS).as_bytes())
    var hook = _parsed(file, "3")
    assert_equal(hook.step, "prepare")
    assert_equal(hook.params, file)
    assert_equal(Int(hook.package_lock_wait_secs), 3)

    var fake = _apt_host()
    fake.free(UInt64(20))
    var roomy = _run_hook(fake, root, file, hook)
    assert_true(roomy.outcome == Outcome.SUCCESS)
    assert_equal(roomy.stdout, done().line + "\n")
    var lists = fake.arg_lists()
    assert_equal(joined(lists[len(lists) - 1]), joined(_download()))

    var short = _apt_host()
    short.free(UInt64(19))
    var deferred = _run_hook(short, root, file, hook)
    assert_true(deferred.outcome == Outcome.DEFERRED)
    assert_equal(
        deferred.stdout,
        _written(
            Outcome.DEFERRED,
            Class.ENVIRONMENT,
            "free_space_short",
            "/var/cache/apt/archives has 19 bytes free; the download of 10 bytes needs 20",
        ),
    )
    var wanted = joined(_download())
    var lists_short = short.arg_lists()
    for i in range(len(lists_short)):
        assert_true(joined(lists_short[i]) != wanted, joined_lists(lists_short))

    var locked = _apt_host()
    locked.always(
        args("update", "-qq"),
        Answer.ran(100, "", "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 7 (apt)"),
    )
    var busy = _run_hook(locked, root, file, hook)
    assert_true(busy.outcome == Outcome.DEFERRED)
    assert_equal(
        busy.stdout,
        _written(
            Outcome.DEFERRED,
            Class.ENVIRONMENT,
            "package_manager_busy",
            "the package manager's lock was held for 3s of 3s (apt-get update)",
        ),
    )
    var waits = locked.waits()
    assert_equal(len(waits), 2)
    assert_equal(Int(waits[0]), 2)
    assert_equal(Int(waits[1]), 1)


# Proves, from the command line to the report: `maintenance-hook prepare --params <file>` of a run whose kinds are `["MAINTENANCE_KIND_REBOOT"]`,
# parsed by the binary's own command line and run by the hook's entry over the real `reboot` kind, exits done (0) with the report of
# class `release` and no reason, and runs no program. Catches a `reboot` run whose stage exits 1 `unsupported_kind: reboot is not
# supported on this host`, as the daemon reads the hook's exit and report.
def test_the_hook_command_line_prepares_a_reboot_run_to_done() raises:
    var root = host_with("cli-linux-reboot", APT)
    var file = join(root, "params.json")
    write_private(file, String(REBOOT_PARAMS).as_bytes())
    var hook = _parsed(file, "300")
    assert_equal(Int(hook.package_lock_wait_secs), 300)
    var fake = _apt_host()
    var kinds = stubs().with_linux(_staged(fake, root, hook.package_lock_wait_secs)).with_reboot(
        FakeReboot(_check(fake, root))
    )
    var ended = _run(kinds^, file, HookStep.from_word(hook.step).value())
    assert_true(ended.outcome == Outcome.SUCCESS)
    assert_equal(ended.stdout, done().line + "\n")
    assert_equal(len(fake.calls()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
