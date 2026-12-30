# =============================================================================
# runs.mojo -- what the daemon keeps of maintenance turns while it runs: the one sequencer's hold, the drain deadline's clock, the crash seam.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_run.rs lines 57-170 (the module's comment on the sequence, durability, the
# reboot and one turn at a time is kept with `drive`): `PARAMS_FILE`, `ALERT_MAINTENANCE_STOPPED`, `MaintenanceRuns` (which turn a
# sequencer runs now, the wall clock a drain's deadline is told in, the crash gate of the tests, the last refusal), `RunHold`,
# `params_path` and `Driven` (where a run of the sequencer stopped). `Driven.reply` stays in the daemon package (it builds a `Reply`).
#
# Deviations from the Rust:
#   * `MaintenanceRuns` is a handle (`ArcPointer` + `SpinMutex`): a copy of the daemon's `Ctx` shares one hold, one crash gate, one
#     refusal, so a copy cannot hold the host twice; `set_crash_gate` and `set_unix_clock` therefore take `self`, not `mut self`;
#   * the clock is a `UnixSource` handle (system or manual), not a `dyn UnixClock`;
#   * `RunHold` has no `Drop`: it is ended by hand, `release(deinit self)`, as the last statement on every path (Mojo destroys a
#     value after its last use, which would let go of the host at once);
#   * `hold` raises `SequencerBusy` carrying the order id of the turn that holds the host (the Rust `Err(String)`);
#   * `Driven` is a struct with a `kind` Int and one constructor per variant (the pattern of `maintenance_machine`); its Debug-like
#     text is `Ended(Done)`, `Waiting(linux)`, `Stopped("why")`.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_steps._sys import join
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_store import MaintenanceStore
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.run_state import LastRefusal
from hostkeeper_daemon_maintenance.unix_source import UnixSource

comptime PARAMS_FILE: String = "maintain-params.json"
"""The file, beside the run record, that holds the run's parameters (the `maintain` order's fields as proto3 JSON)."""
comptime ALERT_MAINTENANCE_STOPPED: String = "maintenance_stopped"
"""The alert of a turn the sequencer could not carry on."""


struct SequencerBusy(Copyable, Equatable, Movable, Writable):
    """Why `hold` refused: another turn's sequencer runs."""

    var holder: String
    """The order id of the turn that holds the host."""

    def __init__(out self, holder: String):
        self.holder = holder.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.holder == other.holder

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.holder)


struct _RunsState(Movable):
    var lock: SpinMutex
    var running: Optional[String]
    var unix: UnixSource
    var crash: Optional[CrashGate]
    var refusals: LastRefusal

    def __init__(out self, unix: UnixSource):
        self.lock = SpinMutex()
        self.running = Optional[String]()
        self.unix = unix.copy()
        self.crash = Optional[CrashGate]()
        self.refusals = LastRefusal()


struct MaintenanceRuns(Copyable, Movable):
    """The daemon's maintenance state while it runs. A handle: copies share the hold, the clock, the crash gate and the refusal."""

    var _state: ArcPointer[_RunsState]

    def __init__(out self, unix: UnixSource):
        """No turn running; drain deadlines told in `unix`'s seconds; no crash gate; no refusal."""
        self._state = ArcPointer[_RunsState](_RunsState(unix))

    def refusals(self) -> LastRefusal:
        """The daemon's last refusal of a `maintain` order (shared with every copy)."""
        return self._state[].refusals.copy()

    def set_crash_gate(self, gate: CrashGate):
        """Every store made from now on stops where `gate` says."""
        self._state[].lock.lock()
        self._state[].crash = Optional[CrashGate](gate.copy())
        self._state[].lock.unlock()

    def set_unix_clock(self, unix: UnixSource):
        """Drain deadlines told in `unix`'s seconds from now on."""
        self._state[].lock.lock()
        self._state[].unix = unix.copy()
        self._state[].lock.unlock()

    def unix(self) -> UnixSource:
        """The wall clock of a drain's deadline."""
        self._state[].lock.lock()
        var out = self._state[].unix.copy()
        self._state[].lock.unlock()
        return out^

    def unix_secs(self) -> UInt64:
        """`unix().unix_secs()`."""
        return self.unix().unix_secs()

    def store(self, state_dir: String) -> MaintenanceStore:
        """The run record beside `state_dir` (`MaintenanceStore.beside`), with the crash gate when one was set; one store is made per run of the sequencer, so the gate counts that run's writes."""
        var store = MaintenanceStore.beside(state_dir)
        self._state[].lock.lock()
        var gate = self._state[].crash.copy()
        self._state[].lock.unlock()
        if gate:
            return store^.with_crash_gate(gate.value())
        return store^

    def holder(self) -> Optional[String]:
        """The order id of the turn a sequencer runs now, none when none."""
        self._state[].lock.lock()
        var out = self._state[].running.copy()
        self._state[].lock.unlock()
        return out^

    def hold(self, order_id: String) raises SequencerBusy -> RunHold:
        """Takes the host's one sequencer for the turn of `order_id`; refused with the holder's order id."""
        self._state[].lock.lock()
        if self._state[].running:
            var holder = self._state[].running.value().copy()
            self._state[].lock.unlock()
            raise SequencerBusy(holder)
        self._state[].running = Optional[String](order_id.copy())
        self._state[].lock.unlock()
        return RunHold(self.copy())

    def _clear(self):
        self._state[].lock.lock()
        self._state[].running = Optional[String]()
        self._state[].lock.unlock()


struct RunHold(Movable):
    """The hold of the host's one sequencer. Ended by hand."""

    var _runs: MaintenanceRuns

    def __init__(out self, var runs: MaintenanceRuns):
        """Holds nothing by itself: made by `MaintenanceRuns.hold` after the order id is set."""
        self._runs = runs^

    def release(deinit self):
        """Lets the host go: the next `hold` may succeed. The caller calls it as the last statement on every path."""
        self._runs._clear()


def params_path(dir: String) -> String:
    """`dir/maintain-params.json`."""
    return join(dir, String(PARAMS_FILE))


struct Driven(Copyable, Equatable, Movable, Writable):
    """Where a run of the sequencer stopped."""

    comptime ENDED: Int = 0
    comptime WAITING: Int = 1
    comptime STOPPED: Int = 2
    var kind: Int
    var ending: Ending
    """`ENDED`: how the turn ended (`Ending.done()` otherwise, unread)."""
    var waiting_for: RecordKind
    """`WAITING`: the kind whose reboot is under way (`RecordKind.linux()` otherwise, unread)."""
    var why: String
    """`STOPPED`: why, with the run named."""

    def __init__(out self, kind: Int, var ending: Ending, waiting_for: RecordKind, var why: String):
        self.kind = kind
        self.ending = ending^
        self.waiting_for = waiting_for
        self.why = why^

    @staticmethod
    def ended(var ending: Ending) -> Self:
        """The turn is over."""
        return Self(Self.ENDED, ending^, RecordKind.linux(), String())

    @staticmethod
    def waiting(kind: RecordKind) -> Self:
        """A kind's reboot is under way and the host still runs the boot it was asked in: nothing more runs in this boot."""
        return Self(Self.WAITING, Ending.done(), kind, String())

    @staticmethod
    def stopped(var why: String) -> Self:
        """The record could not be written or read, or an event did not fit it: the turn stays where the record is."""
        return Self(Self.STOPPED, Ending.done(), RecordKind.linux(), why^)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.ENDED:
            return self.ending == other.ending
        if self.kind == Self.WAITING:
            return self.waiting_for == other.waiting_for
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ENDED:
            writer.write("Ended(", self.ending, ")")
        elif self.kind == Self.WAITING:
            writer.write("Waiting(", self.waiting_for, ")")
        else:
            writer.write('Stopped("', self.why, '")')
