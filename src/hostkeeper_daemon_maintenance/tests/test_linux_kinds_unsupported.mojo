# =============================================================================
# test_linux_kinds_unsupported.mojo -- the steps the `linux` and `reboot` kinds do not do themselves: a kind with no stage, the
# verify the hook's own check does, the reboot kind's empty prepare, the restart neither kind has, and the kinds built for this host.
# =============================================================================
#
# New tests: the Rust reached these arms only through the hook's linux stage and check (crates/hostkeeper-daemon/src/
# maintenance_hook/linux), which are steps of the hook's own tests. Here the kinds are called directly over a scratch host
# (`testing_linux`), so that no arm of `linux_kinds` is covered by another package's tests.
#
# Tests:
#   test_an_unstaged_linux_kind_is_unsupported_in_prepare  -- a `linux` kind with no stage fails its prepare as
#       `KindError.unsupported(linux)` and runs no program. Catches a kind with no staging that reports it staged.
#   test_a_staged_linux_kind_prepares_through_its_stage  -- a `linux` kind with a stage runs it once with the run's parameters,
#       and a stage that defers or fails ends the prepare with its error unchanged. Catches a prepare that skips its stage, or one
#       that turns a deferral into a failure.
#   test_verify_of_both_kinds_is_unsupported  -- the verify of the `linux` and of the `reboot` kind is `unsupported` naming the
#       kind: on a host the hook checks them with its own check. Catches a verify that passes with nothing checked.
#   test_the_reboot_kind_prepares_and_asks_for_a_reboot_without_a_program  -- the `reboot` kind's prepare succeeds, its cutover
#       is always `Cutover.reboot_needed()`, and neither runs a program or reads the host. Catches a reboot-only run that stages
#       or installs.
#   test_neither_kind_has_a_restart_of_its_own  -- the restart of both kinds is False (the host's rebooter reboots). Catches a kind
#       that claims to have restarted the host itself, so the hook never asks the rebooter.
#   test_after_the_reboot_both_kinds_say_the_kernel_the_host_runs  -- `after_reboot` of both kinds is the running kernel. Catches
#       a version recorded from the newest installed kernel, not the running one.
#   test_at_host_kinds_are_built  -- the kinds of this host build over the host's own files, with no stage and no program run.
#       Catches a kind built over a scratch root, or a constructor that overflows for the largest lock wait.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind, PrepareStage
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.linux_apt import AptUpgrade
from hostkeeper_daemon_maintenance.linux_kinds import (
    LinuxKind,
    NoStage,
    RebootKind,
    linux_kind_at_host,
    linux_kind_unstaged,
    reboot_kind_at_host,
)
from hostkeeper_daemon_maintenance.testing_hook import Effects, params
from hostkeeper_daemon_maintenance.testing_linux import (
    LOCK_WAIT,
    OLD_KERNEL,
    ScriptedOwn,
    base_root,
    kinds_linux,
    own,
    reboot_check_over,
    uname_answering,
)
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner

comptime Apt = AptUpgrade[KeyedToolRunner]
comptime Unstaged = LinuxKind[Apt, ScriptedOwn, KeyedToolRunner, KeyedToolRunner, NoStage]


# A stage that logs the run it was asked for and ends with `error` when it has one.
struct _Stage(PrepareStage, Copyable, Movable):
    var effects: Effects
    var error: Optional[KindError]

    def __init__(out self, effects: Effects, var error: Optional[KindError]):
        self.effects = effects.copy()
        self.error = error^

    def run(self, params: MaintainParams) raises KindError:
        self.effects.push("stage " + params.run_id())
        if self.error:
            raise self.error.value().copy()


comptime Staged = LinuxKind[Apt, ScriptedOwn, KeyedToolRunner, KeyedToolRunner, _Stage]


# A scratch host running `OLD_KERNEL`, its two scripted programs (nothing scripted for `needrestart`), and kinds over it.
struct Rig(Movable):
    var root: String
    var uname: KeyedToolRunner
    var needrestart: KeyedToolRunner

    def __init__(out self, name: String) raises:
        self.root = base_root(name)
        self.uname = uname_answering(OLD_KERNEL)
        self.needrestart = KeyedToolRunner()

    def unstaged(self) -> Unstaged:
        return linux_kind_unstaged[Apt, ScriptedOwn, KeyedToolRunner, KeyedToolRunner](
            Optional[Apt](), own(), reboot_check_over(self.root, self.uname, self.needrestart)
        )

    def staged(self, effects: Effects, var error: Optional[KindError]) -> Staged:
        return Staged(
            Optional[Apt](),
            own(),
            reboot_check_over(self.root, self.uname, self.needrestart),
            _Stage(effects, error^),
        )

    def reboot(self) -> RebootKind[KeyedToolRunner, KeyedToolRunner]:
        return RebootKind[KeyedToolRunner, KeyedToolRunner](reboot_check_over(self.root, self.uname, self.needrestart))

    # Calls any of the two scripted programs got.
    def calls(self) -> Int:
        return len(self.uname.calls()) + len(self.needrestart.calls())


def _prepare_failure[K: MaintenanceKind](kind: K, run: MaintainParams) raises -> KindError:
    try:
        kind.prepare(run)
    except e:
        return e.copy()
    raise Error("the prepare succeeded, a failure was expected")


def _verify_failure[K: MaintenanceKind](kind: K, run: MaintainParams) raises -> KindError:
    try:
        kind.verify(run)
    except e:
        return e.copy()
    raise Error("the verify succeeded, a failure was expected")


def test_an_unstaged_linux_kind_is_unsupported_in_prepare() raises:
    var rig = Rig("kinds-unsupported-unstaged")
    assert_equal(_prepare_failure(rig.unstaged(), params(kinds_linux())), KindError.unsupported(Kind.linux()))
    assert_equal(rig.calls(), 0)


def test_a_staged_linux_kind_prepares_through_its_stage() raises:
    var rig = Rig("kinds-unsupported-staged")
    var effects = Effects()
    var run = params(kinds_linux())
    rig.staged(effects, Optional[KindError]()).prepare(run)
    var staged: List[String] = ["stage run-7"]
    assert_equal(effects.taken(), staged)
    var deferred = KindError.deferred("not_enough_space", "the stage needs more room")
    assert_equal(_prepare_failure(rig.staged(effects, Optional[KindError](deferred.copy())), run), deferred)
    var failed = KindError.failed("stage_failed", "the stage could not run")
    assert_equal(_prepare_failure(rig.staged(effects, Optional[KindError](failed.copy())), run), failed)
    assert_equal(rig.calls(), 0)


def test_verify_of_both_kinds_is_unsupported() raises:
    var rig = Rig("kinds-unsupported-verify")
    var run = params(kinds_linux())
    assert_equal(_verify_failure(rig.unstaged(), run), KindError.unsupported(Kind.linux()))
    assert_equal(_verify_failure(rig.reboot(), run), KindError.unsupported(Kind.reboot()))
    assert_equal(rig.calls(), 0)


def test_the_reboot_kind_prepares_and_asks_for_a_reboot_without_a_program() raises:
    var rig = Rig("kinds-unsupported-reboot")
    var run = params(kinds_linux())
    var kind = rig.reboot()
    kind.prepare(run)
    assert_equal(kind.cutover(run), Cutover.reboot_needed())
    assert_equal(rig.calls(), 0)


def test_neither_kind_has_a_restart_of_its_own() raises:
    var rig = Rig("kinds-unsupported-restart")
    var run = params(kinds_linux())
    assert_true(not rig.unstaged().restart(run))
    assert_true(not rig.reboot().restart(run))


def test_after_the_reboot_both_kinds_say_the_kernel_the_host_runs() raises:
    var rig = Rig("kinds-unsupported-after")
    var run = params(kinds_linux())
    assert_equal(rig.unstaged().after_reboot(run), OLD_KERNEL)
    assert_equal(rig.reboot().after_reboot(run), OLD_KERNEL)


def test_at_host_kinds_are_built() raises:
    var linux = linux_kind_at_host(LOCK_WAIT, own(), NoStage())
    assert_true(linux.check.host.root == HostRoot.host())
    assert_true(linux.check.need.root == HostRoot.host())
    var widest = linux_kind_at_host(UInt64.MAX, own(), NoStage())
    assert_true(widest.check.host.root == HostRoot.host())
    var reboot = reboot_kind_at_host()
    assert_true(reboot.check.host.root == HostRoot.host())
    assert_true(reboot.check.need.root == HostRoot.host())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
