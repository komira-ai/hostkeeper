# =============================================================================
# testing_builtin.mojo -- the rig and the doubles of the tests of the daemon's built-in steps (test_builtin_a.mojo and
# test_builtin_b.mojo).
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/src/builtin_tests.rs: `entry` (an apt entry whose units are `run`, with the
# health URL), `Rig` (here `BuiltinRig`: the scratch directory, the packages directory, the recording unit control, the clock
# and the observer's fakes, and the `BuiltinPorts` over them), `secs`, `stop`/`start` (as the text of a unit call), `Mute` (a
# service manager whose units start and which never says whether one is active) and `Scripted` (a service manager whose
# `is-active` answers come from a script per unit).
#
# Deviations from the Rust:
#   * A call of the service manager is the text `stop <unit>`, `start <unit>`, `ask <unit>` (an `is-active`) or `reload`, as
#     `BuiltinRig.calls` lists them; a list of them is compared as `text`, the texts joined with ` | `.
#   * `line` is not parsed: the last line of an exit is the compact JSON `exit_line` writes, keys in byte order, and a test
#     compares that text, or asks whether it holds a field.
#   * The entry is built from the TOML text of a manifest (`testing_versions.entry_of`), as the other tests of the package do.
#   * `Mute.is_active` and a `Scripted` are handles (their copies share what they hold); `fail_start_number` is given to
#     `Scripted.new()` where the Rust sets the field after it.
#   * `MutePorts` is the one `DaemonPorts` whose units are `Mute`: `verify` is generic over the bundle, and the bundle fixes the
#     type of its units. Every other port is the rig's.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config import HostkeeperVersion
from hostkeeper_hook import Params, Step
from hostkeeper_install.announce import Announcement
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.fakes import Event, FakeUnitControl, FaultFs, UnitCall
from hostkeeper_placed.unit_control import UnitControl, UnitControlError
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.launcher import Bound, StepExit, builtin_exit
from hostkeeper_steps.order import Bounds, UpdateOrder

from hostkeeper_daemon.builtin import BuiltinPorts, builtin
from hostkeeper_daemon.ports import DaemonPorts, Placement
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher import NoHook, ScriptedLauncher
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_prune import TestLockPoint, TestPrune
from hostkeeper_daemon.testing_rig import PlainRig
from hostkeeper_daemon.testing_versions import entry_of

comptime URL = "http://127.0.0.1:8080/healthz"
"""The health URL of the entries that have one."""


def own() -> HostkeeperVersion:
    """The version of the daemon the built-in steps run in: 0.1.70."""
    return HostkeeperVersion(UInt64(0), UInt64(1), UInt64(70))


def entry(run: List[String], url: Optional[String], min_hostkeeper: String = "0.1.0") raises -> Target:
    """An apt entry whose units are `run`, with the health URL `url`, whose hook names no command: every step has a bound of 60
    seconds and the verify deadline is 300."""
    var body = 'min_hostkeeper = "' + min_hostkeeper + '"\n\n'
    body += "[hook]\nverify_deadline_secs = 300\n\n"
    body += "[hook.timeout_secs]\nprepare = 60\ncutover = 60\nverify = 60\nrollback = 60\ncleanup = 60\n\n"
    body += "[units]\nrun = ["
    for i in range(len(run)):
        if i > 0:
            body += ", "
        body += '"' + run[i] + '"'
    body += "]\n"
    if url:
        body += '\n[health]\nurl = "' + url.value() + '"\n'
    return entry_of("web", "1.0.0", body).entry.copy()


def units(*names: String) -> List[String]:
    """The given unit names as one list."""
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def bools(*items: Bool) -> List[Bool]:
    """The given answers as one list."""
    var out = List[Bool]()
    for item in items:
        out.append(item)
    return out^


def text(items: List[String]) -> String:
    """`items` joined with ` | `: how a list of calls or requests is compared."""
    return " | ".join(items)


def prefix(items: List[String], n: Int) -> List[String]:
    """The first `n` of `items` (all of them when there are fewer)."""
    var out = List[String]()
    for i in range(min(n, len(items))):
        out.append(items[i].copy())
    return out^


def secs(n: UInt64) raises -> Bound:
    """A bound of `n` seconds (above 0)."""
    return Bound.seconds(n)


def code(exit: StepExit) -> Int:
    """The exit code of `exit`; -1 when it has none."""
    if exit.code:
        return exit.code.value()
    return -1


def last_line(exit: StepExit) -> String:
    """The last line of `exit`; an empty text when it has none."""
    if exit.last_line:
        return exit.last_line.value().copy()
    return String()


def is_noop(exit: StepExit) -> Bool:
    """Whether `exit` is `BUILTIN_EXIT`: exit 0, no last line, no standard error."""
    return exit == builtin_exit()


struct Mute(UnitControl, Copyable, Movable):
    """A service manager whose units start, and which never says whether one is active."""

    def __init__(out self):
        pass

    def daemon_reload(self) raises UnitControlError:
        pass

    def stop_unit(self, unit: String) raises UnitControlError:
        pass

    def start_unit(self, unit: String) raises UnitControlError:
        pass

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        raise UnitControlError("is-active " + unit, "no answer")


struct MutePorts(DaemonPorts, Copyable, Movable):
    """The ports of a rig whose service manager is `Mute`: the rig's launcher, clock, files and the rest, the units mute."""

    comptime Launcher = ScriptedLauncher[NoHook]
    comptime Clock = TestClock
    comptime Files = FaultFs
    comptime Units = Mute
    comptime Fetch = FakePackages
    comptime Pruner = TestPrune
    comptime Point = TestLockPoint
    comptime Manager = FakeServiceManager
    comptime Process = FakeProcessProbe
    comptime Health = FakeHealthClient
    comptime Expected = FakeExpectedExe

    var inner: TestPorts[NoHook]

    def __init__(out self, var inner: TestPorts[NoHook]):
        self.inner = inner^

    def launcher_port(self) -> Self.Launcher:
        return self.inner.launcher_port()

    def clock_port(self) -> Self.Clock:
        return self.inner.clock_port()

    def placement_port(self) -> Placement[Self.Files]:
        return self.inner.placement_port()

    def units_port(self) -> Self.Units:
        return Mute()

    def packages_port(self) -> Self.Fetch:
        return self.inner.packages_port()

    def prune_port(self) -> Self.Pruner:
        return self.inner.prune_port()

    def lock_point_port(self) -> Self.Point:
        return self.inner.lock_point_port()

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        return self.inner.observer_port()

    def deadman_port(self) -> Optional[UInt64]:
        return self.inner.deadman_port()

    def announcement_port(self) -> Announcement:
        return self.inner.announcement_port()

    def repository_port(self) -> RepositoryPorts:
        return self.inner.repository_port()


struct _ScriptState(Movable):
    var lock: SpinMutex
    var names: List[String]
    """The units that have a script."""
    var answers: List[List[Bool]]
    """The script of each unit of `names`, kept reversed: the next answer is the last."""
    var starts: List[String]
    var fail_start_number: Int
    """The start numbered so (from 1, over all units) fails; 0 for none."""

    def __init__(out self, fail_start_number: Int):
        self.lock = SpinMutex()
        self.names = List[String]()
        self.answers = List[List[Bool]]()
        self.starts = List[String]()
        self.fail_start_number = fail_start_number


struct Scripted(UnitControl, Copyable, Movable):
    """A service manager whose `is-active` answers come from a script per unit: each ask takes the next answer of the unit's
    script, and once the script is spent the unit gives its last answer again. A unit with no script is active. Every start is
    recorded; the start numbered `fail_start_number` (from 1, counted over all units) fails. A handle: copies share the script."""

    var state: ArcPointer[_ScriptState]

    def __init__(out self, fail_start_number: Int):
        self.state = ArcPointer[_ScriptState](_ScriptState(fail_start_number))

    @staticmethod
    def new() -> Self:
        """No script, no failing start."""
        return Self(0)

    def script(self, unit: String, answers: List[Bool]):
        """The unit `unit` answers `answers`, in order."""
        var reversed = List[Bool]()
        for i in range(len(answers)):
            reversed.append(answers[len(answers) - 1 - i])
        self.state[].lock.lock()
        self.state[].names.append(unit.copy())
        self.state[].answers.append(reversed^)
        self.state[].lock.unlock()

    def starts(self) -> List[String]:
        """The units started, in order."""
        self.state[].lock.lock()
        var out = self.state[].starts.copy()
        self.state[].lock.unlock()
        return out^

    def daemon_reload(self) raises UnitControlError:
        pass

    def stop_unit(self, unit: String) raises UnitControlError:
        pass

    def start_unit(self, unit: String) raises UnitControlError:
        self.state[].lock.lock()
        self.state[].starts.append(unit.copy())
        var number = len(self.state[].starts)
        var fails = self.state[].fail_start_number == number
        self.state[].lock.unlock()
        if fails:
            raise UnitControlError("start " + unit, "the manager refuses")

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        var answer = True
        self.state[].lock.lock()
        for i in range(len(self.state[].names)):
            if self.state[].names[i] == unit:
                # The script is kept reversed: the next answer is the last; the final one stays.
                if len(self.state[].answers[i]) > 1:
                    answer = self.state[].answers[i].pop()
                elif len(self.state[].answers[i]) == 1:
                    answer = self.state[].answers[i][0]
                break
        self.state[].lock.unlock()
        return answer


struct _GoesState(Movable):
    var lock: SpinMutex
    var asks: Int
    var starts: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.asks = 0
        self.starts = List[String]()


struct Goes(UnitControl, Copyable, Movable):
    """A service manager whose first `is-active` is `true` and every later one has no answer; every start is recorded. A handle."""

    var state: ArcPointer[_GoesState]

    def __init__(out self):
        self.state = ArcPointer[_GoesState](_GoesState())

    def starts(self) -> List[String]:
        """The units started, in order."""
        self.state[].lock.lock()
        var out = self.state[].starts.copy()
        self.state[].lock.unlock()
        return out^

    def daemon_reload(self) raises UnitControlError:
        pass

    def stop_unit(self, unit: String) raises UnitControlError:
        pass

    def start_unit(self, unit: String) raises UnitControlError:
        self.state[].lock.lock()
        self.state[].starts.append(unit.copy())
        self.state[].lock.unlock()

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        self.state[].lock.lock()
        var seen = self.state[].asks
        self.state[].asks += 1
        self.state[].lock.unlock()
        if seen == 0:
            return True
        raise UnitControlError("is-active " + unit, "no answer")


struct BuiltinRig(Movable):
    """The host the built-in steps run on: a scratch directory holding the packages directory, the recording service manager, a
    clock that starts at second 1000 and moves by what it is slept on, and the observer's fakes."""

    var rig: PlainRig
    var ports: BuiltinPorts[TestPorts[NoHook]]

    def __init__(out self, var rig: PlainRig, var ports: BuiltinPorts[TestPorts[NoHook]]):
        self.rig = rig^
        self.ports = ports^

    @staticmethod
    def new(name: String) raises -> Self:
        """A rig in the scratch directory `name`."""
        var rig = PlainRig.new(name, NoHook())
        var ports = BuiltinPorts[TestPorts[NoHook]](
            rig.units.copy(),
            rig.clock.copy(),
            rig.observer.copy(),
            rig.packages_dir.copy(),
            join(rig.dir.path, "bin"),
            own(),
        )
        return Self(rig^, ports^)

    def keep(self) raises:
        """Uses the rig last: Mojo drops a value after its last use, and the scratch directory goes with it."""
        _ = self.rig.dir.path.byte_length()

    def add(self, version: String, entry: Target) raises -> String:
        """The version `version` of web, holding `entry` as `target.json`: its directory."""
        return self.rig.store.add_entry("web", version, entry, False)

    def current(self, version: String) raises:
        """`current` of web names `version`."""
        self.rig.store.link("web", "current", version)

    def order(self, previous: Optional[Target], target: Target) raises -> UpdateOrder:
        """The update of web to 2.0.0 from 1.0.0 (a first install when `previous` is none), both holding the entries given."""
        var staged = Staged.seal(self.add("2.0.0", target))
        var before = Optional[Staged]()
        var before_version = Optional[String]()
        if previous:
            before = Optional[Staged](Staged.seal(self.add("1.0.0", previous.value())))
            before_version = Optional[String]("1.0.0")
        return UpdateOrder(
            "web",
            "2.0.0",
            before_version^,
            String("ab") * 32,
            staged^,
            before^,
            "bin/hook",
            List[String](),
            None,
            Bounds(60, 60, 60, 60, 60, 300, UInt64.MAX, 3, 60),
            Params(),
            None,
            None,
            True,
        )

    def step(self, step: Step, order: UpdateOrder, bound: Bound) -> StepExit:
        """One built-in step of `order`."""
        return builtin(self.ports.copy()).run(step, order, bound)

    def calls(self) -> List[String]:
        """The calls the service manager got, in order, each as `stop <unit>`, `start <unit>`, `ask <unit>` or `reload`."""
        var out = List[String]()
        var events = self.rig.placed_log.log().events()
        for i in range(len(events)):
            ref event = events[i]
            if event.kind != Event.UNIT:
                continue
            if event.call.kind == UnitCall.STOP:
                out.append("stop " + event.call.unit)
            elif event.call.kind == UnitCall.START:
                out.append("start " + event.call.unit)
            elif event.call.kind == UnitCall.IS_ACTIVE:
                out.append("ask " + event.call.unit)
            else:
                out.append("reload")
        return out^

    def asks_of(self, unit: String) -> Int:
        """How often the service manager was asked whether `unit` is active."""
        var wanted = "ask " + unit
        var count = 0
        var all = self.calls()
        for i in range(len(all)):
            if all[i] == wanted:
                count += 1
        return count
