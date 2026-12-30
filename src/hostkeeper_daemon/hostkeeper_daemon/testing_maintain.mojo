# =============================================================================
# testing_maintain.mojo -- the rig of the `maintain` tests: services whose release names `drain` and `resume`, the `maintain` order, and readers of what the turn launched and of its run record.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support_maintain/mod.rs (`RUN`, `ORDER`, `HOOK`, `DRAINS`, `draining`, `plain`, `terms`,
# `order_of`, `maintain`, `record`, `launched`, `params_of`, `boot`, `reboot_on_cutover` are here or in `testing_launcher_maintain`)
# and of the helpers the maintain_*.rs files repeat (`LINUX`, `host`, `fleet`, `fresh`, `stop_at`, `maintenance_dir`, `finished`).
# Every step runs through the rig's `ScriptedLauncher`: the maintenance hook's steps as additive steps of the service `HOOK` (one
# script of exit codes for all three), each service's `drain` and `resume` as additive steps of that service.
# Deviations from the Rust: the rig is `PlainRig` (`Rig[NoHook]`); `FakeFacts` is new (the Rust uses the link's facts): a
# `MaintenanceSource` and `LookAgain` that counts its looks, for `RunReported`; the helper `host(label)` gives the rig of
# maintain_failures.rs (alpha and beta draining at 1.0.0).
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config.names import ServiceName
from hostkeeper_hook import Step, Verdict
from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import (
    LinuxScope,
    MacosPath,
    Maintain,
    MaintainAction,
    MaintenanceKind,
    MaintenanceReport,
    XcodeEntry,
)
from std.testing import assert_equal, assert_true

from hostkeeper_steps._sys import join, lstat
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_machine import Ending
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_record import MAINTENANCE_RECORD_FILE, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import record as new_record
from hostkeeper_steps.maintenance_store import MaintenanceLoaded, MaintenanceStore
from hostkeeper_steps.record import CrashPoint, HookSel, Progress, Record, State
from hostkeeper_steps.record_store import CrashGate

from hostkeeper_daemon_maintenance.collect_proto import new_report
from hostkeeper_daemon_maintenance.runs import Driven
from hostkeeper_daemon_maintenance.look_ports import LookAgain, MaintenanceSource
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_launcher import LauncherHook, NoHook
from hostkeeper_daemon.testing_manifest import manifest_text, manifest_with
from hostkeeper_daemon.testing_orders import digest, maintain_order_of
from hostkeeper_daemon.testing_rig import PlainRig, Rig

comptime RUN = "run-1"
"""The run of every order here."""
comptime ORDER = "order-1"
"""The order of every turn here."""
comptime HOOK = "hostkeeper"
"""The service the maintenance hook's steps are launched as."""
comptime DRAINS = "drain = \"drain\"\nresume = \"resume\""
"""The `[hook]` lines of a release that names `drain` and `resume`."""
comptime FULL_TURN_WRITES: Int = 15
"""The writes of a record of a full turn over two services and one kind: 1 + 2 * 7."""


def linux_kinds() -> List[MaintenanceKind]:
    """`[Linux]` (the Rust `LINUX`)."""
    return [MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX)]


def kinds_of(*values: Int) -> List[MaintenanceKind]:
    """The kinds with the wire numbers `values` (`MaintenanceKind.MAINTENANCE_KIND_*`), in the order given."""
    var out = List[MaintenanceKind]()
    for value in values:
        out.append(MaintenanceKind(value))
    return out^


def draining[H: LauncherHook](rig: Rig[H], service: String, version: String) raises:
    """`service` runs `version` from a sealed package whose manifest names `drain` and `resume` (`Rig.add_with` + `link current`)."""
    _ = rig.add_with(service, version, manifest_with(service, version, [String(DRAINS)]))
    rig.link(service, "current", version)


def plain[H: LauncherHook](rig: Rig[H], service: String, version: String) raises:
    """`service` runs `version` from a sealed package whose manifest names neither."""
    _ = rig.add_with(service, version, manifest_text(service, version))
    rig.link(service, "current", version)


def fleet[H: LauncherHook](rig: Rig[H]) raises:
    """`alpha` and `beta` draining at 1.0.0 on `rig`."""
    draining(rig, "alpha", "1.0.0")
    draining(rig, "beta", "1.0.0")


def host(label: String) raises -> PlainRig:
    """A rig on a host whose `alpha` and `beta` drain at 1.0.0."""
    var rig = PlainRig.new(label, NoHook())
    fleet(rig)
    return rig^


def terms(kinds: List[MaintenanceKind], deadline: Optional[UInt64]) -> Maintain:
    """The terms of a run of `kinds` (the Linux scope `security`) with the drain deadline `deadline`; run id `RUN`, action `RUN`."""
    return Maintain(
        String(RUN),
        MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN),
        kinds.copy(),
        LinuxScope(LinuxScope.LINUX_SCOPE_SECURITY),
        deadline.copy(),
        MacosPath(0),
        List[XcodeEntry](),
        List[String](),
        String(),
        UInt64(0),
        False,
    )


def order_of(order_id: String, order_try: UInt64, var maintain: Maintain) -> Order:
    """The `maintain` order `order_id`, try `order_try` (`testing_orders.maintain_order_of`)."""
    return maintain_order_of(order_id, order_try, maintain^)


def maintain(kinds: List[MaintenanceKind]) -> Order:
    """The order `ORDER`, try 1, of a run of `kinds` with no drain deadline."""
    return order_of(String(ORDER), 1, terms(kinds, Optional[UInt64]()))


def acting_over(kinds: List[MaintenanceKind], action: Int, order_try: UInt64) -> Order:
    """The order `ORDER` of try `order_try` whose action is `action` (`MaintainAction.MAINTAIN_ACTION_*`), of `RUN`'s terms over
    `kinds` (the `acting` of maintain_operator.rs and of repair.rs, which differ in their kinds)."""
    var held = terms(kinds, Optional[UInt64]())
    held.action = MaintainAction(action)
    return order_of(String(ORDER), order_try, held^)


def acting(action: MaintainAction, order_try: UInt64) -> Order:
    """The order `ORDER` of try `order_try` whose action is `action`, of `RUN`'s terms over `[Linux]` (`maintain_operator.rs::acting`)."""
    return acting_over(linux_kinds(), action.value, order_try)


def record[H: LauncherHook](rig: Rig[H]) -> Optional[MaintenanceRecord]:
    """The run record of the rig's daemon, none when there is none."""
    try:
        var loaded = MaintenanceStore.beside(rig.state).load()
        if loaded.kind == MaintenanceLoaded.CURRENT:
            return loaded.record.copy()
    except:
        pass
    return Optional[MaintenanceRecord]()


def fresh() raises -> MaintenanceRecord:
    """The record of a new turn of `[Linux]` over `alpha`, `beta` (maintain_failures.rs `fresh`)."""
    return new_record([RecordKind.linux()], ["alpha", "beta"])


def fresh_over(services: List[String]) raises -> MaintenanceRecord:
    """The record of a new Linux turn over `services`, before any step (maintain_edges.rs `fresh_over`)."""
    return new_record([RecordKind.linux()], services)


def done_over(services: List[String]) raises -> MaintenanceRecord:
    """The record of the Linux turn over `services` that ended well (maintain_edges.rs `done_over`)."""
    var held = fresh_over(services)
    held.kinds[0].applied = True
    held.step = RunStep.done()
    return held^


def maintenance_dir[H: LauncherHook](rig: Rig[H]) -> String:
    """`Rig.maintenance_dir()`: the run record's directory."""
    return rig.maintenance_dir()


def boot(text: String) raises -> BootId:
    """The boot id `text`."""
    return BootId.new("the test", text)


def stop_at(point: CrashPoint) -> CrashGate:
    """A gate that stops the record at `point`, as a crash would."""
    return CrashGate.at([point])


def finished_reply(var verdict: Verdict, reason: String) -> Reply:
    """A `Finished` answer of `verdict` with `reason` (not resent)."""
    return Reply.finished(verdict^, Optional[String](reason.copy()))


struct _FactsState(Movable):
    var lock: SpinMutex
    var looks: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.looks = 0


struct FakeFacts(MaintenanceSource, LookAgain, Copyable, Movable):
    """The facts of a report: a report fixed at construction, and the count of looks asked (a handle)."""

    var _state: ArcPointer[_FactsState]

    def __init__(out self):
        """An empty report (`new_report()`), no look asked."""
        self._state = ArcPointer[_FactsState](_FactsState())

    def report(self) -> MaintenanceReport:
        return new_report()

    def look_again(self):
        """Counts a look."""
        self._state[].lock.lock()
        self._state[].looks += 1
        self._state[].lock.unlock()

    def looks(self) -> Int:
        """How many looks were asked."""
        self._state[].lock.lock()
        var out = self._state[].looks
        self._state[].lock.unlock()
        return out


def strings(*words: String) -> List[String]:
    """The words as a list (the `strings` of the Rust tests)."""
    var out = List[String]()
    for word in words:
        out.append(String(word))
    return out^


def there(path: String) -> Bool:
    """Whether anything is at `path`, a link included."""
    try:
        return Bool(lstat(path))
    except:
        return False


def assert_record[H: LauncherHook](rig: Rig[H], expected: MaintenanceRecord, label: String = "the run record") raises:
    """The rig's run record is `expected` (the Rust `assert_eq!(record(&rig), Some(expected))`)."""
    var held = record(rig)
    assert_true(Bool(held), label + ": there is no run record")
    assert_equal(held.value(), expected, label)


def assert_no_record[H: LauncherHook](rig: Rig[H], label: String = "the run record") raises:
    """The rig has no readable run record (the Rust `assert_eq!(record(&rig), None)`)."""
    assert_true(not Bool(record(rig)), label + ": there is a run record")


def assert_driven(got: Optional[Driven], expected: Driven, label: String = "the resumed turn") raises:
    """The turn resumed stopped as `expected` says (the Rust `assert_eq!(resumed, Some(expected))`)."""
    assert_true(Bool(got), label + ": nothing was resumed")
    assert_equal(got.value(), expected, label)


def assert_nothing_driven(got: Optional[Driven], label: String = "the resumed turn") raises:
    """Nothing was resumed (the Rust `assert_eq!(resumed, None)`)."""
    assert_true(not Bool(got), label + ": a turn was resumed")


def step_record(dir: String, var state: State) -> Record:
    """The step record of the package step of `web` to 2.0.0 (its `prepare`, attempt 1, try 1) in the state directory `dir` of
    `web`, in `state`: the record of a package step that is, or is not, unfinished (the `step_record` of maintain_edges.rs and the
    `pending` of maintain_orders.rs)."""
    var rec = Record(
        1,
        "web",
        "2.0.0",
        digest("cd"),
        digest("ab"),
        Optional[String](),
        1,
        join(dir, "params.toml"),
        Step.PREPARE,
        1,
        state^,
        HookSel.NEW,
        Progress(),
    )
    rec.order_try = Optional[UInt64](1)
    return rec^


def count_of(items: List[String], text: String) -> Int:
    """How many of `items` are `text` (a unit stopped twice: `count_of(launcher.stops(), unit) == 2`)."""
    var n = 0
    for i in range(len(items)):
        if items[i] == text:
            n += 1
    return n


def services_of(names: List[String]) raises -> List[ServiceName]:
    """The service names of `names`."""
    var out = List[ServiceName]()
    for i in range(len(names)):
        out.append(ServiceName.parse(names[i]))
    return out^


def hooked[H: LauncherHook](rig: Rig[H], service: String, lines: List[String]) raises:
    """`service` runs 1.0.0 from a sealed package whose `[hook]` has `lines` added (maintain_edges.rs `hooked`)."""
    _ = rig.add_with(service, "1.0.0", manifest_with(service, "1.0.0", lines))
    rig.link(service, "current", "1.0.0")


def stopped_after_the_stage[H: LauncherHook](rig: Rig[H], order: Order) raises:
    """Runs the order on a daemon that is stopped at the fourth write of the run record: the new turn, the start and the end of the
    stage are written, the start of the next step (a service's drain, or the cutover of a host with none) is not; the answer is an
    interruption `store_failed` (maintain_edges.rs `stopped_after_the_stage`)."""
    var reply = rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.before_write(4))).order(order)
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    assert_true(reply.cause == Refusal.STORE_FAILED, String(reply))


def resumed[H: LauncherHook](rig: Rig[H]) raises -> Driven:
    """The turn the record holds, resumed by a new daemon (maintain_edges.rs `resumed`)."""
    var got = rig.daemon().resume_maintenance()
    assert_true(Bool(got), "a turn to resume")
    return got.take()


def halted_with(driven: Driven) raises -> String:
    """The reason a resumed turn halted with; the test fails when it did not halt (maintain_edges.rs `halted_with`)."""
    assert_true(driven.kind == Driven.ENDED, "the turn did not halt: " + String(driven))
    assert_true(driven.ending.kind == Ending.HALTED, "the turn did not halt: " + String(driven))
    return driven.ending.reason.copy()


def launched_after[H: LauncherHook](rig: Rig[H], n: Int) -> List[String]:
    """The additive steps launched after the first `n` (maintain_operator.rs `launched_after`)."""
    var all = rig.launcher.additive_ran()
    var out = List[String]()
    for i in range(n, len(all)):
        out.append(all[i].service + " " + all[i].step)
    return out^


def halt_turn[H: LauncherHook](rig: Rig[H], hook_exits: List[Int], reason: String) raises -> MaintenanceRecord:
    """Runs the Linux turn of `ORDER` try 1 with the hook's steps exiting `hook_exits` in turn, checks that it halts with `reason`
    and returns the record of the halt (maintain_operator.rs `halted`)."""
    rig.launcher.additive_codes(HOOK, hook_exits)
    var reply = rig.daemon().order(maintain(linux_kinds()))
    assert_equal(reply, finished_reply(Verdict.halt(), reason))
    var held = record(rig)
    assert_true(Bool(held), "the halted record")
    assert_equal(held.value().halted, Optional[String](reason))
    return held.take()


def assert_no_rollback[H: LauncherHook](rig: Rig[H]) raises:
    """No launched step is a `rollback` (maintain_operator.rs `no_rollback`)."""
    var all = rig.launcher.additive_ran()
    for i in range(len(all)):
        assert_true("rollback" not in all[i].step, "a rollback was launched: " + all[i].step)


def once_each(list: List[String]) -> List[String]:
    """`list` without a step launched twice in a row: a step cut short is launched again, and that is the one repeat a resumed
    turn may show (maintain_resume.rs `once_each`)."""
    var out = List[String]()
    for i in range(len(list)):
        if len(out) == 0 or out[len(out) - 1] != list[i]:
            out.append(list[i])
    return out^


def done_record(kinds: List[RecordKind], services: List[String]) raises -> MaintenanceRecord:
    """The record of the turn `ORDER`, try 1, that ended well: every kind applied, nothing drained (maintain_resume.rs `done`)."""
    var out = new_record(kinds, services)
    for i in range(len(out.kinds)):
        out.kinds[i].applied = True
    out.step = RunStep.done()
    return out^


def full_turn() -> List[String]:
    """The steps a full turn of the Linux kind launches over `alpha` and `beta`, in order."""
    return strings(
        "hostkeeper prepare",
        "alpha drain",
        "beta drain",
        "hostkeeper cutover",
        "hostkeeper verify",
        "beta resume",
        "alpha resume",
    )


def record_file[H: LauncherHook](rig: Rig[H]) -> String:
    """The path of the run record of the rig's daemon."""
    return join(rig.maintenance_dir(), String(MAINTENANCE_RECORD_FILE))
