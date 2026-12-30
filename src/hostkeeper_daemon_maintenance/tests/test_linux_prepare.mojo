# =============================================================================
# test_linux_prepare.mojo -- the `linux` kind's `prepare`: it is the stage, end to end through the hook's step; a kind given no stage does not
# prepare. The `prepare` of `reboot` is done and runs nothing, alone and beside the `linux` stage.
# =============================================================================
#
# The port of tests 1, 2, 4, 5 and 6 of crates/hostkeeper-daemon/src/maintenance_hook/linux/tests.rs. Tests 3 and 7 (the hook's command line, from the
# arguments to the report) are the daemon package's `test_maintenance_hook_cli_linux`: the command line is not a DM item. Every test runs the real
# `LinuxKind` and `RebootKind` over the `FakeHost` of testing_stage, the run through `run_step` over the registry of the two kinds.
#
# - test_prepare_of_the_linux_kind_is_its_stage: the hook's prepare of a linux run is the stage: with room for twice the download it downloads and is
#   done; one byte short it is deferred (exit 75), reason free_space_short, with no download run. Catches the linux kind's prepare left a stub, or a
#   short disk that fails the step and so halts a host that was never touched.
# - test_a_linux_kind_with_no_stage_does_not_prepare: a linux kind given no stage answers unsupported_kind to prepare and runs nothing. Catches a
#   prepare that succeeds without staging.
# - test_the_prepare_of_a_reboot_run_is_done_and_runs_nothing: the hook's prepare of a run of reboot alone is done and runs no program and reads no
#   disk, on a host that has a reboot due and a package manager; the reboot kind's own prepare succeeds. Catches a reboot kind whose prepare answers
#   unsupported_kind, which defers every run that includes a restart, or one that stages packages it will not install.
# - test_the_prepare_of_a_linux_and_reboot_run_is_the_linux_stage_alone: the hook's prepare of a run of linux and reboot (in either order on the wire)
#   is done and runs exactly the linux stage's four apt programs, the last the download, and nothing for reboot. Catches a reboot kind whose prepare
#   fails after the linux stage succeeded, or one that runs a program of its own.
# - test_a_deferred_linux_stage_defers_a_run_that_also_reboots: in a run of linux and reboot, a linux stage that defers (one byte short of twice the
#   download) still defers the hook's prepare (exit 75, free_space_short, its detail), the reboot kind's success does not hide it, and nothing is
#   downloaded. Catches a prepare that lets the last kind's ending stand for the run, which would drain a host whose download never happened.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Outcome
from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope, MaintenanceKind as WireKind
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook import Ending, HookPorts, HookStep, run_step
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.hook_ports import Unwired
from hostkeeper_daemon_maintenance.hook_registry import Registry
from hostkeeper_daemon_maintenance.host import HostFacts
from hostkeeper_daemon_maintenance.linux_apt import AptUpgrade
from hostkeeper_daemon_maintenance.linux_kinds import LinuxKind, NoStage, RebootKind
from hostkeeper_daemon_maintenance.reboot import RebootNeed
from hostkeeper_daemon_maintenance.reboot_check import RebootCheck
from hostkeeper_daemon_maintenance.stage import Stage
from hostkeeper_daemon_maintenance.stage_calls import REASON_SPACE_SHORT
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A, FakeBootId, wires
from hostkeeper_daemon_maintenance.testing_linux_check import scoped
from hostkeeper_daemon_maintenance.testing_look import put_empty
from hostkeeper_daemon_maintenance.testing_stage import Answer, FakeHost, host_with, joined, joined_lists, params
from hostkeeper_daemon_maintenance.testing_tool import args

comptime APT: String = "/usr/bin/apt-get"
comptime SHORT_DETAIL: String = "/var/cache/apt/archives has 19 bytes free; the download of 10 bytes needs 20"

comptime _Upgrade = AptUpgrade[FakeHost]
comptime _Staged = LinuxKind[_Upgrade, FakeHost, FakeHost, FakeHost, Stage[FakeHost, FakeHost, FakeHost, FakeHost]]
comptime _Unstaged = LinuxKind[_Upgrade, FakeHost, FakeHost, FakeHost, NoStage]
comptime _Both = Registry[_Staged, RebootKind[FakeHost, FakeHost]]


def _download() -> List[String]:
    return args("--download-only", "-y", "-qq", "-o", "Dpkg::Options::=--force-confold", "install", "--only-upgrade", "openssl")


def _apt_host() raises -> FakeHost:
    """A fake host whose apt-get has one security update of 10 bytes to download."""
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
    fake.always(_download(), Answer.ran(0, "", ""))
    return fake^


def _check(fake: FakeHost, root: String) -> RebootCheck[FakeHost, FakeHost]:
    """The reboot check whose programs are the fake's, over the files under `root`, so any program it ran is one of the fake's calls."""
    return RebootCheck[FakeHost, FakeHost](
        HostFacts[FakeHost](fake.copy(), HostRoot.at(root)),
        RebootNeed[FakeHost](fake.copy(), fake.copy(), HostRoot.at(root)),
    )


def _staged(fake: FakeHost, root: String, lock_wait_secs: UInt64) -> _Staged:
    """The linux kind staging with the fake's stage, its own packages the fake's; its install and reboot check are never run by prepare."""
    return _Staged(Optional[_Upgrade](), fake.copy(), _check(fake, root), fake.stage(root, lock_wait_secs))


def _reboot_kind(fake: FakeHost, root: String) -> RebootKind[FakeHost, FakeHost]:
    return RebootKind[FakeHost, FakeHost](_check(fake, root))


def _params_of(kinds: List[WireKind]) raises -> MaintainParams:
    """The parameters of a run of `kinds` under the security scope."""
    return MaintainParams.new(scoped(kinds, WireScope(WireScope.LINUX_SCOPE_SECURITY)))


def _prepare_both(fake: FakeHost, root: String, params: MaintainParams) -> Ending:
    """The hook's prepare of `params` over a registry of the real linux kind staged by the fake and the real reboot kind whose programs are the fake's."""
    var registry = Registry(_staged(fake, root, 300), _reboot_kind(fake, root))
    var ports = HookPorts(registry^, Unwired(), Unwired(), FakeBootId(BOOT_A))
    return run_step(HookStep.prepare(), params, ports)


def _deferred_short() -> Ending:
    return Ending(Outcome.DEFERRED, Optional[String](REASON_SPACE_SHORT), Optional[String](SHORT_DETAIL))


def test_prepare_of_the_linux_kind_is_its_stage() raises:
    var root = host_with("linux-kind-prepare", APT)
    var fake = _apt_host()
    fake.free(20)
    var registry = Registry(_staged(fake, root, 300), _reboot_kind(fake, root))
    var ports = HookPorts(registry^, Unwired(), Unwired(), FakeBootId(BOOT_A))
    var ending = run_step(HookStep.prepare(), params(WireScope(WireScope.LINUX_SCOPE_SECURITY)), ports)
    assert_equal(ending.outcome, Outcome.SUCCESS)
    assert_equal(len(fake.arg_lists()), 4)

    var short = _apt_host()
    short.free(19)
    var second_registry = Registry(_staged(short, root, 300), _reboot_kind(short, root))
    var second_ports = HookPorts(second_registry^, Unwired(), Unwired(), FakeBootId(BOOT_A))
    var deferred = run_step(HookStep.prepare(), params(WireScope(WireScope.LINUX_SCOPE_SECURITY)), second_ports)
    assert_equal(deferred, _deferred_short())
    assert_equal(len(short.arg_lists()), 3)


def test_a_linux_kind_with_no_stage_does_not_prepare() raises:
    var root = host_with("linux-kind-unstaged", APT)
    var fake = _apt_host()
    var kind = _Unstaged(Optional[_Upgrade](), fake.copy(), _check(fake, root), NoStage())
    var refused = Optional[KindError]()
    var order = params(WireScope(WireScope.LINUX_SCOPE_SECURITY))
    try:
        kind.prepare(order)
    except e:
        refused = Optional[KindError](e^)
    assert_true(Bool(refused), "an unstaged kind prepared")
    assert_equal(refused.value(), KindError.unsupported(Kind.linux()))
    assert_equal(len(fake.calls()), 0)


def test_the_prepare_of_a_reboot_run_is_done_and_runs_nothing() raises:
    var root = host_with("reboot-kind-prepare", APT)
    put_empty(root, "/run/reboot-required")
    var fake = _apt_host()
    var order = _params_of(wires(Kind.reboot()))
    _reboot_kind(fake, root).prepare(order)
    assert_equal(_prepare_both(fake, root, order), Ending.done())
    assert_equal(len(fake.calls()), 0)
    assert_equal(len(fake.measured()), 0)
    assert_equal(len(fake.made()), 0)


def test_the_prepare_of_a_linux_and_reboot_run_is_the_linux_stage_alone() raises:
    var root = host_with("linux-reboot-prepare", APT)
    for which in range(2):
        var fake = _apt_host()
        fake.free(20)
        var kinds = wires(Kind.linux(), Kind.reboot()) if which == 0 else wires(Kind.reboot(), Kind.linux())
        assert_equal(_prepare_both(fake, root, _params_of(kinds)), Ending.done(), String(which))
        var lists = fake.arg_lists()
        assert_equal(len(lists), 4, joined_lists(lists))
        assert_equal(joined(lists[3]), joined(_download()))
        var calls = fake.calls()
        for i in range(len(calls)):
            assert_equal(calls[i].program, APT)


def test_a_deferred_linux_stage_defers_a_run_that_also_reboots() raises:
    var root = host_with("linux-reboot-short", APT)
    var fake = _apt_host()
    fake.free(19)
    assert_equal(_prepare_both(fake, root, _params_of(wires(Kind.linux(), Kind.reboot()))), _deferred_short())
    var lists = fake.arg_lists()
    for i in range(len(lists)):
        assert_false(joined(lists[i]) == joined(_download()), "the download ran on a short disk")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
