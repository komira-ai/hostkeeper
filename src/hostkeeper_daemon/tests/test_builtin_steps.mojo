# =============================================================================
# test_builtin_steps.mojo -- the built-in steps of hostkeeper's own package (docs/design/two-programs.md, section 4.4): the step
# runner, given an order whose steps are built in, writes the record a hook command that exits 0 and prints nothing gives when it
# is run for each step, byte for byte, and runs nothing.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/builtin_steps.rs, its one test:
# `the_builtin_steps_write_the_record_the_no_op_command_writes`. The launcher of the no-op command and the launcher that runs
# nothing are the two launchers of the Rust test (`_NoOpCommand`, `_Nothing`); the clock that does not move is `_Frozen`; the files of
# the state directory are compared as `testing_assert.snapshot` gives them (the sorted relative path of each file with its text),
# which are the bytes of the record, the params file and anything else the run leaves.
#
# The runner is the step runner of hostkeeper_steps over `NoSwitch` and `NoBuiltin`: its built-in port answers the exit of a hook
# that exits 0 and prints nothing (`builtin_exit`), which is what this test holds the record of. The built-in steps of the daemon's
# own package (`builtin.BuiltinSteps`, the units and the health of a repository package) are the tests of test_builtin_a.mojo.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from sync import SpinMutex

from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_hook import Params, Step, Verdict

from hostkeeper_steps._sys import chmod, join, mkdir, mkdir_p, real_path, remove_tree, write_private
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_additive,
    no_tool,
)
from hostkeeper_steps.order import Bounds, UpdateOrder
from hostkeeper_steps.record import RECORD_FILE, Finished
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch


struct _Runs(Movable):
    """The steps a launcher was asked to run, and the executable of each, as one text each: `<step> <executable>`."""

    var lock: SpinMutex
    var ran: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.ran = List[String]()


struct _NoOpCommand(StepLauncher, Copyable, Movable):
    """A hook command that does nothing, as the host's launcher runs it: every step exits 0 with no last line. Every step it ran is
    kept. A handle: its copies share the list."""

    var runs: ArcPointer[_Runs]

    def __init__(out self):
        self.runs = ArcPointer[_Runs](_Runs())

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        self.runs[].lock.lock()
        self.runs[].ran.append(String(call.invocation.step.name()) + " " + call.executable)
        self.runs[].lock.unlock()
        return StepExit(Optional[Int](0), None, List[String]())

    def stop(self, unit: String) raises LaunchError:
        pass

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)

    def asked(self) -> List[String]:
        self.runs[].lock.lock()
        var out = self.runs[].ran.copy()
        self.runs[].lock.unlock()
        return out^


struct _Nothing(StepLauncher, Copyable, Movable):
    """A launcher that runs nothing and keeps every step it was asked to run. A handle: its copies share the list."""

    var runs: ArcPointer[_Runs]

    def __init__(out self):
        self.runs = ArcPointer[_Runs](_Runs())

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        self.runs[].lock.lock()
        self.runs[].ran.append(String(call.invocation.step.name()))
        self.runs[].lock.unlock()
        raise LaunchError.no_start("nothing runs here")

    def stop(self, unit: String) raises LaunchError:
        pass

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)

    def asked(self) -> List[String]:
        self.runs[].lock.lock()
        var out = self.runs[].ran.copy()
        self.runs[].lock.unlock()
        return out^


struct _Frozen(StepClock, Copyable, Movable):
    """A clock that does not move: second 1000 of the boot `boot-1`."""

    def __init__(out self):
        pass

    def mono_secs(self) -> UInt64:
        return 1000

    def boot_id(self) raises BootIdError -> BootId:
        return BootId.new("the test", "boot-1")

    def sleep_secs(self, secs: UInt64):
        pass


def _release(base: String, version: String) raises -> Staged:
    """A release of hostkeeper, `bin/hostkeeper` in it, sealed, under `base`."""
    var dir = join(join(base, "packages"), version)
    mkdir_p(join(dir, "bin"))
    write_private(join(dir, "bin/hostkeeper"), List[UInt8]("the release's binary".as_bytes()))
    chmod(join(dir, "bin/hostkeeper"), 0o755)
    write_private(join(dir, "manifest.toml"), List[UInt8]('name = "hostkeeper"\n'.as_bytes()))
    chmod(join(dir, "manifest.toml"), 0o644)
    return Staged.seal(dir)


def _order(base: String, builtin_steps: Bool) raises -> UpdateOrder:
    """The update of hostkeeper from 0.1.60 to 0.1.70 with the bounds of its package's hook, its steps built in or not."""
    return UpdateOrder(
        "hostkeeper",
        "0.1.70",
        Optional[String]("0.1.60"),
        String("ab") * 32,
        _release(base, "0.1.70"),
        Optional[Staged](_release(base, "0.1.60")),
        "bin/hostkeeper",
        List[String](),
        None,
        Bounds(300, 300, 300, 300, 300, 600, UInt64.max, 3, 300),
        Params(),
        None,
        Optional[UInt64](4),
        builtin_steps,
    )


def _run[L: StepLauncher](state: String, var launcher: L, order: UpdateOrder) raises -> Finished:
    """Runs `order` on the state directory `state` through `launcher`, the success held back as for hostkeeper's own update, on a
    clock that does not move."""
    var runner = StepRunner[L, _Frozen, NoSwitch, NoBuiltin](
        launcher^, _Frozen(), RecordStore(state), NoSwitch(), NoBuiltin()
    ).with_held_success()
    return runner.run(order)


def _has_record(files: List[String]) -> Bool:
    """Whether one of the snapshot's files is the step record: a snapshot entry is `<relative path>\\n<contents>`."""
    for i in range(len(files)):
        if files[i].startswith(String(RECORD_FILE) + "\n"):
            return True
    return False


# Proves built-in steps write the record the no-op command writes and run nothing: the same order, once with the no-op command run
# for each of its four steps and once built in, leaves the same files byte for byte and the same verdict, and the built-in run asks
# the launcher for nothing; the verdict is `Succeeded` with no promotion pending, held at `cleanup` as for hostkeeper's own update.
# Catches built-in steps whose record differs from the one the hook's command gives (another step, code, line, stamp or field, or a
# file more or less in the state directory), and built-in steps that still launch a command.
def test_the_builtin_steps_write_the_record_the_no_op_command_writes() raises:
    var base = real_path(scratch(test_tmpdir(), "builtin_steps"))
    chmod(base, 0o755)
    var state = join(join(base, "state"), "hostkeeper")
    mkdir_p(state)
    chmod(state, 0o700)

    var command = _NoOpCommand()
    var by_command = _run(state, command.copy(), _order(base, False))
    var release = join(base, "packages/0.1.70/bin/hostkeeper")
    var ran = command.asked()
    assert_equal(len(ran), 4)
    assert_equal(ran[0], String(Step.PREPARE.name()) + " " + release)
    assert_equal(ran[1], String(Step.CUTOVER.name()) + " " + release)
    assert_equal(ran[2], String(Step.VERIFY.name()) + " " + release)
    assert_equal(ran[3], String(Step.CLEANUP.name()) + " " + release)
    var written = snapshot(state)
    assert_true(_has_record(written))

    # Start again from nothing: the same state directory, empty, at its mode.
    remove_tree(state)
    mkdir(state)
    chmod(state, 0o700)
    assert_equal(len(snapshot(state)), 0)

    var nothing = _Nothing()
    var built_in = _run(state, nothing.copy(), _order(base, True))
    assert_equal(len(nothing.asked()), 0)
    assert_true(built_in == by_command)
    assert_true(built_in.verdict == Verdict.succeeded(False))
    var after = snapshot(state)
    assert_equal(len(after), len(written))
    for i in range(len(written)):
        assert_equal(after[i], written[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
