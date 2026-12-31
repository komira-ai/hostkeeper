# =============================================================================
# testing_launcher.mojo -- the step launcher of the daemon's tests: it plays a script, holds a step until the test lets it go,
# and answers the package manager's tool runs.
# =============================================================================
#
# The port of the `ScriptedLauncher` of crates/hostkeeper-daemon/src/testing.rs, of the `bridge` of tests/support_apt/mod.rs
# (the answer of the apt fake to each tool run), of the `Tap` of tests/support/mod.rs, and of the closures the Rust tests hang
# on the launcher (`answer_tools`, `answer_steps`, `during_additive`, `additive_fault`).
#
# A launcher is a handle: its copies share the script and what it saw (`ArcPointer` over a `SpinMutex`), so a test keeps one
# copy to script it and read it, and the daemon runs on the other. Per service and step it plays the exit codes in order (with
# a last line, when it is given), then 0. A step can be held (`hold`): the launch tells the test it has started (the `Gate`'s
# `entered`) and waits until the test calls `release()`; `hold_until_stopped` also ends the wait when a stop of the step's unit
# works. A stop can be made to fail, for a service, always or a number of times.
#
# Deviations from the Rust:
#   * The closures of the launcher are data. `answer_tools` is the `LauncherHook`'s `on_tool` (the rig's `AptHook` answers each
#     tool run through the apt fake; `refuse_reloads`, `mark_installer_runs`, `notify_downloads` and `mark_tools` are what the
#     Rust tests did by wrapping the bridge in a closure); `answer_steps` is `on_step`, which gets the whole `StepCall`;
#     `on_additive` is a hook's answer to an additive step (`StepReply`: `kind` is the exit code, `text` the last line, empty
#     for none). `during_additive` is one of the `during_additive_*` effects the tests use (one effect at a time, as one
#     closure: a later one replaces it); `additive_fault` is `additive_fault_of` (keyed by service, as in the Rust).
#     The maintenance effects (step H22) are `Effect`'s and are built by `testing_launcher_maintain`; `during_additive_effect` sets one.
#     `additive_replies` is the Rust method of that name: the exit codes and last lines of the next runs of an additive step.
#   * An additive step's script is keyed by service alone, as in the Rust: the `step` argument of `additive_exits`,
#     `additive_line`, `additive_killed`, `additive_lost`, `additive_lost_unstoppable` and `hold_additive` names the step the
#     test means and is not looked at (the boot step of a manifest is no `hostkeeper_hook.Step`, and one service has one script).
#   * A `ToolAnswer` also carries a launch failure (the apt fake's `ToolError` is a `LaunchError.launcher`, an unknown tool a
#     `LaunchError.no_start`), whether the tool was killed and whether its output was cut, so a hook that cannot raise can
#     answer everything Rust's `ToolAnswer` closure could.
#   * A `Gate` is not released when it is dropped (see `signal`): a test that holds a step calls `release()`.
#   * `exits(service, step, code)` is the one-code form; `exits_seq` and `replies_seq` give several, in order.
#   * `Tap` (Rust's `before` closure) is generic over a `TapBefore`; `tap` is `Tap::new`, `tap_before` is `Tap::before`.
#   * `PlacedLog` is a handle on the placed `Log` (`hostkeeper_placed.fakes`), which `.log()` gives.
#   * What the launcher keeps (its script, holds, effects, `Ran`, `AdditiveRan`, `LaunchCount`) is `testing_launcher_script`,
#     split from this file to keep it small; `AdditiveFault` is here and is the number the script keeps.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_hook import Step
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_install.repository_tools import Network, Run, Tool
from hostkeeper_placed.fakes import Event, Log
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps._sys import read_text
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    ToolNetwork,
)
from sync import SpinMutex

from hostkeeper_daemon.signal import Gate, Notice, Signal
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher_script import (
    FAULT_KILLED,
    FAULT_LOST,
    FAULT_LOST_UNSTOPPABLE,
    FAULT_NO_START,
    AdditiveRan,
    Effect,
    Fault,
    Hold,
    LaunchCount,
    LauncherState,
    Ran,
    Times,
    additive_script,
    begin_additive,
    begin_run,
    begin_stop,
    bytes_of,
    end_run,
    park_run,
    run_effect,
    script_slot,
    scripted_exit,
    step_key,
    step_of,
    stop_outcome,
    take_lost,
    text_of,
)


# ---- what a hook answers ------------------------------------------------------------------------------------------------


struct StepReply(Copyable, Movable):
    """What a hook answers to an additive step: the exit code and the last line of the run."""

    var kind: Int
    """The exit code."""
    var text: String
    """The last line the run wrote; empty for none."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()


struct ToolAnswer(Copyable, Movable):
    """What a hook answers to a tool run: how it ended and what it wrote, or why it did not run."""

    var code: Int
    """The exit code."""
    var stdout: String
    """What the tool wrote to standard output."""
    var stderr: String
    """What the tool wrote to standard error."""
    var killed: Bool
    """The tool ended with no exit code."""
    var cut: Bool
    """Either stream lost its beginning."""
    var failure: Optional[LaunchError]
    """The launcher failed to run the tool: the other fields are not looked at."""

    def __init__(out self, code: Int, stdout: String, stderr: String):
        self.code = code
        self.stdout = stdout.copy()
        self.stderr = stderr.copy()
        self.killed = False
        self.cut = False
        self.failure = Optional[LaunchError]()

    @staticmethod
    def failing(var error: LaunchError) -> Self:
        """The answer of a launcher that could not run the tool."""
        var out = Self(0, String(), String())
        out.failure = Optional[LaunchError](error^)
        return out^


trait LauncherHook(Copyable, Deinitable, Movable):
    """What a test hangs on a `ScriptedLauncher`: the answers its script cannot give. Each answers `None` to leave the run to
    the launcher's own script. A hook is a handle: its copies share what it keeps."""

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        """The answer to a tool run; `argv` is the tool's arguments after its program, `ctx` the whole call. `None`: the launcher
        runs no tool."""
        ...

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        """The end of a step run, as a hook would from its call and its params file; `None` leaves it to the script."""
        ...

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        """The end of an additive step whose name is one of `Step`'s; `None` leaves it to the script."""
        ...


struct NoHook(LauncherHook, Copyable, Movable):
    """The hook that answers nothing: every run is the script's."""

    def __init__(out self):
        pass

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        return None

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        return None

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        return None


# ---- what the launcher saw ----------------------------------------------------------------------------------------------


struct PlacedLog(Copyable, Movable):
    """The log of placed writes and unit calls the rig's fakes share (`hostkeeper_placed.fakes.Log`), and the marks a launcher
    puts in it. A handle: its copies are one log."""

    var _log: Log

    def __init__(out self):
        """A new empty log."""
        self._log = Log()

    def __init__(out self, log: Log):
        """The log `log`."""
        self._log = log.copy()

    @staticmethod
    def new() -> Self:
        """A new empty log."""
        return Self()

    def log(self) -> Log:
        """The placed log itself, for the fakes that write to it and the tests that read its events."""
        return self._log.copy()

    def push(self, event: Event):
        """Appends `event`."""
        self._log.push(event)

    def mark(self, text: String):
        """Appends the mark `text`."""
        self._log.push(Event.mark(text))

    def lines(self) -> List[String]:
        """Every event so far, as the text it prints."""
        var out = List[String]()
        var events = self._log.events()
        for i in range(len(events)):
            out.append(String(events[i]))
        return out^


@fieldwise_init
struct AdditiveFault(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How the next run of an additive step of a service goes wrong."""

    var _value: Int

    comptime NO_START = AdditiveFault(FAULT_NO_START)
    """The hook does not start (`LaunchError.no_start`)."""
    comptime LOST = AdditiveFault(FAULT_LOST)
    """The unit started and the launcher lost it (`LaunchError.launcher`); it can be stopped."""
    comptime LOST_UNSTOPPABLE = AdditiveFault(FAULT_LOST_UNSTOPPABLE)
    """As `LOST`, and from then on no unit of the service can be stopped."""
    comptime KILLED = AdditiveFault(FAULT_KILLED)
    """The step ran past its bound and was killed: it ends with no exit code."""

    def number(self) -> Int:
        """The fault's number (`FAULT_*` of `testing_launcher_script`)."""
        return self._value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("NoStart")
        elif self._value == 1:
            writer.write("Lost")
        elif self._value == 2:
            writer.write("LostUnstoppable")
        else:
            writer.write("Killed")


struct ScriptedLauncher[H: LauncherHook](StepLauncher, Copyable, Movable):
    """A launcher that plays a script: per service and step, the exit codes in order (with a last line, when one is given), then
    0. A handle: its copies share the script and the logs."""

    var _state: ArcPointer[LauncherState]
    var _hook: Self.H

    def __init__(out self, var hook: Self.H):
        self._state = ArcPointer[LauncherState](LauncherState())
        self._hook = hook^

    @staticmethod
    def new(var hook: Self.H) -> Self:
        """A launcher whose runs `hook` may answer first."""
        return Self(hook^)

    # ---- the script of the steps ----

    def exits(self, service: String, step: Step, code: Int):
        """The next run of `step` for `service` exits `code`, then 0 again."""
        self.exits_seq(service, step, [code])

    def exits_seq(self, service: String, step: Step, codes: List[Int]):
        """The exit codes of the next runs of `step` for `service`, in order, then 0."""
        self._state[].lock.lock()
        var at = script_slot(self._state[].exits, step_key(service, step))
        self._state[].exits[at].codes = codes.copy()
        self._state[].lock.unlock()

    def replies(self, service: String, step: Step, reply: StepReply):
        """The next run of `step` for `service` exits `reply.kind` with `reply.text` as its last line, then 0 again."""
        self.replies_seq(service, step, [reply.kind], [reply.text.copy()])

    def replies_seq(self, service: String, step: Step, codes: List[Int], lines: List[String]):
        """The exit codes and last lines of the next runs of `step` for `service`, in order."""
        self._state[].lock.lock()
        var at = script_slot(self._state[].exits, step_key(service, step))
        self._state[].exits[at].codes = codes.copy()
        self._state[].exits[at].lines = lines.copy()
        self._state[].lock.unlock()

    def _hold(self, key: String, by_stop: Bool, additive: Bool) -> Gate:
        var gate = Gate()
        self._state[].lock.lock()
        if additive:
            self._state[].additive_holds.append(Hold(key, gate, by_stop))
        else:
            self._state[].holds.append(Hold(key, gate, by_stop))
        self._state[].lock.unlock()
        return gate^

    def hold(self, service: String, step: Step) -> Gate:
        """Holds the next run of `step` for `service` until the test releases the gate."""
        return self._hold(step_key(service, step), False, False)

    def hold_until_stopped(self, service: String, step: Step) -> Gate:
        """Holds the next run of `step` for `service` until a stop of its unit works, as a unit that runs until it is stopped (a
        `prepare` that never returns), or the test releases the gate."""
        return self._hold(step_key(service, step), True, False)

    def hold_additive(self, service: String, step: Step) -> Gate:
        """Holds the next run of an additive step of `service` until the test releases the gate."""
        return self._hold(service, False, True)

    def lose(self, service: String, step: Step):
        """The next run of `step` for `service` fails in the launcher itself (`LaunchError.launcher`), as when the launcher loses a
        unit it started."""
        self._state[].lock.lock()
        self._state[].losses.append(step_key(service, step))
        self._state[].lock.unlock()

    # ---- the script of the stops ----

    def fail_stops(self, service: String):
        """Makes every stop of a unit of `service` fail."""
        self._state[].lock.lock()
        self._state[].failing_stops.append(service.copy())
        self._state[].lock.unlock()

    def _forget_times(self, service: String):
        var kept = List[Times]()
        for i in range(len(self._state[].failing_times)):
            if self._state[].failing_times[i].service != service:
                kept.append(self._state[].failing_times[i].copy())
        self._state[].failing_times = kept^

    def fail_stops_times(self, service: String, n: Int):
        """Makes the next `n` stops of a unit of `service` fail, and the later ones work."""
        self._state[].lock.lock()
        self._forget_times(service)
        self._state[].failing_times.append(Times(service, n))
        self._state[].lock.unlock()

    def allow_stops(self, service: String):
        """Lets the stops of the units of `service` work again."""
        self._state[].lock.lock()
        var always = List[String]()
        for i in range(len(self._state[].failing_stops)):
            if self._state[].failing_stops[i] != service:
                always.append(self._state[].failing_stops[i].copy())
        self._state[].failing_stops = always^
        self._forget_times(service)
        self._state[].lock.unlock()

    def stops_seen(self) -> Signal[String]:
        """A signal of the unit of every stop asked for from now on."""
        var signal = Signal[String]()
        self._state[].lock.lock()
        self._state[].stop_seen.append(signal.notice())
        self._state[].lock.unlock()
        return signal^

    # ---- the script of the additive steps (keyed by service) ----

    def additive_exits(self, service: String, step: Step, code: Int):
        """The next run of an additive step of `service` exits `code`, then 0 again."""
        self.additive_codes(service, [code])

    def additive_codes(self, service: String, codes: List[Int]):
        """The exit codes of the next runs of an additive step of `service`, in order, then 0."""
        self._state[].lock.lock()
        var at = script_slot(self._state[].additive, service)
        self._state[].additive[at].codes = codes.copy()
        self._state[].lock.unlock()

    def additive_line(self, service: String, step: Step, code: Int, line: String):
        """The next run of an additive step of `service` exits `code` with `line` as its last line, then 0 again."""
        self.additive_reply(service, code, line)

    def additive_reply(self, service: String, code: Int, last_line: String):
        """As `additive_line`, for a step that is no `hostkeeper_hook.Step` (a boot step)."""
        self._state[].lock.lock()
        var at = script_slot(self._state[].additive, service)
        self._state[].additive[at].codes = [code]
        self._state[].additive[at].lines = [last_line.copy()]
        self._state[].lock.unlock()

    def additive_replies(self, service: String, var codes: List[Int], var lines: List[String]):
        """The exit codes and last lines of the next runs of an additive step of `service`, in order, then 0: `lines[i]` is the
        last line of run `i` (`""` is a blank line the launcher keeps as text), as the Rust `additive_replies`."""
        self._state[].lock.lock()
        var at = script_slot(self._state[].additive, service)
        self._state[].additive[at].codes = codes^
        self._state[].additive[at].lines = lines^
        self._state[].lock.unlock()

    def additive_fault_of(self, service: String, fault: AdditiveFault):
        """The next run of an additive step of `service` goes wrong as `fault` says."""
        self._state[].lock.lock()
        var kept = List[Fault]()
        for i in range(len(self._state[].faults)):
            if self._state[].faults[i].service != service:
                kept.append(self._state[].faults[i].copy())
        kept.append(Fault(service, fault.number()))
        self._state[].faults = kept^
        self._state[].lock.unlock()

    def additive_killed(self, service: String, step: Step):
        """The next run of an additive step of `service` is killed at its bound: it ends with no exit code."""
        self.additive_fault_of(service, AdditiveFault.KILLED)

    def additive_lost(self, service: String, step: Step):
        """The next run of an additive step of `service` is lost by the launcher; its unit can be stopped."""
        self.additive_fault_of(service, AdditiveFault.LOST)

    def additive_lost_unstoppable(self, service: String, step: Step):
        """As `additive_lost`, and from then on no unit of `service` can be stopped."""
        self.additive_fault_of(service, AdditiveFault.LOST_UNSTOPPABLE)

    # ---- what an additive run does while it runs (one at a time) ----

    def _set_effect(self, var effect: Effect):
        self._state[].lock.lock()
        self._state[].effect = effect^
        self._state[].lock.unlock()

    def during_additive_effect(self, var effect: Effect):
        """Sets the effect every additive run has on the world (one at a time: it replaces the last): the public form of
        `_set_effect`, for the maintenance effects `testing_launcher_maintain` builds."""
        self._set_effect(effect^)

    def during_additive_clear(self):
        """Every additive run does nothing but run."""
        self._set_effect(Effect(Effect.NONE))

    def during_additive_mark(self, log: PlacedLog):
        """At the start of every additive run, a mark `hook <step>` goes in `log`."""
        var effect = Effect(Effect.MARK)
        effect.log = Optional[Log](log.log())
        self._set_effect(effect^)

    def during_additive_advance(self, service: String, clock: TestClock):
        """At the start of an additive run of `service`, `clock` moves past the run's bound (one second more than it)."""
        var effect = Effect(Effect.ADVANCE)
        effect.service = service.copy()
        effect.clock = Optional[TestClock](clock.copy())
        self._set_effect(effect^)

    def during_additive_replace_params(self):
        """At the start of every additive run, the params file is removed and a directory `<params>/held` is made in its place."""
        self._set_effect(Effect(Effect.REPLACE_PARAMS))

    def during_additive_swap_file_for_dir(self, path: String):
        """At the start of every additive run, the file `path` is removed and a directory `path/inside` is made in its place."""
        var effect = Effect(Effect.SWAP_FILE_FOR_DIR)
        effect.path = path.copy()
        self._set_effect(effect^)

    def during_additive_current_mark(self, log: PlacedLog, link: String):
        """At the start of every additive run, a mark `boot <step> current=<where `link` points>` goes in `log` (empty when the
        link cannot be read)."""
        var effect = Effect(Effect.CURRENT_MARK)
        effect.log = Optional[Log](log.log())
        effect.path = link.copy()
        self._set_effect(effect^)

    # ---- observation ----

    def log_to(self, log: Notes):
        """Writes every run (`run <unit>`), stop (`stop <unit>`) and additive run (`additive <unit>`) asked for from now on to
        `log`."""
        self._state[].lock.lock()
        self._state[].log = Optional[Notes](log.copy())
        self._state[].lock.unlock()

    def ran(self) -> List[Ran]:
        """Every step run, in order."""
        self._state[].lock.lock()
        var out = self._state[].runs.copy()
        self._state[].lock.unlock()
        return out^

    def runs(self) -> List[String]:
        """Every step run, in order, as `<service>:<step>`."""
        var out = List[String]()
        var all = self.ran()
        for i in range(len(all)):
            out.append(step_key(all[i].service, all[i].step))
        return out^

    def additive_ran(self) -> List[AdditiveRan]:
        """Every run of an additive step, in order."""
        self._state[].lock.lock()
        var out = self._state[].additive_ran.copy()
        self._state[].lock.unlock()
        return out^

    def additive_runs(self) -> List[String]:
        """Every run of an additive step, in order, as `<service>:<step>`."""
        var out = List[String]()
        var all = self.additive_ran()
        for i in range(len(all)):
            out.append(all[i].service + ":" + all[i].step)
        return out^

    def steps(self, service: String) -> List[Step]:
        """The steps run for `service`, in order."""
        var out = List[Step]()
        var all = self.ran()
        for i in range(len(all)):
            if all[i].service == service:
                out.append(all[i].step)
        return out^

    def stops(self) -> List[String]:
        """Every unit a stop was asked for, in order."""
        self._state[].lock.lock()
        var out = self._state[].stops.copy()
        self._state[].lock.unlock()
        return out^

    def most_running(self) -> Int:
        """The most runs that were under way at one time."""
        self._state[].lock.lock()
        var out = self._state[].most_running
        self._state[].lock.unlock()
        return out

    def counter(self, service: String, step: Step) -> LaunchCount:
        """How many times `step` was launched for `service`, read when the count is asked for."""
        return LaunchCount(self._state, service, step)

    def unit_name(self, service: String, step: Step, try_: UInt64) -> String:
        """The unit of a try of a step, as the runner names it."""
        return "updater-" + service + "-" + String(step.name()) + "-" + String(try_)

    def _note(self, line: String):
        self._state[].lock.lock()
        var log = self._state[].log.copy()
        self._state[].lock.unlock()
        if log:
            log.value().add(line)

    # ---- StepLauncher ----

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        var ctx = call.copy()
        var answer = self._hook.on_tool(call.args.copy(), ctx)
        if not answer:
            raise LaunchError.no_start("the scripted launcher runs no tool: " + call.program)
        var got = answer.take()
        if got.failure:
            raise got.failure.take()
        var code = Optional[Int]()
        if not got.killed:
            code = Optional[Int](got.code)
        return ToolExit(code^, bytes_of(got.stdout), bytes_of(got.stderr), got.cut)

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        self._note("run " + call.unit)
        var hold = begin_run(self._state, call)
        if hold:
            park_run(self._state, call, hold.value())
        var lost = take_lost(self._state, call)
        var answered = self._hook.on_step(call)
        var result: StepExit
        if answered:
            result = answered.take()
        else:
            result = scripted_exit(self._state, call)
        end_run(self._state)
        if lost:
            raise LaunchError.launcher(call.unit + " was lost")
        return result^

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        self._note("additive " + call.unit)
        var params = String()
        try:
            params = read_text(call.params)
        except:
            pass
        var start = begin_additive(self._state, call, params)
        if start.hold:
            start.hold.value().gate.park()
        run_effect(start.effect, call)
        var step = step_of(call.step)
        var answered = Optional[StepReply]()
        if step:
            answered = self._hook.on_additive(call.service, step.value())
        var scripted = additive_script(self._state, call.service)
        var code = scripted.code
        var line = scripted.line.copy()
        if answered:
            code = answered.value().kind
            line = Optional[String]()
            if answered.value().text.byte_length() > 0:
                line = Optional[String](answered.value().text.copy())
        if scripted.fault == -1:
            return StepExit(Optional[Int](code), line^, List[String]())
        if scripted.fault == FAULT_KILLED:
            return StepExit(None, None, List[String]())
        if scripted.fault == FAULT_NO_START:
            raise LaunchError.no_start("no such file")
        if scripted.fault == FAULT_LOST_UNSTOPPABLE:
            self.fail_stops(call.service)
        raise LaunchError.launcher(call.unit + " was lost")

    def stop(self, unit: String) raises LaunchError:
        self._note("stop " + unit)
        var seen = begin_stop(self._state, unit)
        for i in range(len(seen)):
            seen[i].send(unit.copy())
        var outcome = stop_outcome(self._state, unit)
        if outcome.fails:
            raise LaunchError.launcher(unit + " could not be stopped")
        # A unit that is stopped ends: a step held until then returns.
        if outcome.held:
            outcome.held.value().release()


# ---- Tap ----------------------------------------------------------------------------------------------------------------


trait TapBefore(Copyable, Deinitable, Movable):
    """What a `Tap` does with a step before it runs: the Rust `before` closure."""

    def before(self, step: Step):
        ...


struct NoBefore(TapBefore, Copyable, Movable):
    """Nothing before a step."""

    def __init__(out self):
        pass

    def before(self, step: Step):
        pass


struct Tap[H: LauncherHook, B: TapBefore](StepLauncher, Copyable, Movable):
    """A step launcher that puts a mark in the placed log for each step it runs (`run cutover`, and `additive restore` for a
    boot step), so that the writes and the calls of the service manager read in their place among the steps of the hook, and
    then runs `inner`. `before` is called with the step first."""

    var _inner: ScriptedLauncher[Self.H]
    var _log: PlacedLog
    var _before: Self.B

    def __init__(out self, var inner: ScriptedLauncher[Self.H], log: PlacedLog, var before: Self.B):
        self._inner = inner^
        self._log = log.copy()
        self._before = before^

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        var step = call.invocation.step
        self._log.mark("run " + String(step.name()))
        self._before.before(step)
        return self._inner.run(call)

    def stop(self, unit: String) raises LaunchError:
        self._inner.stop(unit)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        self._log.mark("additive " + call.step)
        return self._inner.run_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        return self._inner.run_tool(call)


def tap[H: LauncherHook](var inner: ScriptedLauncher[H], log: PlacedLog) -> Tap[H, NoBefore]:
    """A tap over `inner` that puts the marks and does nothing else."""
    return Tap[H, NoBefore](inner^, log, NoBefore())


def tap_before[H: LauncherHook, B: TapBefore](var inner: ScriptedLauncher[H], log: PlacedLog, var before: B) -> Tap[H, B]:
    """A tap over `inner` that also calls `before` with each step before it runs."""
    return Tap[H, B](inner^, log, before^)


# ---- the apt host's hook ------------------------------------------------------------------------------------------------


struct _AptState(Movable):
    var lock: SpinMutex
    var host: Optional[AptHost]
    var downloads: Optional[Notice[String]]
    var tool_log: Optional[PlacedLog]
    var installer_log: Optional[PlacedLog]
    var refusals: Int
    var refused_stderr: String

    def __init__(out self):
        self.lock = SpinMutex()
        self.host = Optional[AptHost]()
        self.downloads = Optional[Notice[String]]()
        self.tool_log = Optional[PlacedLog]()
        self.installer_log = Optional[PlacedLog]()
        self.refusals = 0
        self.refused_stderr = String()


def _basename(path: String) -> String:
    var at = path.rfind("/").or_else(-1)
    if at < 0:
        return path.copy()
    return String(path[byte=at + 1:])


def _tool_of(program: String) -> Optional[Tool]:
    """The tool the program path names."""
    var all = Tool.all()
    for i in range(len(all)):
        if all[i].path() == program:
            return Optional[Tool](all[i])
    return None


struct AptHook(LauncherHook, Copyable, Movable):
    """The hook of a host whose package manager is the apt fake: it answers every tool run through the fake, and can also tell a
    test which packages were asked for, mark the installer's runs in the placed log and refuse `systemctl daemon-reload`. A
    handle: its copies share one state."""

    var _state: ArcPointer[_AptState]

    def __init__(out self):
        self._state = ArcPointer[_AptState](_AptState())

    @staticmethod
    def new() -> Self:
        """A hook that answers nothing until `bridge` gives it a host."""
        return Self()

    def bridge(self, host: AptHost):
        """From now on every tool run is answered by `host`."""
        self._state[].lock.lock()
        self._state[].host = Optional[AptHost](host.copy())
        self._state[].lock.unlock()

    def notify_downloads(self, notice: Notice[String]):
        """A tool run that downloads sends the package it asks for (its last argument) to `notice`, then is answered as before."""
        self._state[].lock.lock()
        self._state[].downloads = Optional[Notice[String]](notice.copy())
        self._state[].lock.unlock()

    def mark_tools(self, log: PlacedLog):
        """Every tool run puts a mark `<tool> <first argument>` in `log` first."""
        self._state[].lock.lock()
        self._state[].tool_log = Optional[PlacedLog](log.copy())
        self._state[].lock.unlock()

    def mark_installer_runs(self, log: PlacedLog):
        """A run of `dpkg --purge` puts the mark `dpkg --purge` in `log`, a run of `systemctl daemon-reload` the mark
        `daemon-reload`; every run is still answered by the host."""
        self._state[].lock.lock()
        self._state[].installer_log = Optional[PlacedLog](log.copy())
        self._state[].lock.unlock()

    def refuse_reloads(self, times: Int, stderr: String):
        """The next `times` runs of `systemctl daemon-reload` exit 5 with `stderr`; every other run, and every reload after
        those, is answered by the host."""
        self._state[].lock.lock()
        self._state[].refusals = times
        self._state[].refused_stderr = stderr.copy()
        self._state[].lock.unlock()

    def on_tool(self, argv: List[String], mut ctx: ToolCall) -> Optional[ToolAnswer]:
        var program = _basename(ctx.program)
        var first = String()
        if len(argv) > 0:
            first = argv[0].copy()
        self._state[].lock.lock()
        var downloads = self._state[].downloads.copy()
        var tool_log = self._state[].tool_log.copy()
        var installer_log = self._state[].installer_log.copy()
        var host = self._state[].host.copy()
        var reload = program == "systemctl" and first == "daemon-reload"
        var refused = reload and self._state[].refusals > 0
        if refused:
            self._state[].refusals -= 1
        var stderr = self._state[].refused_stderr.copy()
        self._state[].lock.unlock()
        if downloads:
            for i in range(len(argv)):
                if argv[i] == "download":
                    downloads.value().send(argv[len(argv) - 1].copy())
                    break
        if tool_log:
            tool_log.value().mark(program + " " + first)
        if installer_log:
            if program == "dpkg" and first == "--purge":
                installer_log.value().mark("dpkg --purge")
            elif reload:
                installer_log.value().mark("daemon-reload")
        if refused:
            return Optional[ToolAnswer](ToolAnswer(5, String(), stderr))
        if not host:
            return None
        return Optional[ToolAnswer](_bridge(host.value(), ctx))

    def on_step(self, call: StepCall) -> Optional[StepExit]:
        return None

    def on_additive(self, service: String, step: Step) -> Optional[StepReply]:
        return None


def _bridge(host: AptHost, call: ToolCall) -> ToolAnswer:
    """The answer of `host` to a tool run, as the tools port gave it."""
    var tool = _tool_of(call.program)
    if not tool:
        return ToolAnswer.failing(LaunchError.no_start("no tool " + call.program))
    var network = Network.OFFLINE
    if call.network == ToolNetwork.FETCH:
        network = Network.FETCH
    var run = Run(
        tool.value(),
        call.args.copy(),
        network,
        call.writable.copy(),
        call.working_dir.copy(),
        call.env.copy(),
        call.timeout_secs,
    )
    try:
        var output = host.run(run)
        var answer = ToolAnswer(0, text_of(output.stdout), text_of(output.stderr))
        if output.code:
            answer.code = output.code.value()
        else:
            answer.killed = True
        answer.cut = output.cut
        return answer^
    except e:
        return ToolAnswer.failing(LaunchError.launcher(e.message))


# ---- params files -------------------------------------------------------------------------------------------------------


def params_value(text: String, key: String) -> Optional[String]:
    """The string value of `key` in the text of a params file (the TOML the updater writes: `"key" = "value"`), if it holds
    one."""
    var head = '"' + key + '" = "'
    var lines = text.split("\n")
    for i in range(len(lines)):
        var line = String(lines[i])
        if not line.startswith(head):
            continue
        var bytes = line.as_bytes()
        var out = List[UInt8]()
        var at = head.byte_length()
        while at < len(bytes):
            var c = bytes[at]
            if c == 0x22:
                return Optional[String](text_of(out))
            if c == 0x5C and at + 1 < len(bytes):
                at += 1
                var e = bytes[at]
                if e == 0x6E:
                    out.append(0x0A)
                elif e == 0x74:
                    out.append(0x09)
                elif e == 0x72:
                    out.append(0x0D)
                else:
                    out.append(e)
            else:
                out.append(c)
            at += 1
        return None
    return None


def params_flag(text: String, key: String) -> Bool:
    """Whether the text of a params file holds `key` as the boolean `true`; false when it is absent or not true."""
    var want = '"' + key + '" = true'
    var lines = text.split("\n")
    for i in range(len(lines)):
        if String(lines[i]) == want:
            return True
    return False
