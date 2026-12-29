# =============================================================================
# testing_launcher_script.mojo -- what a `ScriptedLauncher` keeps: its script, its holds, its effects and what it saw.
# =============================================================================
#
# The state half of `testing_launcher` (split from it to keep each file small): the script of the exit codes and last lines of
# each step, the holds that park a launch until a test lets it go, the stops that fail, the effect an additive run has on the
# world while it runs, the runs and stops the launcher saw, and the small steps of the launcher's `run`, `run_additive` and
# `stop` that touch that state under its lock. Nothing here reads a clock or waits but a `Gate` the launcher parks on.
#
# Deviations from the Rust (testing.rs): the maps keyed by `(service, step)` are lists searched by their key text
# `<service>:<step>` (an additive step's script by service alone, as in the Rust); the closure of `during_additive` is the data
# `Effect` (one at a time); a fault of an additive step is its number (`FAULT_*`, the `value` of `testing_launcher.AdditiveFault`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_hook import Step
from hostkeeper_placed.fakes import Event, Log
from hostkeeper_steps._sys import mkdir_p, readlink, unlink
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import AdditiveCall, Bound, LaunchError, StepCall, StepExit
from sync import SpinMutex

from hostkeeper_daemon.signal import Gate, Notice
from hostkeeper_daemon.testing_clock import TestClock

comptime FAULT_NO_START: Int = 0
comptime FAULT_LOST: Int = 1
comptime FAULT_LOST_UNSTOPPABLE: Int = 2
comptime FAULT_KILLED: Int = 3


struct Ran(Copyable, Movable):
    """One step run the launcher was asked for."""

    var service: String
    var step: Step
    var unit: String
    var executable: String
    var artifact: Optional[String]
    """The staged release, given to `prepare` only."""
    var hook_args: List[String]
    """The arguments given before the step."""

    def __init__(out self, call: StepCall):
        self.service = call.service.copy()
        self.step = call.invocation.step
        self.unit = call.unit.copy()
        self.executable = call.executable.copy()
        self.artifact = call.invocation.artifact.copy()
        self.hook_args = call.hook_args.copy()


struct AdditiveRan(Copyable, Movable):
    """One run of an additive step the launcher was asked for, with the params file's text as the step would have read it."""

    var call: AdditiveCall
    """The call as the launcher got it."""
    var params_text: String
    """The text of the params file when the run started."""
    var service: String
    var step: String
    var unit: String
    var executable: String
    var hook_args: List[String]
    var params: String
    """The params file's text (as `params_text`)."""
    var bound: Bound

    def __init__(out self, call: AdditiveCall, params: String):
        self.call = call.copy()
        self.params_text = params.copy()
        self.service = call.service.copy()
        self.step = call.step.copy()
        self.unit = call.unit.copy()
        self.executable = call.executable.copy()
        self.hook_args = call.hook_args.copy()
        self.params = params.copy()
        self.bound = call.bound


struct Script(Copyable, Movable):
    """The exit codes and last lines of the next runs under one key."""

    var key: String
    var codes: List[Int]
    var lines: List[String]

    def __init__(out self, key: String):
        self.key = key.copy()
        self.codes = List[Int]()
        self.lines = List[String]()


struct Hold(Copyable, Movable):
    """A launch parked at its gate: by the key of the step (an additive step: the service), and whether a stop of its unit ends it."""

    var key: String
    var gate: Gate
    var by_stop: Bool

    def __init__(out self, key: String, gate: Gate, by_stop: Bool):
        self.key = key.copy()
        self.gate = gate.copy()
        self.by_stop = by_stop


struct Stoppable(Copyable, Movable):
    """A parked launch that a stop of its unit ends."""

    var unit: String
    var gate: Gate

    def __init__(out self, unit: String, gate: Gate):
        self.unit = unit.copy()
        self.gate = gate.copy()


struct Times(Copyable, Movable):
    """How many of the stops of a service's units fail before they work."""

    var service: String
    var left: Int

    def __init__(out self, service: String, left: Int):
        self.service = service.copy()
        self.left = left


struct Fault(Copyable, Movable):
    """How the next additive run of a service goes wrong: a `FAULT_*` number."""

    var service: String
    var kind: Int

    def __init__(out self, service: String, kind: Int):
        self.service = service.copy()
        self.kind = kind


struct Effect(Copyable, Movable):
    """What an additive run does to the world while it runs, as the closure of `during_additive` did."""

    comptime NONE: Int = 0
    comptime MARK: Int = 1
    """A mark `hook <step>` in the placed log."""
    comptime ADVANCE: Int = 2
    """The clock moves past the bound of a run of `service`."""
    comptime REPLACE_PARAMS: Int = 3
    """The params file is removed and a directory is made in its place."""
    comptime CURRENT_MARK: Int = 4
    """A mark `boot <step> current=<where the link `path` points>`."""
    comptime SWAP_FILE_FOR_DIR: Int = 5
    """The file `path` is removed and a directory is made in its place."""

    var kind: Int
    var service: String
    var path: String
    var log: Optional[Log]
    var clock: Optional[TestClock]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.service = String()
        self.path = String()
        self.log = Optional[Log]()
        self.clock = Optional[TestClock]()


struct LauncherState(Movable):
    """Everything a launcher keeps, behind one lock."""

    var lock: SpinMutex
    var exits: List[Script]
    """Per `<service>:<step>`."""
    var additive: List[Script]
    """Per service."""
    var faults: List[Fault]
    var effect: Effect
    var additive_ran: List[AdditiveRan]
    var log: Optional[Notes]
    var holds: List[Hold]
    var additive_holds: List[Hold]
    var runs: List[Ran]
    var stops: List[String]
    var failing_stops: List[String]
    var failing_times: List[Times]
    var stoppable: List[Stoppable]
    var losses: List[String]
    var stop_seen: List[Notice[String]]
    var running: Int
    var most_running: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.exits = List[Script]()
        self.additive = List[Script]()
        self.faults = List[Fault]()
        self.effect = Effect(Effect.NONE)
        self.additive_ran = List[AdditiveRan]()
        self.log = Optional[Notes]()
        self.holds = List[Hold]()
        self.additive_holds = List[Hold]()
        self.runs = List[Ran]()
        self.stops = List[String]()
        self.failing_stops = List[String]()
        self.failing_times = List[Times]()
        self.stoppable = List[Stoppable]()
        self.losses = List[String]()
        self.stop_seen = List[Notice[String]]()
        self.running = 0
        self.most_running = 0


def step_key(service: String, step: Step) -> String:
    """The key of a step's script: `<service>:<step>`."""
    return service + ":" + String(step.name())


def script_slot(mut scripts: List[Script], key: String) -> Int:
    """The index of the script of `key`, made empty when there is none."""
    for i in range(len(scripts)):
        if scripts[i].key == key:
            return i
    scripts.append(Script(key))
    return len(scripts) - 1


def next_code(mut scripts: List[Script], key: String) -> Int:
    """The next scripted exit code of `key`, 0 when there is none."""
    for i in range(len(scripts)):
        if scripts[i].key == key and len(scripts[i].codes) > 0:
            return scripts[i].codes.pop(0)
    return 0


def next_line(mut scripts: List[Script], key: String) -> Optional[String]:
    """The next scripted last line of `key`, if there is one."""
    for i in range(len(scripts)):
        if scripts[i].key == key and len(scripts[i].lines) > 0:
            return Optional[String](scripts[i].lines.pop(0))
    return None


def take_hold(mut holds: List[Hold], key: String) -> Optional[Hold]:
    """The hold of `key`, taken out of the list."""
    for i in range(len(holds)):
        if holds[i].key == key:
            return Optional[Hold](holds.pop(i))
    return None


def step_of(token: String) -> Optional[Step]:
    """The `Step` whose word is `token`, if it is one."""
    var all = [Step.PREPARE, Step.CUTOVER, Step.VERIFY, Step.ROLLBACK, Step.CLEANUP, Step.UNINSTALL, Step.DRAIN, Step.RESUME]
    for i in range(len(all)):
        if String(all[i].name()) == token:
            return Optional[Step](all[i])
    return None


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def text_of(bytes: List[UInt8]) -> String:
    """`String::from_utf8_lossy`."""
    return String(from_utf8_lossy=Span(bytes))


def run_effect(effect: Effect, call: AdditiveCall) raises LaunchError:
    """What the run does to the world, as the test's closure did."""
    if effect.kind == Effect.MARK:
        effect.log.value().push(Event.mark("hook " + call.step))
    elif effect.kind == Effect.ADVANCE:
        if call.service == effect.service:
            if call.bound.is_unbounded:
                raise LaunchError.launcher("an uninstall is bounded, got " + String(call.bound))
            effect.clock.value().advance(call.bound.secs + 1)
    elif effect.kind == Effect.REPLACE_PARAMS:
        try:
            unlink(call.params)
            mkdir_p(call.params + "/held")
        except e:
            raise LaunchError.launcher("the params file could not be replaced: " + String(e))
    elif effect.kind == Effect.SWAP_FILE_FOR_DIR:
        try:
            unlink(effect.path)
            mkdir_p(effect.path + "/inside")
        except e:
            raise LaunchError.launcher(effect.path + " could not be replaced: " + String(e))
    elif effect.kind == Effect.CURRENT_MARK:
        var at = String()
        try:
            at = readlink(effect.path)
        except:
            pass
        effect.log.value().push(Event.mark("boot " + call.step + " current=" + at))


# ---- the steps of `run`, `run_additive` and `stop` that touch the state ----


def begin_run(state: ArcPointer[LauncherState], call: StepCall) -> Optional[Hold]:
    """Notes the run, counts it as under way and takes the hold the test put on it."""
    state[].lock.lock()
    state[].runs.append(Ran(call))
    state[].running += 1
    if state[].running > state[].most_running:
        state[].most_running = state[].running
    var hold = take_hold(state[].holds, step_key(call.service, call.invocation.step))
    state[].lock.unlock()
    return hold^


def park_run(state: ArcPointer[LauncherState], call: StepCall, held: Hold):
    """Parks the launch at its gate; a hold a stop ends can be stopped while it waits."""
    if held.by_stop:
        state[].lock.lock()
        state[].stoppable.append(Stoppable(call.unit, held.gate))
        state[].lock.unlock()
    held.gate.park()
    if held.by_stop:
        state[].lock.lock()
        var kept = List[Stoppable]()
        for i in range(len(state[].stoppable)):
            if state[].stoppable[i].unit != call.unit:
                kept.append(state[].stoppable[i].copy())
        state[].stoppable = kept^
        state[].lock.unlock()


def take_lost(state: ArcPointer[LauncherState], call: StepCall) -> Bool:
    """Whether the test said this run is lost (once)."""
    var key = step_key(call.service, call.invocation.step)
    state[].lock.lock()
    var lost = False
    for i in range(len(state[].losses)):
        if state[].losses[i] == key:
            _ = state[].losses.pop(i)
            lost = True
            break
    state[].lock.unlock()
    return lost


def scripted_exit(state: ArcPointer[LauncherState], call: StepCall) -> StepExit:
    """The next scripted end of the step: its exit code (0 when none) and last line."""
    var key = step_key(call.service, call.invocation.step)
    state[].lock.lock()
    var code = next_code(state[].exits, key)
    var line = next_line(state[].exits, key)
    state[].lock.unlock()
    return StepExit(Optional[Int](code), line^, List[String]())


def end_run(state: ArcPointer[LauncherState]):
    """The run is no longer under way."""
    state[].lock.lock()
    state[].running -= 1
    state[].lock.unlock()


struct AdditiveStart(Movable):
    """What an additive run found when it started: the hold on it and the effect it has."""

    var hold: Optional[Hold]
    var effect: Effect

    def __init__(out self, var hold: Optional[Hold], var effect: Effect):
        self.hold = hold^
        self.effect = effect^


def begin_additive(state: ArcPointer[LauncherState], call: AdditiveCall, params: String) -> AdditiveStart:
    """Notes the additive run (with its params text), takes the hold on it, and copies the effect it has."""
    state[].lock.lock()
    state[].additive_ran.append(AdditiveRan(call, params))
    var hold = take_hold(state[].additive_holds, call.service)
    var effect = state[].effect.copy()
    state[].lock.unlock()
    return AdditiveStart(hold^, effect^)


struct AdditiveScript(Movable):
    """The scripted end of an additive run: its exit code and last line, and the fault, `-1` for none."""

    var code: Int
    var line: Optional[String]
    var fault: Int

    def __init__(out self, code: Int, var line: Optional[String], fault: Int):
        self.code = code
        self.line = line^
        self.fault = fault


def additive_script(state: ArcPointer[LauncherState], service: String) -> AdditiveScript:
    """The next scripted exit code, last line and fault (taken) of an additive step of `service`."""
    state[].lock.lock()
    var code = next_code(state[].additive, service)
    var line = next_line(state[].additive, service)
    var fault = -1
    for i in range(len(state[].faults)):
        if state[].faults[i].service == service:
            fault = state[].faults.pop(i).kind
            break
    state[].lock.unlock()
    return AdditiveScript(code, line^, fault)


struct StopOutcome(Movable):
    """What a stop of a unit does: it fails, or it works and may end a parked launch."""

    var fails: Bool
    var held: Optional[Gate]

    def __init__(out self, fails: Bool, var held: Optional[Gate]):
        self.fails = fails
        self.held = held^


def begin_stop(state: ArcPointer[LauncherState], unit: String) -> List[Notice[String]]:
    """Notes the stop and gives the notices of the signals waiting for stops."""
    state[].lock.lock()
    state[].stops.append(unit.copy())
    var seen = state[].stop_seen.copy()
    state[].lock.unlock()
    return seen^


def stop_outcome(state: ArcPointer[LauncherState], unit: String) -> StopOutcome:
    """Whether the stop of `unit` fails (always, or while a count of failures lasts) and, when it works, the parked launch of
    the unit it ends."""
    state[].lock.lock()
    var fails = False
    for i in range(len(state[].failing_stops)):
        if unit.startswith("updater-" + state[].failing_stops[i] + "-"):
            fails = True
    if not fails:
        for i in range(len(state[].failing_times)):
            if state[].failing_times[i].left > 0 and unit.startswith("updater-" + state[].failing_times[i].service + "-"):
                state[].failing_times[i].left -= 1
                fails = True
                break
    var held = Optional[Gate]()
    if not fails:
        for i in range(len(state[].stoppable)):
            if state[].stoppable[i].unit == unit:
                held = Optional[Gate](state[].stoppable.pop(i).gate.copy())
                break
    state[].lock.unlock()
    return StopOutcome(fails, held^)


struct LaunchCount(Copyable, Movable):
    """How many times a step was launched for a service, read when `count` is called: a handle on the launcher's run log that
    a prune (which cannot be generic over the launcher) can note."""

    var _state: ArcPointer[LauncherState]
    var _service: String
    var _step: Step

    def __init__(out self, state: ArcPointer[LauncherState], service: String, step: Step):
        self._state = state.copy()
        self._service = service.copy()
        self._step = step

    def count(self) -> Int:
        """The launches so far."""
        self._state[].lock.lock()
        var n = 0
        for i in range(len(self._state[].runs)):
            if self._state[].runs[i].service == self._service and self._state[].runs[i].step == self._step:
                n += 1
        self._state[].lock.unlock()
        return n
