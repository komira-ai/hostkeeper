# =============================================================================
# drive.mojo -- the sequencer of a host's maintenance turn: from step to step, the record written before each launch and after each end.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_run.rs lines 1-29 (its comment) and 203-408 (`drive`, `launched`, `after`,
# `rebooted_already`, `reboot_written`, `read_params`, `stopped`, `load`, `unfinished`, `resume_at_start`, `resumable`,
# `ask_reboot_again`). The sequence: 1 stage (the hook's `prepare`); 2 drain (each planned service's `drain`, in the record's order);
# 3 apply (the hook's `cutover`, once per kind, with the parameters of that one kind); 4 check (`verify`); 5 put back (each drained
# service's `resume`, in reverse); 6 done. Which step is next and what a step's end means are the record's rules (`transition`).
# Durability: the record is written, fsynced, before each step is launched and again when it ends, so a crash, a reboot or a
# restart as a newer release resumes the turn from it: a step launched and not ended is launched again. The run's parameters are
# kept beside the record in `PARAMS_FILE`, written before the record of a new turn. The reboot: the hook's `cutover` of a kind that
# reboots writes the reboot under way into the record, with the boot id, before it asks for it; the sequencer reads that when the
# step ends (`Event.reboot_under_way`) and waits. One sequencer per host (`MaintenanceRuns.hold`); a halted turn moves only by an
# operator's order, whose verb lives in the daemon package.
#
# Deviations from the Rust:
#   * the sequencer is generic over `RunPort` (boot id, log, alert, launch): the daemon package implements it over its `Ctx`
#     (`launch` is its `maintenance_launch.run`), the tests over `FakePort`; so the sequencer is tested here, below the daemon;
#   * `launch` also receives the run's parameters as `RunParams` (the Rust passes `&Result<MaintainParams, String>`): `drive` reads
#     them once;
#   * `resume_at_start` takes the `MaintenanceRuns` handle and the state directory in place of the `Ctx`; the host's hold is released
#     by hand as the last statement on every path;
#   * `after` takes a `List[Event]`; errors are `raises String` (the Rust `Result<_, String>`);
#   * `read_params` words: a source that does not read is `the run's parameters <path>: <why>` (`FileInput` names the path in the
#     text of every failure, not only of the open), any other refusal `the run's parameters: <error>`.
# =============================================================================

from hostkeeper_steps.clock import BootId, BootIdError
from hostkeeper_steps.maintenance_machine import Action, Event, Launch, Outcome, Turn, next_action, transition
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceRecordError, MaintenanceStore

from hostkeeper_daemon_maintenance.hook_input import FileInput
from hostkeeper_daemon_maintenance.hook_params import MaintainParams, ParamsError
from hostkeeper_daemon_maintenance.runs import (
    ALERT_MAINTENANCE_STOPPED,
    Driven,
    MaintenanceRuns,
    RunHold,
    params_path,
)


struct RunParams(Copyable, Movable):
    """The run's parameters as `drive` read them: the `MaintainParams`, or the words of why they do not read (the Rust `Result<MaintainParams, String>`)."""

    var params: Optional[MaintainParams]
    var error: String
    """Why they do not read, when `params` is none."""

    def __init__(out self, var params: Optional[MaintainParams], var error: String):
        self.params = params^
        self.error = error^

    @staticmethod
    def of(var params: MaintainParams) -> Self:
        return Self(Optional[MaintainParams](params^), String())

    @staticmethod
    def failed(var error: String) -> Self:
        return Self(Optional[MaintainParams](), error^)

    def is_ok(self) -> Bool:
        return Bool(self.params)


trait RunPort(Copyable, Deinitable, Movable):
    """What the sequencer needs of the daemon: the host's boot id, its log and alerts, and the launch of one step."""

    def boot_id(self) raises BootIdError -> BootId:
        """The host's boot id, or why it cannot be read (the turn then waits for its reboot)."""
        ...

    def log(self, line: String):
        """One log line (the daemon adds its prefix)."""
        ...

    def alert(self, alert: String, detail: String):
        """An alert `alert` (a token) with `detail`."""
        ...

    def launch(self, dir: String, record: MaintenanceRecord, step: Launch, params: RunParams) -> Outcome:
        """Launches `step` of the turn `record` (the record of its start already written) and waits for its end; every failure is an `Outcome`. `dir` is the run record's directory."""
        ...


def read_params(dir: String) -> RunParams:
    """The run's parameters kept beside the record in `dir` (`PARAMS_FILE`), read within `MAX_PARAMS_BYTES`."""
    var params: MaintainParams
    try:
        params = MaintainParams.read[FileInput](FileInput(params_path(dir)))
    except e:
        if e.kind == ParamsError.READ:
            return RunParams.failed("the run's parameters " + e.text)
        return RunParams.failed("the run's parameters: " + String(e))
    return RunParams.of(params^)


def after(record: MaintenanceRecord, events: List[Event]) raises String -> MaintenanceRecord:
    """`record` after each of `events` in turn; the first that does not fit it is refused with `TransitionError`'s text."""
    var current = record.copy()
    for i in range(len(events)):
        try:
            var turn = transition(current, events[i].copy())
            current = turn.record.copy()
        except e:
            raise String(e)
    return current^


def rebooted_already(record: MaintenanceRecord) raises String -> MaintenanceRecord:
    """A record that just applied a kind by the reboot the host came back from: when the next kind is `reboot`, applied too, in the same write, without a launch."""
    if next_action(record) != Action.launching(Launch.apply(RecordKind.reboot())):
        return record.copy()
    var events = List[Event]()
    events.append(Event.started())
    events.append(Event.ended(Outcome.ok()))
    return after(record, events)


def reboot_written(store: MaintenanceStore, kind: RecordKind) -> Optional[BootId]:
    """The boot id the hook's `cutover` wrote as `kind`'s reboot under way, read from the record on disk; none when it wrote none or the record does not read."""
    try:
        var loaded = store.load()
        if loaded.kind == MaintenanceLoaded.CURRENT:
            for i in range(len(loaded.record.value().kinds)):
                if loaded.record.value().kinds[i].kind == kind:
                    return loaded.record.value().kinds[i].reboot_under_way.copy()
    except:
        pass
    return None


def load(store: MaintenanceStore) raises MaintenanceRecordError -> Optional[MaintenanceRecord]:
    """What the record holds for a start or an order: a record, or none when absent; a newer schema is `MaintenanceRecordError.newer`."""
    var loaded = store.load()
    if loaded.kind == MaintenanceLoaded.ABSENT:
        return None
    if loaded.kind == MaintenanceLoaded.CURRENT:
        return loaded.record.copy()
    raise MaintenanceRecordError.newer(loaded.schema)


def unfinished(record: MaintenanceRecord) -> Bool:
    """Whether the turn has not ended: it launches a step or waits for a reboot (a halted turn has ended for the sequencer)."""
    return next_action(record).kind != Action.END


def _stopped[P: RunPort](port: P, record: MaintenanceRecord, why: String) -> Driven:
    """The turn could not go on: an alert, and the record stays where it is."""
    var said = "maintenance run " + record.run_id + ": " + why
    port.alert(String(ALERT_MAINTENANCE_STOPPED), said)
    return Driven.stopped(said^)


def launched[
    P: RunPort
](
    port: P, store: MaintenanceStore, record: MaintenanceRecord, step: Launch, params: RunParams
) raises String -> MaintenanceRecord:
    """Launches `step` of `record`: the record of its start written first, then the step, then the record after its end (unsaved: the caller writes it)."""
    var begin = List[Event]()
    begin.append(Event.started())
    var started = after(record, begin)
    try:
        store.save(started)
    except e:
        raise String(e)
    port.log("maintenance run " + started.run_id + ": " + String(step))
    var outcome = port.launch(store.dir(), started, step, params)
    # The hook's `cutover` of a kind that reboots wrote the reboot under way in the record.
    var reboot = Optional[BootId]()
    if step.kind == Launch.APPLY:
        reboot = reboot_written(store, step.apply_kind)
    var events = List[Event]()
    if reboot:
        events.append(Event.reboot_under_way(reboot.take()))
    events.append(Event.ended(outcome^))
    return after(started, events)


def drive[P: RunPort](port: P, store: MaintenanceStore, var record: MaintenanceRecord) -> Driven:
    """Runs the turn of `record` from where it stands to its end or a wait for a reboot, writing the record to `store` before each launch and after each end; the caller holds the host's sequencer."""
    var params = read_params(store.dir())
    while True:
        var action = next_action(record)
        if action.kind == Action.END:
            return Driven.ended(action.ending.copy())
        var moved: MaintenanceRecord
        if action.kind == Action.WAIT:
            var kind = action.wait_kind
            var boot: BootId
            try:
                boot = port.boot_id()
            except err:
                # Unknown: whether the reboot happened cannot be told, so the turn waits.
                port.log("maintenance run " + record.run_id + ": waits for the reboot of " + String(kind) + ": " + String(err))
                return Driven.waiting(kind)
            var turn: Turn
            try:
                turn = transition(record, Event.boot_id_read(boot^))
            except err:
                return _stopped[P](port, record, String(err))
            if turn.action.kind == Action.WAIT:
                return Driven.waiting(kind)
            port.log("maintenance run " + record.run_id + ": the host came back from the reboot of " + String(kind))
            try:
                moved = rebooted_already(turn.record)
            except why:
                return _stopped[P](port, record, why)
        else:
            try:
                moved = launched[P](port, store, record, action.launch, params)
            except why:
                return _stopped[P](port, record, why)
        try:
            store.save(moved)
        except err:
            return _stopped[P](port, moved, String(err))
        record = moved^
    return Driven.stopped(String())


def resumable[P: RunPort](port: P, store: MaintenanceStore) -> Optional[MaintenanceRecord]:
    """The unfinished turn of the record; none for none, an ended one, or a record that does not read (logged)."""
    try:
        var held = load(store)
        if Bool(held) and unfinished(held.value()):
            return held^
        return None
    except err:
        port.log("maintenance run record not resumed: " + String(err))
        return None


def ask_reboot_again[P: RunPort](port: P, store: MaintenanceStore, record: MaintenanceRecord):
    """When `record` waits for a reboot asked in the boot the host still runs: launches that kind's cutover once more (record unchanged) and logs what it came to."""
    var action = next_action(record)
    if action.kind != Action.WAIT:
        return
    var kind = action.wait_kind
    var now = Optional[BootId]()
    try:
        now = Optional[BootId](port.boot_id())
    except:
        pass
    if not now:
        return
    var same = False
    for i in range(len(record.kinds)):
        if record.kinds[i].kind == kind and Bool(record.kinds[i].reboot_under_way):
            if record.kinds[i].reboot_under_way.value() == now.value():
                same = True
    if not same:
        return
    var params = read_params(store.dir())
    var outcome = port.launch(store.dir(), record, Launch.apply(kind), params)
    port.log(
        "maintenance run "
        + record.run_id
        + ": the host still runs the boot the reboot of "
        + String(kind)
        + " was asked in; its cutover asked again: "
        + String(outcome)
    )


def resume_at_start[P: RunPort](port: P, runs: MaintenanceRuns, state_dir: String) -> Optional[Driven]:
    """The turn the record holds, resumed from where it stands on this thread; none for no record, an ended turn, a record that does not read (logged `maintenance run record not resumed: <err>`) or a sequencer already running; the record is read again once the host is held; the hold is released after the drive."""
    var store = runs.store(state_dir)
    var first = resumable[P](port, store)
    if not first:
        return None
    var hold: RunHold
    try:
        hold = runs.hold(first.value().order_id)
    except:
        return None
    var held = resumable[P](port, store)
    if not held:
        hold^.release()
        return None
    var record = held.take()
    port.log("maintenance run " + record.run_id + ": resumed at " + String(next_action(record)))
    ask_reboot_again[P](port, store, record)
    var driven = drive[P](port, store, record^)
    hold^.release()
    return Optional[Driven](driven^)
