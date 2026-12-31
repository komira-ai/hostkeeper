# =============================================================================
# testing_drive.mojo -- what the tests of the sequencer stand on: a port that answers from a script and keeps what it was asked.
# =============================================================================
#
# New in the Mojo port (the Rust tests run the sequencer through the daemon's `Rig`): `FakePort` is a `RunPort` that answers each
# launch from a script (by the step's words, else in order, else `Outcome.ok()`), answers the boot id as told, and keeps every log
# line, alert and launch, so `drive` and `resume_at_start` are tested in this package alone. It is a handle: the test keeps one
# copy and hands another to the sequencer. Effects are data, not closures: `reboot_on_apply` makes the launch of a kind's `cutover`
# write that kind's reboot under way into the record on disk, as the hook does; `damage_record_on` makes the launch of a step
# overwrite the record with bytes that are not a record, as a disk fault under a running step would.
#
# Deviations from the API of the unit: `BOOT_A` (the boot id of a new port) is public, and `damage_record_on` is added to the
# effects.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from proto_codec import encode_json

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_steps._sys import write_atomic
from hostkeeper_steps.clock import BootId, BootIdError
from hostkeeper_steps.maintenance_machine import Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MAINTENANCE_RECORD_FILE, MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore

from hostkeeper_daemon_maintenance.drive import RunParams, RunPort
from hostkeeper_daemon_maintenance.hook_params import maintain_of
from hostkeeper_daemon_maintenance.runs import PARAMS_FILE

comptime BOOT_A: String = "boot-a"
"""The boot id a new `FakePort` answers."""

comptime GARBAGE: String = "garbage"
"""The bytes `damage_record_on` writes over the record."""


struct Launched(Copyable, Equatable, Movable, Writable):
    """One launch the port was asked for."""

    var dir: String
    var step: String
    """The step's Display (`stage`, `drain alpha`, `apply linux`, `check`, `resume alpha`)."""
    var run_id: String
    var order_try: UInt64
    var running: Bool
    """The record's `running` flag when the launch was asked (the record of the start is written first)."""
    var params_ok: Bool
    var params_error: String
    var params_run_id: String
    """The run id of the parameters read (empty when they did not read)."""
    var params_kinds: List[String]
    """The kinds of the parameters read, by word."""

    def __init__(
        out self,
        dir: String,
        step: String,
        run_id: String,
        order_try: UInt64,
        running: Bool,
        params_ok: Bool,
        params_error: String,
        params_run_id: String,
        var params_kinds: List[String],
    ):
        self.dir = dir.copy()
        self.step = step.copy()
        self.run_id = run_id.copy()
        self.order_try = order_try
        self.running = running
        self.params_ok = params_ok
        self.params_error = params_error.copy()
        self.params_run_id = params_run_id.copy()
        self.params_kinds = params_kinds^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.dir == other.dir
            and self.step == other.step
            and self.run_id == other.run_id
            and self.order_try == other.order_try
            and self.running == other.running
            and self.params_ok == other.params_ok
            and self.params_error == other.params_error
            and self.params_run_id == other.params_run_id
            and self.params_kinds == other.params_kinds
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.step, " (run ", self.run_id, ", try ", self.order_try, ", running ", self.running, ")")


struct _PortState(Movable):
    var lock: SpinMutex
    var outcomes: List[Outcome]
    var next: Int
    var answer_steps: List[String]
    var answer_outcomes: List[Outcome]
    var boot: BootId
    var lost: Optional[BootIdError]
    var reboot_kind: Optional[Int]
    var reboot_boot: Optional[BootId]
    var damage_steps: List[String]
    var launches: List[Launched]
    var logs: List[String]
    var alerts: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.outcomes = List[Outcome]()
        self.next = 0
        self.answer_steps = List[String]()
        self.answer_outcomes = List[Outcome]()
        self.boot = BootId(_checked=BOOT_A)
        self.lost = Optional[BootIdError]()
        self.reboot_kind = Optional[Int]()
        self.reboot_boot = Optional[BootId]()
        self.damage_steps = List[String]()
        self.launches = List[Launched]()
        self.logs = List[String]()
        self.alerts = List[String]()


struct FakePort(RunPort, Copyable, Movable):
    """A `RunPort` that answers from a script and keeps what it was asked. A handle: copies share one state."""

    var _state: ArcPointer[_PortState]

    def __init__(out self):
        """Boot id `BOOT_A`, every launch ends `Outcome.ok()`, nothing kept."""
        self._state = ArcPointer[_PortState](_PortState())

    def script(self, var outcomes: List[Outcome]):
        """The outcomes of the next launches, in order (those not answered by `answer`); after the list, `Outcome.ok()`."""
        self._state[].lock.lock()
        self._state[].outcomes = outcomes^
        self._state[].next = 0
        self._state[].lock.unlock()

    def answer(self, step: String, var outcome: Outcome):
        """Every launch whose step Display is `step` ends `outcome` (consulted before `script`)."""
        self._state[].lock.lock()
        self._state[].answer_steps.append(step.copy())
        self._state[].answer_outcomes.append(outcome^)
        self._state[].lock.unlock()

    def boot(self, id: BootId):
        """The boot id from now on."""
        self._state[].lock.lock()
        self._state[].boot = id.copy()
        self._state[].lost = Optional[BootIdError]()
        self._state[].lock.unlock()

    def lose_boot_id(self, var error: BootIdError):
        """The boot id cannot be read from now on (`error`)."""
        self._state[].lock.lock()
        self._state[].lost = Optional[BootIdError](error^)
        self._state[].lock.unlock()

    def reboot_on_apply(self, kind: RecordKind, boot: BootId):
        """A launch of `Launch.apply(kind)` writes `kind`'s reboot under way (`boot`) into the record in the launch's `dir`, as the hook does, before it ends."""
        self._state[].lock.lock()
        self._state[].reboot_kind = Optional[Int](kind.ordinal)
        self._state[].reboot_boot = Optional[BootId](boot.copy())
        self._state[].lock.unlock()

    def damage_record_on(self, step: String):
        """A launch whose step Display is `step` overwrites the record in the launch's `dir` with `GARBAGE`, before it ends."""
        self._state[].lock.lock()
        self._state[].damage_steps.append(step.copy())
        self._state[].lock.unlock()

    def launches(self) -> List[Launched]:
        """Every launch asked, in order."""
        self._state[].lock.lock()
        var out = self._state[].launches.copy()
        self._state[].lock.unlock()
        return out^

    def steps(self) -> List[String]:
        """The Display of every step launched, in order."""
        self._state[].lock.lock()
        var out = List[String]()
        for i in range(len(self._state[].launches)):
            out.append(self._state[].launches[i].step.copy())
        self._state[].lock.unlock()
        return out^

    def logs(self) -> List[String]:
        """Every log line, in order."""
        self._state[].lock.lock()
        var out = self._state[].logs.copy()
        self._state[].lock.unlock()
        return out^

    def alerts(self) -> List[String]:
        """Every alert as `<alert> <detail>`, in order."""
        self._state[].lock.lock()
        var out = self._state[].alerts.copy()
        self._state[].lock.unlock()
        return out^

    def boot_id(self) raises BootIdError -> BootId:
        self._state[].lock.lock()
        var lost = self._state[].lost.copy()
        var now = self._state[].boot.copy()
        self._state[].lock.unlock()
        if lost:
            raise lost.value().copy()
        return now^

    def log(self, line: String):
        self._state[].lock.lock()
        self._state[].logs.append(line.copy())
        self._state[].lock.unlock()

    def alert(self, alert: String, detail: String):
        self._state[].lock.lock()
        self._state[].alerts.append(alert + " " + detail)
        self._state[].lock.unlock()

    def launch(self, dir: String, record: MaintenanceRecord, step: Launch, params: RunParams) -> Outcome:
        var display = String(step)
        var run_id = String()
        var kinds = List[String]()
        if params.params:
            run_id = params.params.value().run_id()
            var held = params.params.value().kinds()
            for i in range(len(held)):
                kinds.append(held[i].name())
        var seen = Launched(
            dir, display, record.run_id, record.order_try, record.running, params.is_ok(), params.error, run_id, kinds^
        )
        self._state[].lock.lock()
        self._state[].launches.append(seen^)
        var outcome = Outcome.ok()
        var answered = False
        for i in range(len(self._state[].answer_steps)):
            if self._state[].answer_steps[i] == display:
                outcome = self._state[].answer_outcomes[i].copy()
                answered = True
                break
        if not answered and self._state[].next < len(self._state[].outcomes):
            outcome = self._state[].outcomes[self._state[].next].copy()
            self._state[].next += 1
        var reboot_kind = self._state[].reboot_kind.copy()
        var reboot_boot = self._state[].reboot_boot.copy()
        var damaged = False
        for i in range(len(self._state[].damage_steps)):
            if self._state[].damage_steps[i] == display:
                damaged = True
        self._state[].lock.unlock()
        if reboot_kind and reboot_boot and step.kind == Launch.APPLY and step.apply_kind.ordinal == reboot_kind.value():
            _write_reboot(dir, step.apply_kind, reboot_boot.value())
        if damaged:
            var bytes = String(GARBAGE)
            try:
                write_atomic(dir, MAINTENANCE_RECORD_FILE, bytes.as_bytes())
            except:
                pass
        return outcome^


def _write_reboot(dir: String, kind: RecordKind, boot: BootId):
    """The reboot of `kind` under way, as the hook's `cutover` writes it into the record in `dir`."""
    try:
        var store = MaintenanceStore(dir)
        var loaded = store.load()
        if loaded.kind != MaintenanceLoaded.CURRENT:
            return
        var held = loaded.record.take()
        for i in range(len(held.kinds)):
            if held.kinds[i].kind == kind:
                held.kinds[i].reboot_under_way = Optional[BootId](boot.copy())
        store.save(held)
    except:
        pass


def _kind_words(record: MaintenanceRecord) -> List[MaintenanceKind]:
    """The wire's kinds of the record's kinds, in the record's order (the record's ordinal 0..5 is the wire's 1..6)."""
    var out = List[MaintenanceKind]()
    for i in range(len(record.kinds)):
        out.append(MaintenanceKind(record.kinds[i].kind.ordinal + 1))
    return out^


def write_params(dir: String, run_id: String, kinds: List[MaintenanceKind]) raises -> None:
    """Writes `PARAMS_FILE` in `dir` with the proto3 JSON of `maintain_of(run_id, kinds)` (`write_atomic`); raises the IoError's text."""
    var text = encode_json(maintain_of(run_id, kinds))
    try:
        write_atomic(dir, PARAMS_FILE, text.as_bytes())
    except e:
        raise Error(String(e))


def seed(dir: String, var record: MaintenanceRecord) raises -> MaintenanceStore:
    """A store in `dir` (made by the caller) with `record` saved and its run's parameters written (`write_params` over the record's kinds); the ungated store is returned."""
    var store = MaintenanceStore(dir)
    try:
        store.save(record)
    except e:
        raise Error(String(e))
    write_params(dir, record.run_id, _kind_words(record))
    return store^
