# =============================================================================
# test_apt_switch.mojo -- the daemon's switch for an `apt` service when the work after the installer's `activate` fails, when the
# host's files fail, and when two services name one package (packages-repositories.md section 4.5; design sections 5.4 and 5.5).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/apt_switch.rs, all nine of its tests:
# a_first_install_whose_prepare_fails_ends_with_the_prepares_reason_when_its_unit_is_not_loaded,
# a_first_install_whose_stop_really_fails_is_still_interrupted_link_failed,
# a_first_install_whose_unit_does_not_start_is_rolled_back_with_current_removed,
# a_rollback_that_cannot_stop_the_unit_is_interrupted_and_purges_nothing,
# an_activate_whose_record_cannot_be_read_once_is_tried_again,
# a_stage_whose_record_cannot_be_read_is_failed_environment_io_error,
# a_package_another_service_holds_is_a_conflict,
# the_hook_rollback_of_a_first_install_runs_before_the_package_is_purged and
# a_failing_hook_rollback_of_a_first_install_halts_and_purges_nothing.
# Not ported: none.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * The Rust `daemon_whose_stop_exits` gives the daemon a `Systemctl` over a `StopExits` launcher through `Ports { units, .. }`.
#     `TestPorts` has the fake service manager for its units, so this file holds `StopPorts`, the same bundle with
#     `Systemctl[StopExits]` (the production `Systemctl`, which reads exit 5 of a stop as a unit that is not loaded) as its units.
#   * The Rust `Tap::before` launcher that looks at the host before each `rollback` is `_WatchHook`, a hook of the rig's scripted
#     launcher: its `on_step` notes what the fake of apt holds when a `rollback` is about to run, and answers nothing (the script
#     answers); the tool runs go to the rig's `AptHook`.
#   * Rust `host.edit(|state| state.faults.script_fails_for = ...)` is `set_script_fails_for`.
#   * The Rust `seen::{install_of, install_hooked, failed, ...}` are private functions here, over `testing_orders.with_entry` and
#     `testing_apt.apt_entry`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_install.announce import Announcement
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.fakes import FaultFs
from hostkeeper_placed.unit_control import CommandLauncher, LaunchError, Systemctl
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Manifest
from hostkeeper_steps._sys import join, lstat, readlink
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import StepCall, StepExit, ToolCall
from sync import SpinMutex

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts, Placement
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.testing_apt import (
    APT_SERVICE,
    HOOK_PROGRAM,
    UNIT,
    AptRig,
    StdApt,
    TestDaemon,
    apt_entry,
    held,
    hooked_entry,
    hooked_package,
    linked,
    package,
    recorded,
)
from hostkeeper_daemon.testing_assert import alerting, lines, succeeded
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher import AptHook, LauncherHook, ScriptedLauncher, StepReply, ToolAnswer
from hostkeeper_daemon.testing_orders import install_order, own_version, with_entry
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_prune import TestLockPoint, TestPrune

comptime SERVICE = APT_SERVICE

# The last line of a `prepare` that failed on the host's state.
comptime STATE_INVALID = '{"class":"environment","reason":"state_invalid"}'


def _install_of(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to install `version` from `package_version`, pinned to `pin`."""
    return with_entry(install_order(SERVICE, version, pin, order_try), apt_entry(package_version, pin))


def _install_hooked(
    version: String, package_version: String, pin: String, order_try: UInt64, command: List[String]
) -> Order:
    """`_install_of` whose manifest names `command` as its hook."""
    return with_entry(install_order(SERVICE, version, pin, order_try), hooked_entry(package_version, pin, command))


def _failed(class_: Class, reason: String) -> Reply:
    """A reply that ran to `Failed` before the commit point, blamed on `class_`, with `reason`."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason), False)


def _hook_command() -> List[String]:
    """The hook command of the hooked package: its program at its fixed path, and `update-hook`."""
    var out = List[String]()
    out.append("/" + String(HOOK_PROGRAM))
    out.append(String("update-hook"))
    return out^


def _is_held(host: AptHost, version: String) -> Bool:
    """Whether the fake has the package installed and held at `version`."""
    var found = host.installed(SERVICE)
    return Bool(found) and found.value() == held(version).value()


def _count_lines(log: Notes, needles: List[String]) -> Int:
    """How many lines of `log` hold every one of `needles`."""
    var count = 0
    for line in lines(log):
        var every = True
        for needle in needles:
            if needle not in line:
                every = False
        if every:
            count += 1
    return count


def _purges(host: AptHost) -> Int:
    """How many `dpkg --purge` runs the fake host has seen."""
    return len(host.calls_of("dpkg --purge"))


# ---- a daemon whose reads of the host's files fail ------------------------------------------------------------------------


def _daemon_failing_read(apt: StdApt, n: UInt64) raises -> Tuple[TestDaemon, Notes]:
    """A daemon on the rig whose reads of the host's files fail at the `n`-th, once, and its log."""
    var fs = FaultFs.new(apt.rig.dir.path, apt.rig.placed_log.log()).failing_read(n, False)
    var ports = apt.ports()
    ports.fs = fs^
    return alerting(apt.rig.daemon_with(ports^))


# ---- a daemon whose `systemctl stop` exits with a code ------------------------------------------------------------------


struct StopExits(CommandLauncher, Copyable, Movable):
    """A `systemctl` whose every `stop` exits `stop_exit` and every other command exits 0; it keeps each argument vector."""

    var stop_exit: Int
    var _runs: ArcPointer[List[String]]

    def __init__(out self, stop_exit: Int):
        self.stop_exit = stop_exit
        self._runs = ArcPointer[List[String]](List[String]())

    def runs(self) -> List[String]:
        """Every command run so far, its words joined by one space."""
        return self._runs[].copy()

    def run(self, argv: List[String]) raises LaunchError:
        self._runs[].append(" ".join(argv))
        if len(argv) > 1 and argv[1] == "stop":
            raise LaunchError.exit(self.stop_exit)


struct StopPorts(DaemonPorts, Copyable, Movable):
    """The ports of `TestPorts[AptHook]` whose service manager is `Systemctl` over a `StopExits`."""

    comptime Launcher = ScriptedLauncher[AptHook]
    comptime Clock = TestClock
    comptime Files = FaultFs
    comptime Units = Systemctl[StopExits]
    comptime Fetch = FakePackages
    comptime Pruner = TestPrune
    comptime Point = TestLockPoint
    comptime Manager = FakeServiceManager
    comptime Process = FakeProcessProbe
    comptime Health = FakeHealthClient
    comptime Expected = FakeExpectedExe

    var base: TestPorts[AptHook]
    var units: Systemctl[StopExits]

    def __init__(out self, var base: TestPorts[AptHook], var units: Systemctl[StopExits]):
        self.base = base^
        self.units = units^

    def launcher_port(self) -> Self.Launcher:
        return self.base.launcher_port()

    def clock_port(self) -> Self.Clock:
        return self.base.clock_port()

    def placement_port(self) -> Placement[Self.Files]:
        return self.base.placement_port()

    def units_port(self) -> Self.Units:
        return self.units.copy()

    def packages_port(self) -> Self.Fetch:
        return self.base.packages_port()

    def prune_port(self) -> Self.Pruner:
        return self.base.prune_port()

    def lock_point_port(self) -> Self.Point:
        return self.base.lock_point_port()

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        return self.base.observer_port()

    def deadman_port(self) -> Optional[UInt64]:
        return self.base.deadman_port()

    def announcement_port(self) -> Announcement:
        return self.base.announcement_port()

    def repository_port(self) -> RepositoryPorts:
        return self.base.repository_port()


def _daemon_whose_stop_exits(
    apt: StdApt, stop_exit: Int
) raises -> Tuple[Daemon[StopPorts], Notes, StopExits]:
    """A daemon on the rig whose unit control is `systemctl` over a `StopExits`, with its log, and the launcher that records the
    commands `systemctl` was asked to run."""
    var launcher = StopExits(stop_exit)
    var ports = StopPorts(apt.ports(), Systemctl[StopExits](launcher.copy()))
    var daemon = Daemon[StopPorts](apt.rig.daemon_config(), apt.rig.dirs(), ports^, own_version())
    var pair = alerting(daemon^)
    return Tuple[Daemon[StopPorts], Notes, StopExits](pair[0].copy(), pair[1].copy(), launcher^)


# ---- a rig whose launcher looks at the host before each `rollback` -------------------------------------------------------------


struct _Seen(Movable):
    var lock: SpinMutex
    var host: Optional[AptHost]
    var seen: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.host = Optional[AptHost]()
        self.seen = List[String]()


struct _WatchHook(LauncherHook, Copyable, Movable):
    """Writes, at each run of `rollback`, whether the package is still installed and how many purges the host has seen. The tool
    runs go to the rig's `AptHook`. A handle: its copies share what it keeps."""

    var state: ArcPointer[_Seen]
    var apt: AptHook

    def __init__(out self, apt: AptHook):
        self.state = ArcPointer[_Seen](_Seen())
        self.apt = apt.copy()

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        return self.apt.on_tool(argv, ctx)

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        return self.apt.on_additive(service, step)

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        if call.invocation.step == Step.ROLLBACK:
            self.state[].lock.lock()
            var host = self.state[].host.copy()
            if host:
                var word = "installed" if Bool(host.value().installed(SERVICE)) else "nothing"
                self.state[].seen.append(
                    "rollback saw " + word + " and " + String(_purges(host.value())) + " purges"
                )
            self.state[].lock.unlock()
        return Optional[StepExit]()

    def seen(self) -> List[String]:
        """What each `rollback` saw, in order."""
        self.state[].lock.lock()
        var out = self.state[].seen.copy()
        self.state[].lock.unlock()
        return out^


def _watching_rollback(name: String) raises -> Tuple[AptRig[_WatchHook], _WatchHook]:
    """An apt rig whose launcher notes what the host holds before each `rollback`, and the hook that notes it."""
    var apt_hook = AptHook.new()
    var watch = _WatchHook(apt_hook)
    var rig = AptRig[_WatchHook].with_hook(name, watch.copy(), apt_hook)
    watch.state[].lock.lock()
    watch.state[].host = Optional[AptHost](rig.host.copy())
    watch.state[].lock.unlock()
    return Tuple[AptRig[_WatchHook], _WatchHook](rig^, watch^)


def _current_of(packages_dir: String) -> Optional[String]:
    """The version `current` of the service names; none when there is no such link."""
    try:
        return Optional[String](readlink(join(join(packages_dir, SERVICE), "current")))
    except:
        return Optional[String]()


# Proves the rollback of a first install whose `prepare` failed, so that its package was never installed and the service manager
# has not loaded its run unit (`systemctl stop` exits 5), is no failure of the switch: the order ends `Failed` before the commit
# with the class and the reason `prepare` gave (`environment`, `state_invalid`, which the coordinator tries again), not interrupted
# with `link_failed`; the switch is tried once, nothing is installed and no record is left.
#
# Catches: a first install whose rollback fails `link_failed` after five tries of the switch because its run unit does not exist
# yet.
def test_a_first_install_whose_prepare_fails_ends_with_the_prepares_reason_when_its_unit_is_not_loaded() raises:
    var apt = StdApt.new("apt-first-install-prepare-fails")
    var made = _daemon_whose_stop_exits(apt, 5)
    var daemon = made[0].copy()
    var log = made[1].copy()
    var launcher = made[2].copy()
    apt.rig.launcher.replies(SERVICE, Step.PREPARE, StepReply(1, STATE_INVALID))
    var one = apt.publish(hooked_package("1.0.0-1"))
    assert_equal(
        daemon.order(_install_hooked("1.0.0", "1.0.0-1", one, 1, _hook_command())),
        _failed(Class.ENVIRONMENT, "state_invalid"),
    )
    var needles = List[String]()
    needles.append("alert=switch_retried")
    assert_equal(_count_lines(log, needles), 0)
    var want = List[String]()
    want.append("systemctl stop -- " + String(UNIT))
    assert_equal(launcher.runs(), want)
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_equal(linked(apt, "current"), Optional[String]())
    assert_true(not Bool(recorded(daemon)))


# Proves a `systemctl stop` that fails in another way (exit 1) still fails the switch of that same first install: tried five times,
# then the order is interrupted with `link_failed`.
#
# Catches: every failure of a stop read as a unit that is not loaded.
def test_a_first_install_whose_stop_really_fails_is_still_interrupted_link_failed() raises:
    var apt = StdApt.new("apt-first-install-stop-fails")
    var made = _daemon_whose_stop_exits(apt, 1)
    var daemon = made[0].copy()
    var log = made[1].copy()
    var launcher = made[2].copy()
    apt.rig.launcher.replies(SERVICE, Step.PREPARE, StepReply(1, STATE_INVALID))
    var one = apt.publish(hooked_package("1.0.0-1"))
    var reply = daemon.order(_install_hooked("1.0.0", "1.0.0-1", one, 1, _hook_command()))
    assert_true(reply.kind == Reply.INTERRUPTED, "not interrupted: " + String(reply))
    assert_true(reply.cause == Refusal.LINK_FAILED, String(reply))
    var needles = List[String]()
    needles.append("alert=switch_retried")
    needles.append("exit status 1")
    assert_equal(_count_lines(log, needles), 4)
    var want = List[String]()
    for _ in range(5):
        want.append("systemctl stop -- " + String(UNIT))
    assert_equal(launcher.runs(), want)
    _ = apt^


# Proves a first install whose unit does not start after the package was activated is rolled back whole: the verdict is `Failed`,
# `release`, `unit_inactive`; the package is purged and unheld, `current` (which the activation had switched to the version) is
# removed, and `placed.json` holds no record.
#
# Catches: a rolled-back first install that leaves `current` naming a version whose package is gone.
def test_a_first_install_whose_unit_does_not_start_is_rolled_back_with_current_removed() raises:
    var apt = StdApt.new("apt-first-install-unit-down")
    apt.rig.units.fail_start(String(UNIT))
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), _failed(Class.RELEASE, "unit_inactive"))
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_equal(linked(apt, "current"), Optional[String]())
    assert_true(not Bool(recorded(daemon)))
    assert_true(_purges(apt.host) > 0)


# Proves a rollback of a first install that cannot stop the service's unit is not a verdict: the switch is tried five times (four
# lines `switch_retried` in the log) and the order is interrupted with `link_failed`, the step still pending; the package is not
# purged, and the record stays, so that the order sent again does the rollback.
#
# Catches: a rollback that purges a package whose unit still runs, or that ends the order with a verdict when the rollback did not
# happen.
def test_a_rollback_that_cannot_stop_the_unit_is_interrupted_and_purges_nothing() raises:
    var apt = StdApt.new("apt-rollback-stop-fails")
    apt.rig.units.fail_stop(String(UNIT))
    var pair = alerting(apt.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var one = apt.publish(package("1.0.0-1"))
    apt.host.set_script_fails_for("1.0.0-1")
    var reply = daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1))
    assert_true(reply.kind == Reply.INTERRUPTED, "not interrupted: " + String(reply))
    assert_true(reply.cause == Refusal.LINK_FAILED, String(reply))
    var needles = List[String]()
    needles.append("alert=switch_retried")
    needles.append("the switch Back")
    assert_equal(_count_lines(log, needles), 4)
    assert_equal(_purges(apt.host), 0)
    assert_true(Bool(recorded(daemon)))
    _ = apt^


# Proves a failure of the host's files in the switch is tried again, not a verdict of the package: when the read of `placed.json`
# that the installer's `activate` makes fails once, the switch is tried again after the daemon's wait, logs `switch_retried`, and
# the install ends `Succeeded` with the package installed and held.
#
# Catches: an `io_error` of the record that fails an install the second try would complete.
def test_an_activate_whose_record_cannot_be_read_once_is_tried_again() raises:
    var apt = StdApt.new("apt-activate-io-retry")
    # The reads of placed.json in an order: 1 the order's own, 2 the stage's, 3 the activation's.
    var pair = _daemon_failing_read(apt, 3)
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    var needles = List[String]()
    needles.append("alert=switch_retried")
    assert_equal(_count_lines(log, needles), 1)
    assert_true(_is_held(apt.host, "1.0.0-1"))
    assert_equal(linked(apt, "current"), Optional[String]("1.0.0"))


# Proves a stage whose read of the record fails is the order's verdict, not a refusal: `Failed` before the commit, `environment`,
# `io_error`, and nothing is installed or staged.
#
# Catches: a host-file failure of the stage reported with the class of the release.
def test_a_stage_whose_record_cannot_be_read_is_failed_environment_io_error() raises:
    var apt = StdApt.new("apt-stage-io")
    var pair = _daemon_failing_read(apt, 2)
    var daemon = pair[0].copy()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), _failed(Class.ENVIRONMENT, "io_error"))
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_true(not Bool(recorded(daemon)))
    assert_true(not Bool(lstat(apt.version_dir("1.0.0"))))


# Proves one package is one service's: a second service whose entry names the package that `web` holds ends `Failed`, `release`,
# `package_conflict` at the stage, and the first service is untouched.
#
# Catches: two services whose purge and hold apply to the same package.
def test_a_package_another_service_holds_is_a_conflict() raises:
    var apt = StdApt.new("apt-package-conflict")
    var daemon = apt.daemon()
    var one = apt.publish(package("1.0.0-1"))
    assert_equal(daemon.order(_install_of("1.0.0", "1.0.0-1", one, 1)), succeeded())
    var second = apt_entry("1.0.0-1", one)
    var made = second.manifest.take()
    var run = List[String]()
    run.append("api.service")
    made.run = run^
    second.manifest = Optional[Manifest](made^)
    var order = with_entry(install_order("api", "1.0.0", one, 1), second)
    assert_equal(daemon.order(order), _failed(Class.RELEASE, "package_conflict"))
    assert_true(_is_held(apt.host, "1.0.0-1"))


# Proves the hook's `rollback` of a failed first install runs before the package is removed: when `verify` fails, the hook's
# `rollback` still finds the package installed and nothing purged, and only after it has ended is the package purged, unheld and
# `current` removed, with the order ending `Failed` as it did before.
#
# Catches: a first install whose package is purged before the hook's `rollback` runs, so that the hook cannot stop or inspect the
# units the package installed.
def test_the_hook_rollback_of_a_first_install_runs_before_the_package_is_purged() raises:
    var watching = _watching_rollback("apt-rollback-before-purge")
    var apt = watching[0].copy()
    var watch = watching[1].copy()
    var daemon = apt.daemon()
    apt.rig.launcher.replies(SERVICE, Step.VERIFY, StepReply(1, '{"reason":"not_ready"}'))
    var one = apt.publish(hooked_package("1.0.0-1"))
    var reply = daemon.order(_install_hooked("1.0.0", "1.0.0-1", one, 1, _hook_command()))
    assert_true(reply.kind == Reply.FINISHED, "not finished: " + String(reply))
    assert_true(reply.verdict.kind == VerdictKind.FAILED, String(reply.verdict))
    var want = List[String]()
    want.append("rollback saw installed and 0 purges")
    assert_equal(watch.seen(), want)
    assert_equal(_purges(apt.host), 1)
    assert_true(not Bool(apt.host.installed(SERVICE)))
    assert_equal(_current_of(apt.rig.packages_dir), Optional[String]())
    assert_true(not Bool(recorded(daemon)))


# Proves a hook `rollback` of a first install that fails ends as the runner's failure path always did, a halt, and that the package
# is then left as it is: installed, nothing purged, for whoever looks at the halt.
#
# Catches: a package purged out from under a hook whose `rollback` failed.
def test_a_failing_hook_rollback_of_a_first_install_halts_and_purges_nothing() raises:
    var watching = _watching_rollback("apt-rollback-hook-fails")
    var apt = watching[0].copy()
    var watch = watching[1].copy()
    var daemon = apt.daemon()
    apt.rig.launcher.replies(SERVICE, Step.VERIFY, StepReply(1, '{"reason":"not_ready"}'))
    apt.rig.launcher.replies(SERVICE, Step.ROLLBACK, StepReply(1, '{"reason":"unit_failed"}'))
    var one = apt.publish(hooked_package("1.0.0-1"))
    var reply = daemon.order(_install_hooked("1.0.0", "1.0.0-1", one, 1, _hook_command()))
    assert_true(reply.kind == Reply.FINISHED, "not finished: " + String(reply))
    assert_equal(reply.verdict, Verdict.halt())
    var want = List[String]()
    want.append("rollback saw installed and 0 purges")
    assert_equal(watch.seen(), want)
    assert_equal(_purges(apt.host), 0)
    assert_true(Bool(apt.host.installed(SERVICE)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
