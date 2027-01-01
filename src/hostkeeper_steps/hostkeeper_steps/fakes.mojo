# =============================================================================
# fakes.mojo -- what the tests of the runner stand on: a clock that moves only
# when told to, a launcher that plays a script, and scratch directories.
# =============================================================================
#
# The port of the `FakeClock`, `Reply`, `Event` and `Fake` of
# crates/hostkeeper-steps/tests/support/mod.rs (and its `Scratch`). A fake is a
# handle: its copies share one state behind an `ArcPointer`, so a test keeps one
# and hands the other to the code under test (the runner and the dead-man hold
# the same launcher, as Rust holds an `Arc`); the state sits behind a spin lock
# of komira's `sync`, for a test that runs the dead-man beside the runner.
#
# Deviations from the Rust: the effect (`on_run`) and the decision (`reply_with`)
# a test hangs on the fake launcher are closures in Rust; Mojo has none a shared
# state can hold, so they are a type: a `RunHook` (`on_run`, `decide`), which the
# `HookedFake` launcher runs through `FakeLauncher.run_hooked`, with `Flag` and
# `Notes` as the state a test shares with a hook; `Scratch` removes its directory when it is dropped in Rust,
# `scratch` removes what an earlier run left and makes the directory, below a base
# the test gives (the library does not import `runtime_paths.test_tmpdir`: the
# tests and the README's examples take the base from it); a fake that panics in Rust (a run with no params file, one whose
# params file is missing) raises a launch error of the launcher; `secs` and
# `secs_of` are `Bound.seconds` and `Bound.secs`.
# =============================================================================

from std.memory import ArcPointer
from std.sys.info import CompilationTarget

from hostkeeper_hook import Step
from sync import SpinMutex

from hostkeeper_steps._sys import IoError, chmod, join, lstat, mkdir_p, read_text, remove_tree, unlink_if_there
from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.launcher import (
    AdditiveCall,
    Bound,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_additive,
    no_tool,
)


def scratch(base: String, name: String) raises IoError -> String:
    """A new empty directory, `name` below `base`: what an earlier run left is removed first."""
    var dir = join(base, name)
    remove_tree(dir)
    mkdir_p(dir)
    return dir^


def keeps_mode_bits(dir: String, mode: Int) raises -> Bool:
    """Whether a file made in `dir` and given `mode` (the set-user-id, set-group-id and sticky bits among them) reads back with
    those bits: a file system or a sandbox that refuses a special bit drops it without an error (a farm Mac does) or refuses it, and the test
    that needs the bit says so, as a skip does, and does not run."""
    var probe = join(dir, "mode_probe")
    with open(probe, "w") as f:
        f.write("x")
    var kept = False
    try:
        chmod(probe, mode)
        var found = lstat(probe)
        kept = Bool(found) and (found.value().mode & 0o7777) == mode
    except:
        # A Mac refuses the sticky bit of a file to a user who is not root (EFTYPE).
        pass
    _ = unlink_if_there(probe)
    if not kept:
        print("skipped: " + dir + " does not keep the set-user-id, set-group-id or sticky bit of a file")
    return kept


def linux_only_here(test: String, why: String) -> Bool:
    """True, after saying so on standard output with `why`, when this build is for macOS and the case `test` is of a Linux host's
    own files or calls that a Mac does not have: the case says so, as a skip does, and does not run. Each caller gives its reason and,
    for a case that is a Rust test, says where the Rust keeps it off a Mac.
    Always False on every other build, where the case runs whole."""
    comptime if CompilationTarget.is_macos():
        print("skipped: " + test + ": " + why)
        return True
    else:
        return False


struct _ClockState(Movable):
    var lock: SpinMutex
    var mono: UInt64
    var boot: String
    var sleeps: List[UInt64]

    def __init__(out self):
        self.lock = SpinMutex()
        self.mono = 1000
        self.boot = "boot-a"
        self.sleeps = List[UInt64]()


struct FakeClock(StepClock, Copyable, Movable):
    """A clock that moves only when a test or a `sleep_secs` moves it. It starts at 1000 seconds of boot `boot-a`."""

    var _state: ArcPointer[_ClockState]

    def __init__(out self):
        self._state = ArcPointer[_ClockState](_ClockState())

    def advance(self, secs: UInt64):
        """Moves the clock, and every copy of it, forward by `secs`."""
        self._state[].lock.lock()
        self._state[].mono += secs
        self._state[].lock.unlock()

    def reboot(self, id: String):
        """Sets the boot id the clock reads under; an empty one cannot be read."""
        self._state[].lock.lock()
        self._state[].boot = id.copy()
        self._state[].lock.unlock()

    def slept(self) -> List[UInt64]:
        """The seconds of every `sleep_secs`, in order."""
        self._state[].lock.lock()
        var out = self._state[].sleeps.copy()
        self._state[].lock.unlock()
        return out^

    def mono_secs(self) -> UInt64:
        self._state[].lock.lock()
        var now = self._state[].mono
        self._state[].lock.unlock()
        return now

    def boot_id(self) raises BootIdError -> BootId:
        """The id set by `reboot`; an empty one cannot be read."""
        self._state[].lock.lock()
        var id = self._state[].boot.copy()
        self._state[].lock.unlock()
        return BootId.new("the fake clock", id)

    def sleep_secs(self, secs: UInt64):
        """Records `secs` and moves the clock by them: no real sleep."""
        self._state[].lock.lock()
        self._state[].sleeps.append(secs)
        self._state[].mono += secs
        self._state[].lock.unlock()


struct Reply(Copyable, Movable):
    """What the fake hook does in one run."""

    comptime EXIT: Int = 0
    """Exits with the code, the last line on standard output."""
    comptime WROTE: Int = 1
    """Exits as `EXIT`, the end of its standard error these lines."""
    comptime KILLED: Int = 2
    """Killed by its bound or a signal: no code."""
    comptime NO_START: Int = 3
    """The launcher cannot start the hook."""
    comptime LOST: Int = 4
    """The updater dies while the step's unit lives: the step's work is done, the launcher reports the failure of the updater's
    own side."""
    var kind: Int
    """Which reply this is."""
    var code: Int
    """The exit code of `EXIT` and `WROTE`."""
    var line: Optional[String]
    """The last line on standard output of `EXIT` and `WROTE`."""
    var stderr: List[String]
    """The end of standard error of `WROTE`."""

    def __init__(out self, kind: Int, code: Int, var line: Optional[String], var stderr: List[String]):
        self.kind = kind
        self.code = code
        self.line = line^
        self.stderr = stderr^

    @staticmethod
    def exit(code: Int, line: Optional[String] = None) -> Self:
        """Exits with `code`, `line` the last on standard output."""
        return Self(Self.EXIT, code, line.copy(), List[String]())

    @staticmethod
    def wrote(code: Int, line: Optional[String], stderr: List[String]) -> Self:
        """Exits as `exit`, the end of its standard error `stderr`."""
        return Self(Self.WROTE, code, line.copy(), stderr.copy())

    @staticmethod
    def killed() -> Self:
        """Killed by its bound or a signal: no code."""
        return Self(Self.KILLED, 0, None, List[String]())

    @staticmethod
    def no_start() -> Self:
        """The launcher cannot start the hook."""
        return Self(Self.NO_START, 0, None, List[String]())

    @staticmethod
    def lost() -> Self:
        """The updater dies while the step's unit lives."""
        return Self(Self.LOST, 0, None, List[String]())


def OK() -> Reply:
    """Exits 0 and writes nothing."""
    return Reply.exit(0)


def FAIL() -> Reply:
    """Exits 1."""
    return Reply.exit(1)


def DEFER() -> Reply:
    """Exits 75 and asks to be tried again in 100 seconds."""
    return Reply.exit(75, Optional[String]('{"retry_after_secs":100}'))


def HALT() -> Reply:
    """Exits 76."""
    return Reply.exit(76)


def IRREVERSIBLE_OK() -> Reply:
    """Exits 0 and says it can no longer be undone."""
    return Reply.exit(0, Optional[String]('{"reversible":false}'))


def PENDING() -> Reply:
    """Exits 0 and says the promotion is pending."""
    return Reply.exit(0, Optional[String]('{"promotion_pending":true}'))


def ENV_FAIL() -> Reply:
    """Exits 1 and blames the environment: `remote_down`."""
    return Reply.exit(1, Optional[String]('{"class":"environment","reason":"remote_down"}'))


struct Event(Copyable, Movable):
    """One thing the runner asked of the launcher."""

    comptime RUN: Int = 0
    """A run of a step."""
    comptime STOP: Int = 1
    """A stop of a unit."""
    var kind: Int
    """`RUN` or `STOP`."""
    var step: Step
    """The step run, of `RUN`."""
    var unit: String
    """The unit run or stopped."""
    var executable: String
    """The executable run, of `RUN`."""
    var bound: Bound
    """The bound of the run, of `RUN`."""
    var artifact: Optional[String]
    """The staged release given, of `RUN`."""
    var params_file: String
    """The params file given, of `RUN`."""
    var params: String
    """What the params file held at the start of the run, of `RUN`."""

    def __init__(
        out self,
        kind: Int,
        step: Step,
        unit: String,
        executable: String,
        bound: Bound,
        var artifact: Optional[String],
        params_file: String,
        params: String,
    ):
        self.kind = kind
        self.step = step
        self.unit = unit.copy()
        self.executable = executable.copy()
        self.bound = bound
        self.artifact = artifact^
        self.params_file = params_file.copy()
        self.params = params.copy()


trait RunHook(Copyable, Deinitable, Movable):
    """What a test hangs on the runs of a fake launcher: the Rust `Fake::on_run` effect and `Fake::reply_with` decision, as a
    type (Mojo has no closure a shared state can hold). A hook is a handle of its own: what it needs to share with the test
    (a clock, a flag, a log, the store of the runner) it holds as handles, so that its copies see the same."""

    def on_run(self, call: StepCall, run: Int):
        """Called at the start of the run numbered `run` (from 1), after the run is logged and before the fake decides how it
        ends: it may move the clock, change the world, or ask the runner to abort. It cannot fail a test itself: it notes what
        it saw (`Notes`) for the test to assert."""
        ...

    def decide(self, step: Step) -> Optional[Reply]:
        """How the run of `step` ends when the world says so; none leaves it to the script."""
        ...


struct NoHook(RunHook, Copyable, Movable):
    """A hook that does nothing: the fake's own."""

    def __init__(out self):
        pass

    def on_run(self, call: StepCall, run: Int):
        pass

    def decide(self, step: Step) -> Optional[Reply]:
        return None


struct _FlagCell(Movable):
    var lock: SpinMutex
    var value: Bool

    def __init__(out self, value: Bool):
        self.lock = SpinMutex()
        self.value = value


struct Flag(Copyable, Movable):
    """A boolean a test shares with a hook, a switch or the code under test: its copies are one flag."""

    var _cell: ArcPointer[_FlagCell]

    def __init__(out self, value: Bool = False):
        self._cell = ArcPointer[_FlagCell](_FlagCell(value))

    def get(self) -> Bool:
        """The flag now."""
        self._cell[].lock.lock()
        var now = self._cell[].value
        self._cell[].lock.unlock()
        return now

    def set(self, value: Bool):
        """Sets the flag, for every copy of it."""
        self._cell[].lock.lock()
        self._cell[].value = value
        self._cell[].lock.unlock()

    def swap(self, value: Bool) -> Bool:
        """Sets the flag and gives what it was: `swap(True)` is true for the first caller only."""
        self._cell[].lock.lock()
        var before = self._cell[].value
        self._cell[].value = value
        self._cell[].lock.unlock()
        return before


struct _NotesCell(Movable):
    var lock: SpinMutex
    var lines: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.lines = List[String]()


struct Notes(Copyable, Movable):
    """A log of lines a test shares with a hook, a switch or the code under test: its copies are one log."""

    var _cell: ArcPointer[_NotesCell]

    def __init__(out self):
        self._cell = ArcPointer[_NotesCell](_NotesCell())

    def add(self, line: String):
        """Appends a line."""
        self._cell[].lock.lock()
        self._cell[].lines.append(line.copy())
        self._cell[].lock.unlock()

    def lines(self) -> List[String]:
        """Every line, in order."""
        self._cell[].lock.lock()
        var out = self._cell[].lines.copy()
        self._cell[].lock.unlock()
        return out^


struct _Script(Copyable, Movable):
    var step: Step
    var replies: List[Reply]

    def __init__(out self, step: Step, var replies: List[Reply]):
        self.step = step
        self.replies = replies^


struct _LauncherState(Movable):
    var lock: SpinMutex
    var log: List[Event]
    var scripts: List[_Script]
    var stop_failures: Int
    var runs: Int
    var lose_run: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.log = List[Event]()
        self.scripts = List[_Script]()
        self.stop_failures = 0
        self.runs = 0
        self.lose_run = 0


struct FakeLauncher(StepLauncher, Copyable, Movable):
    """A launcher that plays a script: per step, the replies in order, then success. It runs no additive step and no tool, as
    a launcher that keeps the defaults."""

    var _state: ArcPointer[_LauncherState]

    def __init__(out self):
        self._state = ArcPointer[_LauncherState](_LauncherState())

    def say(self, step: Step, var replies: List[Reply]):
        """Replaces the replies of `step` with `replies`."""
        self._state[].lock.lock()
        var kept = List[_Script]()
        for i in range(len(self._state[].scripts)):
            if self._state[].scripts[i].step != step:
                kept.append(self._state[].scripts[i].copy())
        kept.append(_Script(step, replies^))
        self._state[].scripts = kept^
        self._state[].lock.unlock()

    def fail_stops(self, n: Int):
        """Makes the next `n` stops fail with `systemd refused`."""
        self._state[].lock.lock()
        self._state[].stop_failures = n
        self._state[].lock.unlock()

    def lose(self, run: Int):
        """Makes the run numbered `run` (counted from 1) fail with `the updater died`, after it is logged."""
        self._state[].lock.lock()
        self._state[].lose_run = run
        self._state[].lock.unlock()

    def events(self) -> List[Event]:
        """Everything the launcher was asked, in order."""
        self._state[].lock.lock()
        var out = List[Event]()
        for i in range(len(self._state[].log)):
            out.append(self._state[].log[i].copy())
        self._state[].lock.unlock()
        return out^

    def clear(self):
        """Forgets the log."""
        self._state[].lock.lock()
        self._state[].log = List[Event]()
        self._state[].lock.unlock()

    def steps(self) -> List[Step]:
        """The steps run, in order."""
        var out = List[Step]()
        var all = self.events()
        for i in range(len(all)):
            if all[i].kind == Event.RUN:
                out.append(all[i].step)
        return out^

    def stops(self) -> List[String]:
        """The units stopped, in order."""
        var out = List[String]()
        var all = self.events()
        for i in range(len(all)):
            if all[i].kind == Event.STOP:
                out.append(all[i].unit.copy())
        return out^

    def runs(self) -> List[Event]:
        """The runs, in order."""
        var out = List[Event]()
        var all = self.events()
        for i in range(len(all)):
            if all[i].kind == Event.RUN:
                out.append(all[i].copy())
        return out^

    def _next_reply(self, step: Step) -> Reply:
        """The next scripted reply of `step`, success when there is none."""
        self._state[].lock.lock()
        var reply = OK()
        for i in range(len(self._state[].scripts)):
            if self._state[].scripts[i].step == step and len(self._state[].scripts[i].replies) > 0:
                reply = self._state[].scripts[i].replies[0].copy()
                var rest = List[Reply]()
                for k in range(1, len(self._state[].scripts[i].replies)):
                    rest.append(self._state[].scripts[i].replies[k].copy())
                self._state[].scripts[i].replies = rest^
        self._state[].lock.unlock()
        return reply^

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return self.run_hooked(call, NoHook())

    def run_hooked[H: RunHook](self, call: StepCall, hook: H) raises LaunchError -> StepExit:
        """`run` with `hook` hung on it: the run is logged, `hook.on_run` is called, then the run is lost when it is the one
        `lose` names, and else ends as `hook.decide` says, or as the script says when it decides nothing."""
        self._state[].lock.lock()
        self._state[].runs += 1
        var n = self._state[].runs
        self._state[].lock.unlock()
        if not call.invocation.params:
            raise LaunchError.launcher("the fake needs a params file")
        var params_file = call.invocation.params.value().copy()
        var params: String
        try:
            params = read_text(params_file)
        except e:
            raise LaunchError.launcher("the params file exists: " + String(e))
        var step = call.invocation.step
        self._state[].lock.lock()
        self._state[].log.append(
            Event(Event.RUN, step, call.unit, call.executable, call.bound, call.invocation.artifact.copy(), params_file, params)
        )
        var lost = self._state[].lose_run == n
        self._state[].lock.unlock()
        hook.on_run(call, n)
        if lost:
            raise LaunchError.launcher("the updater died")
        var decided = hook.decide(step)
        var reply = OK()
        if decided:
            reply = decided.take()
        else:
            reply = self._next_reply(step)
        if reply.kind == Reply.EXIT or reply.kind == Reply.WROTE:
            return StepExit(Optional[Int](reply.code), reply.line.copy(), reply.stderr.copy())
        if reply.kind == Reply.KILLED:
            return StepExit(None, None, List[String]())
        if reply.kind == Reply.NO_START:
            raise LaunchError.no_start("no such file")
        raise LaunchError.launcher("the updater died")

    def stop(self, unit: String) raises LaunchError:
        self._state[].lock.lock()
        self._state[].log.append(Event(Event.STOP, Step.PREPARE, unit, String(), Bound.unbounded(), None, String(), String()))
        var refused = self._state[].stop_failures > 0
        if refused:
            self._state[].stop_failures -= 1
        self._state[].lock.unlock()
        if refused:
            raise LaunchError.launcher("systemd refused")

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)


struct HookedFake[H: RunHook](StepLauncher, Copyable, Movable):
    """A fake launcher with a hook hung on its runs (`FakeLauncher.run_hooked`): the launcher a test gives the runner when it
    needs an effect on a run (`Fake::on_run` of the Rust) or a decision of the world (`Fake::reply_with`). It shares its log,
    script and counters with the `FakeLauncher` it was made from, which a dead-man or the test reads."""

    var _fake: FakeLauncher
    var _hook: Self.H

    def __init__(out self, fake: FakeLauncher, var hook: Self.H):
        self._fake = fake.copy()
        self._hook = hook^

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        return self._fake.run_hooked(call, self._hook)

    def stop(self, unit: String) raises LaunchError:
        self._fake.stop(unit)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        raise no_tool(call)
