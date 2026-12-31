# =============================================================================
# run_state.mojo -- the run state of a host's maintenance report: what the run record says, in the wire's words.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_state.rs (lines 1-246): `on_demand_of`, `LastRefusal`, `last_probe`,
# `run_state`, `wire_kind`, the cuts to the wire's bounds, and `RunReported` (the maintenance source of the heartbeat with the run
# state of the record beside the state directory, read at every report). The step is the one the record's next action stands at,
# so a record read after a crash reads as the step it resumes; the reason is cut to `MAX_HALTED_REASON` at a character's boundary.
#
# Deviations from the Rust:
#   * `on_demand_of` takes `is_mac: Bool` (the Rust takes `PlatformKind`, which lives above this package); the Mac arm is data and
#     is tested, and the Mac's collectors are `collectors_mac`'s;
#   * `LastRefusal` and `RunReported`'s `seen` are handles (`ArcPointer` + `SpinMutex`): copies share the refusal kept, as the
#     Rust's `Arc<LastRefusal>` does; `LastRefusal.answered` takes an `Optional[RefusalText]` where the Rust takes
#     `Option<(&str, &str)>`;
#   * `MaintenanceSource` and `LookAgain` are `look_ports` traits (hostkeeper_link is step H18); the impl of `LookAgain` for the
#     facts is `MaintenanceFacts`'s own, not here;
#   * the report is built from `facts.report()` by setting `run`, `probe`, `on_demand` and `refused` on it (the Rust struct update);
#   * `cut` and `bounded` count bytes and step back over UTF-8 continuation bytes (the Rust `is_char_boundary`).
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_proto.agent_maintenance import (
    MaintainRefusal,
    MaintenanceKind,
    MaintenanceProbe,
    MaintenanceReport,
    MaintenanceRunState,
    MaintenanceStep,
)
from hostkeeper_steps._sys import join
from hostkeeper_steps.maintenance_machine import Action, Ending, Launch, next_action
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MaintenanceRecord
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore

from hostkeeper_daemon_maintenance.collect_proto import new_report
from hostkeeper_daemon_maintenance.look_ports import LookAgain, MaintenanceSource
from hostkeeper_daemon_maintenance.probe_file import PROBE_FILE, read_probe
from hostkeeper_daemon_maintenance.report_bounds import (
    MAX_HALTED_REASON,
    MAX_REFUSAL,
    MAX_REFUSAL_DETAIL,
    MAX_RUN_ID,
    check_report,
)


def on_demand_of(is_mac: Bool) -> List[MaintenanceKind]:
    """The kinds a daemon runs only when a run names them: `[Probe, Repair]` on a Mac, `[Repair]` on every other platform."""
    var out = List[MaintenanceKind]()
    if is_mac:
        out.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE))
    out.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR))
    return out^


struct RefusalText(Copyable, Equatable, Movable, Writable):
    """The token and detail of one refusal of a `maintain` order, as `LastRefusal.answered` is given them."""

    var refusal: String
    """The refusal's token (`busy`, `stale_try`, ...)."""
    var detail: String

    def __init__(out self, refusal: String, detail: String):
        self.refusal = refusal.copy()
        self.detail = detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.refusal == other.refusal and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.refusal, ": ", self.detail)


def cut(text: String, max: Int) -> String:
    """`text` cut to at most `max` bytes, at the last character boundary that fits."""
    var bytes = text.as_bytes()
    var end = len(bytes)
    if max < end:
        end = max
    if end < 0:
        end = 0
    while end > 0 and end < len(bytes) and (bytes[end] & UInt8(0xC0)) == UInt8(0x80):
        end -= 1
    return String(text[byte=:end])


def bounded(text: String) -> String:
    """`text` cut to at most `MAX_HALTED_REASON` bytes at a character boundary."""
    return cut(text, MAX_HALTED_REASON)


struct _Refused(Movable):
    var lock: SpinMutex
    var refused: Optional[MaintainRefusal]

    def __init__(out self):
        self.lock = SpinMutex()
        self.refused = Optional[MaintainRefusal]()


struct LastRefusal(Copyable, Movable):
    """The daemon's last refusal of a `maintain` order, kept in memory for the report's `refused`. A handle: copies share it."""

    var _state: ArcPointer[_Refused]

    def __init__(out self):
        """Nothing kept."""
        self._state = ArcPointer[_Refused](_Refused())

    def answered(self, run_id: String, order_id: String, order_try: UInt64, var refused: Optional[RefusalText]):
        """Notes the answer to an order: a refusal is kept in place of the one kept (ids cut to `MAX_RUN_ID`, token to `MAX_REFUSAL`, detail to `MAX_REFUSAL_DETAIL`); any other answer ends the one kept."""
        var kept = Optional[MaintainRefusal]()
        if refused:
            var text = refused.take()
            kept = Optional[MaintainRefusal](
                MaintainRefusal(
                    cut(run_id, MAX_RUN_ID),
                    cut(order_id, MAX_RUN_ID),
                    order_try,
                    cut(text.refusal, MAX_REFUSAL),
                    cut(text.detail, MAX_REFUSAL_DETAIL),
                )
            )
        self._state[].lock.lock()
        self._state[].refused = kept^
        self._state[].lock.unlock()

    def last(self) -> Optional[MaintainRefusal]:
        """The refusal kept, if any."""
        self._state[].lock.lock()
        var out = self._state[].refused.copy()
        self._state[].lock.unlock()
        return out^


def last_probe(dir: String) -> Optional[MaintenanceProbe]:
    """The probe the probe file in `dir` holds when it reads and keeps the report's bounds (`check_report` over a report holding it alone); none otherwise."""
    var probe: MaintenanceProbe
    try:
        probe = read_probe(join(dir, String(PROBE_FILE)))
    except:
        return None
    var alone = new_report()
    alone.probe = Optional[MaintenanceProbe](probe^)
    try:
        check_report(alone)
    except:
        return None
    return alone.probe.copy()


def wire_kind(kind: RecordKind) -> MaintenanceKind:
    """The wire's name of a record kind (`RecordKind` ordinal 0..5 is wire 1..6)."""
    return MaintenanceKind(kind.ordinal + 1)


def run_state(record: MaintenanceRecord) -> MaintenanceRunState:
    """The report's run state of `record`: run and order ids, the step of the record's next action, the kinds applied in order applied, the reason (cut by `bounded`) of a deferred or halted turn."""
    var action = next_action(record)
    var step = MaintenanceStep.MAINTENANCE_STEP_WAITING
    var reason = String()
    if action.kind == Action.LAUNCH:
        var kind = action.launch.kind
        if kind == Launch.STAGE:
            if record.running:
                step = MaintenanceStep.MAINTENANCE_STEP_STAGING
        elif kind == Launch.DRAIN:
            step = MaintenanceStep.MAINTENANCE_STEP_DRAINING
        elif kind == Launch.APPLY:
            step = MaintenanceStep.MAINTENANCE_STEP_APPLYING
        elif kind == Launch.CHECK:
            step = MaintenanceStep.MAINTENANCE_STEP_CHECKING
        else:
            step = MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK
    elif action.kind == Action.WAIT:
        step = MaintenanceStep.MAINTENANCE_STEP_REBOOTING
    elif action.ending.kind == Ending.DONE:
        step = MaintenanceStep.MAINTENANCE_STEP_DONE
    elif action.ending.kind == Ending.DEFERRED:
        step = MaintenanceStep.MAINTENANCE_STEP_DEFERRED
        reason = bounded(action.ending.reason)
    else:
        step = MaintenanceStep.MAINTENANCE_STEP_HALTED
        reason = bounded(action.ending.reason)
    var applied = List[MaintenanceKind]()
    for i in range(len(record.kinds)):
        if record.kinds[i].applied:
            applied.append(wire_kind(record.kinds[i].kind))
    return MaintenanceRunState(record.run_id, record.order_id, MaintenanceStep(step), applied^, reason)


def _ended(run: MaintenanceRunState) -> Bool:
    """Whether the run state is of a turn done or deferred."""
    return (
        run.step.value == MaintenanceStep.MAINTENANCE_STEP_DONE
        or run.step.value == MaintenanceStep.MAINTENANCE_STEP_DEFERRED
    )


struct _Seen(Movable):
    var lock: SpinMutex
    var order_id: Optional[String]
    var step: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.order_id = Optional[String]()
        self.step = 0


struct RunReported[F: MaintenanceSource & LookAgain](MaintenanceSource, Copyable, Movable):
    """The maintenance report of the heartbeat: the facts' report plus the run state of the record beside the state directory, read at every report. A handle in its `seen` state."""

    var facts: Self.F
    var state_dir: String
    var on_demand: List[MaintenanceKind]
    var seen: ArcPointer[_Seen]
    var refusals: Optional[LastRefusal]

    def __init__(out self, var facts: Self.F, state_dir: String, var on_demand: List[MaintenanceKind]):
        """`facts`' report with the run state of the record beside `state_dir` (`MaintenanceStore.beside`), the last probe kept beside it, and `on_demand` as the kinds run only when named."""
        self.facts = facts^
        self.state_dir = state_dir.copy()
        self.on_demand = on_demand^
        self.seen = ArcPointer[_Seen](_Seen())
        self.refusals = Optional[LastRefusal]()

    def with_refusals(var self, refusals: LastRefusal) -> Self:
        """The same report, carrying the refusal `refusals` keeps in `refused`."""
        self.refusals = Optional[LastRefusal](refusals.copy())
        return self^

    def report(self) -> MaintenanceReport:
        """Reads the record (absent or unreadable: no `run`); when its turn is seen done or deferred for the first time under its order id and step, `facts.look_again()` first; then `facts.report()` with `run`, `probe`, `on_demand`, `refused` set."""
        var store = MaintenanceStore.beside(self.state_dir)
        var run = Optional[MaintenanceRunState]()
        try:
            var loaded = store.load()
            if loaded.kind == MaintenanceLoaded.CURRENT:
                run = Optional[MaintenanceRunState](run_state(loaded.record.value()))
        except:
            pass
        if Bool(run) and _ended(run.value()):
            var order_id = run.value().order_id.copy()
            var step = run.value().step.value
            var fresh = True
            self.seen[].lock.lock()
            if Bool(self.seen[].order_id) and self.seen[].order_id.value() == order_id and self.seen[].step == step:
                fresh = False
            else:
                self.seen[].order_id = Optional[String](order_id^)
                self.seen[].step = step
            self.seen[].lock.unlock()
            if fresh:
                self.facts.look_again()
        var report = self.facts.report()
        report.run = run^
        report.probe = last_probe(store.dir())
        report.on_demand = self.on_demand.copy()
        if self.refusals:
            report.refused = self.refusals.value().last()
        else:
            report.refused = Optional[MaintainRefusal]()
        return report^
