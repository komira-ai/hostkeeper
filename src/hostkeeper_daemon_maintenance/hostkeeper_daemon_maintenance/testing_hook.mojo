# =============================================================================
# testing_hook.mojo -- the fakes of the maintenance hook's tests: a fake kind per kind, a run record in memory, a reboot and a boot id the test sets, all writing one shared log.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support_maintenance/mod.rs (lines 1-331): `BOOT_A`, `BOOT_B`, `RUN`, `Effects`, `FakeKind`,
# `FakeRecord`, `FakeRebooter`, `FakeBootId`, `Host`, `LineEnd` (the Rust `Ending` of the support), `ending`, `done`, `failed`,
# `rebooting`, `maintain`, `params`; added `FakeKinds` (the registry of fake kinds), `BrokenInput`, `params_text`. The
# kinds, the record and the boot id are handles (copies share state), so a test keeps one copy and hands one to the hook, as the
# Rust shares `&Host`; a field the Rust sets in place (the rebooter's `fail`, the host's `kinds`) is a `Host` builder.
# The fakes log what they are asked as "<kind> <step>", "record <run> <kind> reboot_under_way <boot>",
# "record <run> <kind> applied <version>" and "reboot"; no fake reads a clock or sleeps.
#
# Added for the Mojo tests (small helpers a list literal or a derived equality would be in Rust): `log_of` (a list of the log's
# lines), `fakes` (a list of fake kinds), `kind_list` (a list of hook kinds) and `same_maintain` (whether two `Maintain` carry the
# same fields: the generated message has no equality).
#
# The record fake's deviation from the Rust: `FakeRecord.state` of a run id other than `RUN` raises a failure that names both
# run ids where the Rust asserts; and `FakeBootId` of empty text is the boot id that cannot be read (`BootId.uuid` refuses it,
# `BootIdError.EMPTY`), whose text is "the boot id read from the test's boot id is empty".
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_hook import Class, Outcome, StepReport
from hostkeeper_proto.agent_maintenance import Maintain, MaintainAction, MaintenanceKind, XcodeEntry
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import BootId, BootIdError, BootIdSource

from hostkeeper_daemon_maintenance.hook import (
    HookPorts,
    HookStep,
    REASON_REBOOT_UNDER_WAY,
    main_with,
    run_step,
)
from hostkeeper_daemon_maintenance.hook_input import ParamsInput
from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind as KindWork
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams, ParamsError, maintain_of
from hostkeeper_daemon_maintenance.hook_ports import KindState, RebootError, Rebooter, RecordError, RunRecord
from hostkeeper_daemon_maintenance.hook_registry import KindSet

comptime BOOT_A = "0f6b1c3e-5a2d-4c8e-9b7f-1d2e3f4a5b6c"
"""The boot before a reboot."""
comptime BOOT_B = "7c1e2d3f-4a5b-4c6d-8e9f-0a1b2c3d4e5f"
"""The boot after it."""
comptime RUN = "run-7"
"""The run of the tests."""


# ----------------------------------------------------------------------------------------------------------------------
# the shared log
# ----------------------------------------------------------------------------------------------------------------------


struct _EffectsState(Movable):
    var lock: SpinMutex
    var items: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.items = List[String]()


struct Effects(Copyable, Movable):
    """What the fakes were asked, in order (a handle over a shared list)."""

    var _state: ArcPointer[_EffectsState]

    def __init__(out self):
        self._state = ArcPointer[_EffectsState](_EffectsState())

    def push(self, effect: String):
        """Appends `effect` to the log."""
        self._state[].lock.lock()
        self._state[].items.append(effect.copy())
        self._state[].lock.unlock()

    def taken(self) -> List[String]:
        """The log so far, which is emptied."""
        self._state[].lock.lock()
        var out = self._state[].items.copy()
        self._state[].items = List[String]()
        self._state[].lock.unlock()
        return out^


# ----------------------------------------------------------------------------------------------------------------------
# a fake kind and a registry of them
# ----------------------------------------------------------------------------------------------------------------------


struct FakeKind(KindWork, Copyable, Movable):
    """A kind whose steps answer what the test set, each logging "<kind> <step>"; `prepare` raises `KindError.failed("wrong_run", ..)` for a run id other than `RUN`."""

    var kind: Kind
    var effects: Effects
    var prepare_error: Optional[KindError]
    var cutover_error: Optional[KindError]
    var cutover_value: Cutover
    var has_restart: Bool
    var restart_error: Optional[KindError]
    var after_version: String
    var after_error: Optional[KindError]
    var verify_error: Optional[KindError]

    def __init__(out self, kind: Kind, effects: Effects, version: String, cutover_value: Cutover, has_restart: Bool):
        self.kind = kind
        self.effects = effects.copy()
        self.prepare_error = None
        self.cutover_error = None
        self.cutover_value = cutover_value.copy()
        self.has_restart = has_restart
        self.restart_error = None
        self.after_version = version.copy()
        self.after_error = None
        self.verify_error = None

    @staticmethod
    def applying(kind: Kind, version: String, effects: Effects) -> FakeKind:
        """Every step succeeds, applying `version` without a reboot; no restart of its own."""
        return FakeKind(kind, effects, version, Cutover.applied(version), False)

    @staticmethod
    def rebooting(kind: Kind, version: String, effects: Effects) -> FakeKind:
        """`applying`, but the cutover answers `Cutover.reboot_needed()`."""
        return FakeKind(kind, effects, version, Cutover.reboot_needed(), False)

    @staticmethod
    def restarting(kind: Kind, version: String, effects: Effects) -> FakeKind:
        """`rebooting`, with a restart of its own that succeeds (logged "<kind> restart")."""
        return FakeKind(kind, effects, version, Cutover.reboot_needed(), True)

    def with_prepare(var self, error: KindError) -> FakeKind:
        """The same kind whose `prepare` raises `error`."""
        self.prepare_error = Optional[KindError](error.copy())
        return self^

    def with_cutover(var self, error: KindError) -> FakeKind:
        """The same kind whose `cutover` raises `error`."""
        self.cutover_error = Optional[KindError](error.copy())
        return self^

    def with_restart(var self, error: KindError) -> FakeKind:
        """Has a restart, and it fails with `error`."""
        self.has_restart = True
        self.restart_error = Optional[KindError](error.copy())
        return self^

    def with_after_reboot(var self, error: KindError) -> FakeKind:
        """The same kind whose `after_reboot` raises `error`."""
        self.after_error = Optional[KindError](error.copy())
        return self^

    def with_verify(var self, error: KindError) -> FakeKind:
        """The same kind whose `verify` raises `error`."""
        self.verify_error = Optional[KindError](error.copy())
        return self^

    def log(self, step: String):
        """Logs "<kind> <step>"."""
        self.effects.push(String(self.kind, " ", step))

    def prepare(self, params: MaintainParams) raises KindError:
        if params.run_id() != RUN:
            raise KindError.failed("wrong_run", String("the run is ", params.run_id()))
        self.log("prepare")
        if self.prepare_error:
            raise self.prepare_error.value().copy()

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        self.log("cutover")
        if self.cutover_error:
            raise self.cutover_error.value().copy()
        return self.cutover_value.copy()

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """False and nothing logged without a restart."""
        if not self.has_restart:
            return False
        self.log("restart")
        if self.restart_error:
            raise self.restart_error.value().copy()
        return True

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        self.log("after_reboot")
        if self.after_error:
            raise self.after_error.value().copy()
        return self.after_version.copy()

    def verify(self, params: MaintainParams) raises KindError:
        self.log("verify")
        if self.verify_error:
            raise self.verify_error.value().copy()


struct FakeKinds(KindSet, Copyable, Movable):
    """A registry of fake kinds (any of the six kinds): the kinds a test names, each once (a later one of the same kind replaces an earlier one)."""

    var _kinds: List[FakeKind]

    def __init__(out self, var kinds: List[FakeKind]):
        self._kinds = List[FakeKind]()
        for given in kinds:
            var at = -1
            var before = len(self._kinds)
            for i in range(len(self._kinds)):
                if self._kinds[i].kind == given.kind:
                    at = i
                if self._kinds[i].kind.value < given.kind.value:
                    before = i + 1
            if at >= 0:
                self._kinds[at] = given.copy()
            else:
                self._kinds.insert(before, given.copy())

    def _find(self, kind: Kind) -> Int:
        for i in range(len(self._kinds)):
            if self._kinds[i].kind == kind:
                return i
        return -1

    def holds(self, kind: Kind) -> Bool:
        return self._find(kind) >= 0

    def kinds(self) -> List[Kind]:
        """In cutover order."""
        var out = List[Kind]()
        for held in self._kinds:
            out.append(held.kind)
        return out^

    def prepare(self, kind: Kind, params: MaintainParams) raises KindError:
        var at = self._find(kind)
        if at < 0:
            raise KindError.unsupported(kind)
        self._kinds[at].prepare(params)

    def cutover(self, kind: Kind, params: MaintainParams) raises KindError -> Cutover:
        var at = self._find(kind)
        if at < 0:
            raise KindError.unsupported(kind)
        return self._kinds[at].cutover(params)

    def restart(self, kind: Kind, params: MaintainParams) raises KindError -> Bool:
        var at = self._find(kind)
        if at < 0:
            return False
        return self._kinds[at].restart(params)

    def after_reboot(self, kind: Kind, params: MaintainParams) raises KindError -> String:
        var at = self._find(kind)
        if at < 0:
            raise KindError.unsupported(kind)
        return self._kinds[at].after_reboot(params)

    def verify(self, kind: Kind, params: MaintainParams) raises KindError:
        var at = self._find(kind)
        if at < 0:
            raise KindError.unsupported(kind)
        self._kinds[at].verify(params)


# ----------------------------------------------------------------------------------------------------------------------
# the run record, the reboot and the boot id
# ----------------------------------------------------------------------------------------------------------------------


struct _RecordState(Movable):
    var lock: SpinMutex
    var kinds: List[Int]
    var states: List[KindState]
    var fail: Optional[RecordError]
    var writes_left: Optional[Int]

    def __init__(out self):
        self.lock = SpinMutex()
        self.kinds = List[Int]()
        self.states = List[KindState]()
        self.fail = None
        self.writes_left = None


struct FakeRecord(RunRecord, Copyable, Movable):
    """A run record in memory (a handle): each kind's state; every write logged "record <run> <kind> <what>"."""

    var _effects: Effects
    var _state: ArcPointer[_RecordState]

    def __init__(out self, effects: Effects):
        self._effects = effects.copy()
        self._state = ArcPointer[_RecordState](_RecordState())

    def set(self, kind: Kind, var state: KindState):
        """Sets a kind's state."""
        self._state[].lock.lock()
        var at = -1
        for i in range(len(self._state[].kinds)):
            if self._state[].kinds[i] == kind.value:
                at = i
        if at >= 0:
            self._state[].states[at] = state^
        else:
            self._state[].kinds.append(kind.value)
            self._state[].states.append(state^)
        self._state[].lock.unlock()

    def is_empty(self) -> Bool:
        """No state was ever set or written."""
        self._state[].lock.lock()
        var empty = len(self._state[].kinds) == 0
        self._state[].lock.unlock()
        return empty

    def fail_with(self, error: RecordError):
        """Every read and write fails with `error`."""
        self._state[].lock.lock()
        self._state[].fail = Optional[RecordError](error.copy())
        self._state[].lock.unlock()

    def allow_writes(self, writes: Int):
        """Lets `writes` more writes succeed; every write after them raises `RecordError.failed("the disk is full")`."""
        self._state[].lock.lock()
        self._state[].writes_left = Optional[Int](writes)
        self._state[].lock.unlock()

    def _checked(self) raises RecordError:
        self._state[].lock.lock()
        var failure = self._state[].fail.copy()
        self._state[].lock.unlock()
        if failure:
            raise failure.value().copy()

    def _writable(self) raises RecordError:
        self._checked()
        self._state[].lock.lock()
        var left = self._state[].writes_left.copy()
        var exhausted = False
        if left:
            if left.value() == 0:
                exhausted = True
            else:
                self._state[].writes_left = Optional[Int](left.value() - 1)
        self._state[].lock.unlock()
        if exhausted:
            raise RecordError.failed("the disk is full")

    def state(self, run_id: String, kind: Kind) raises RecordError -> KindState:
        """Raises for a run id other than `RUN` as a failure naming it; pending for a kind never set."""
        if run_id != RUN:
            raise RecordError.failed(String("the fake record holds ", RUN, ", not ", run_id))
        self._checked()
        self._state[].lock.lock()
        var found = KindState.pending()
        for i in range(len(self._state[].kinds)):
            if self._state[].kinds[i] == kind.value:
                found = self._state[].states[i].copy()
        self._state[].lock.unlock()
        return found^

    def reboot_under_way(self, run_id: String, kind: Kind, boot: BootId) raises RecordError:
        self._writable()
        self._effects.push(String("record ", run_id, " ", kind, " reboot_under_way ", boot.as_str()))
        self.set(kind, KindState.reboot_under_way(boot.copy()))

    def applied(self, run_id: String, kind: Kind, version: String) raises RecordError:
        """A kind whose reboot was under way becomes `applied_after_reboot(boot)`, any other `applied()`."""
        self._writable()
        self._effects.push(String("record ", run_id, " ", kind, " applied ", version))
        var current = self.state(run_id, kind)
        if current.tag == KindState.REBOOT_UNDER_WAY:
            self.set(kind, KindState.applied_after_reboot(current.boot.value().copy()))
        else:
            self.set(kind, KindState.applied())


struct FakeRebooter(Rebooter, Copyable, Movable):
    """A rebooter that logs "reboot", and fails when built to."""

    var effects: Effects
    var fail: Bool

    def __init__(out self, effects: Effects, fail: Bool = False):
        self.effects = effects.copy()
        self.fail = fail

    def reboot(self) raises RebootError:
        """Raises `RebootError.failed("shutdown exited 1")` when `fail`."""
        self.effects.push("reboot")
        if self.fail:
            raise RebootError.failed("shutdown exited 1")


struct _BootCell(Movable):
    var lock: SpinMutex
    var text: String

    def __init__(out self, text: String):
        self.lock = SpinMutex()
        self.text = text.copy()


struct FakeBootId(BootIdSource, Copyable, Movable):
    """A boot id the test sets (a handle); empty text is a boot id that cannot be read."""

    var _cell: ArcPointer[_BootCell]

    def __init__(out self, id: String):
        self._cell = ArcPointer[_BootCell](_BootCell(id))

    def set(self, id: String):
        """The boot the host is in from now on."""
        self._cell[].lock.lock()
        self._cell[].text = id.copy()
        self._cell[].lock.unlock()

    def read(self) raises BootIdError -> BootId:
        """`BootId.uuid("the test's boot id", text)`."""
        self._cell[].lock.lock()
        var text = self._cell[].text.copy()
        self._cell[].lock.unlock()
        return BootId.uuid("the test's boot id", text)


struct BrokenInput(ParamsInput, Copyable, Movable):
    """A source whose read fails."""

    def __init__(out self):
        pass

    def read_at_most(self, limit: Int) raises IoError -> List[UInt8]:
        """Raises `IoError.other("the pipe broke")`."""
        raise IoError.other("the pipe broke")


# ----------------------------------------------------------------------------------------------------------------------
# a host of fakes, and the report lines a step ends with
# ----------------------------------------------------------------------------------------------------------------------


struct LineEnd(Copyable, Equatable, Movable, Writable):
    """A step's outcome and its report line (of `Host.run_text`: everything written to standard output, newline included)."""

    var outcome: Outcome
    var line: String

    def __init__(out self, outcome: Outcome, line: String):
        self.outcome = outcome
        self.line = line.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.outcome == other.outcome and self.line == other.line

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("LineEnd(", self.outcome, ", ", self.line, ")")


struct Host[K: KindSet](Copyable, Movable):
    """A host of fakes: the registry the test builds, a record, a rebooter and a boot id, all logging to one `Effects`."""

    var effects: Effects
    var kinds: Self.K
    var record: FakeRecord
    var rebooter: FakeRebooter
    var boot: FakeBootId

    def __init__(out self, effects: Effects, var kinds: Self.K):
        """A record with no state, a rebooter that works, boot `BOOT_A`."""
        self.effects = effects.copy()
        self.kinds = kinds^
        self.record = FakeRecord(effects)
        self.rebooter = FakeRebooter(effects, False)
        self.boot = FakeBootId(String(BOOT_A))

    def with_kinds[N: KindSet](self, var kinds: N) -> Host[N]:
        """The same record, rebooter and boot id over another registry."""
        var out = Host[N](self.effects, kinds^)
        out.record = self.record.copy()
        out.rebooter = self.rebooter.copy()
        out.boot = self.boot.copy()
        return out^

    def with_failing_rebooter(self) -> Host[Self.K]:
        """The same host whose rebooter fails."""
        var out = self.copy()
        out.rebooter = FakeRebooter(self.effects, True)
        return out^

    def ports(self) -> HookPorts[Self.K, FakeRecord, FakeRebooter, FakeBootId]:
        """The hook's ports over copies of this host's fakes."""
        return HookPorts[Self.K, FakeRecord, FakeRebooter, FakeBootId](
            self.kinds.copy(), self.record.copy(), self.rebooter.copy(), self.boot.copy()
        )

    def ports_with_record[RR: RunRecord](self, var record: RR) -> HookPorts[Self.K, RR, FakeRebooter, FakeBootId]:
        """The ports with another run record (the Rust `HookPorts { record: &Unwired, ..host.ports() }`)."""
        return HookPorts[Self.K, RR, FakeRebooter, FakeBootId](
            self.kinds.copy(), record^, self.rebooter.copy(), self.boot.copy()
        )

    def run(self, step: HookStep, kinds: List[MaintenanceKind]) raises ParamsError -> LineEnd:
        """`run_step` of `params(kinds)` over `ports()`."""
        var ended = run_step(step, params(kinds), self.ports())
        return LineEnd(ended.outcome, ended.line())

    def run_text[S: ParamsInput](self, step: HookStep, input: S) -> LineEnd:
        """`main_with` over `ports()`: the outcome and the text written to standard output (the line and its newline)."""
        var stdout = String()
        var outcome = main_with(step, input, self.ports(), stdout)
        return LineEnd(outcome, stdout)

    def effects_taken(self) -> List[String]:
        """`effects.taken()`."""
        return self.effects.taken()


def host_of(effects: Effects, var kinds: List[FakeKind]) -> Host[FakeKinds]:
    """A host whose registry is `FakeKinds(kinds)`."""
    return Host[FakeKinds](effects, FakeKinds(kinds^))


def ending(outcome: Outcome, class_: Class, reason: Optional[String], detail: Optional[String]) -> LineEnd:
    """The ending of a step: `outcome`, with the line of a `StepReport` of `class_`, `reason`, `detail` and nothing else."""
    var report = StepReport()
    report.class_ = class_
    report.reason = reason.copy()
    report.detail = detail.copy()
    return LineEnd(outcome, report.to_line())


def done() -> LineEnd:
    """Success, class release, no reason or detail."""
    return ending(Outcome.SUCCESS, Class.RELEASE, None, None)


def failed(reason: String, detail: String) -> LineEnd:
    """Failure, class release, with `reason` and `detail`."""
    return ending(Outcome.FAILURE, Class.RELEASE, Optional[String](reason.copy()), Optional[String](detail.copy()))


def rebooting(kind: String) -> LineEnd:
    """Success with reason `reboot_under_way`, detail "<kind> needs a reboot: rebooting"."""
    return ending(
        Outcome.SUCCESS,
        Class.RELEASE,
        Optional[String](String(REASON_REBOOT_UNDER_WAY)),
        Optional[String](String(kind, " needs a reboot: rebooting")),
    )


def wires(*kinds: Kind) -> List[MaintenanceKind]:
    """The proto values of `kinds`, in the order given."""
    var out = List[MaintenanceKind]()
    for kind in kinds:
        out.append(kind.wire())
    return out^


def maintain(kinds: List[MaintenanceKind]) -> Maintain:
    """A `maintain_of(RUN, kinds)` with action RUN."""
    var out = maintain_of(String(RUN), kinds)
    out.action = MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN)
    return out^


def params(kinds: List[MaintenanceKind]) raises ParamsError -> MaintainParams:
    """`MaintainParams.new(maintain(kinds))`."""
    return MaintainParams.new(maintain(kinds))


def params_text(kinds: List[Kind]) -> String:
    """The JSON a daemon writes for run `RUN` and `kinds`: {"runId":"run-7","action":"MAINTAIN_ACTION_RUN","kinds":["MAINTENANCE_KIND_XCODE",...]}."""
    var names = String()
    for i in range(len(kinds)):
        if i > 0:
            names += ","
        names += String('"', kinds[i].wire().json_name(), '"')
    return String('{"runId":"', RUN, '","action":"MAINTAIN_ACTION_RUN","kinds":[', names, "]}")


# ----------------------------------------------------------------------------------------------------------------------
# small helpers of the tests
# ----------------------------------------------------------------------------------------------------------------------


def log_of(*items: String) -> List[String]:
    """The items as a list: what `Effects.taken()` is compared with."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def fakes(*kinds: FakeKind) -> List[FakeKind]:
    """The fake kinds given, as a list."""
    var out = List[FakeKind]()
    for kind in kinds:
        out.append(kind.copy())
    return out^


def kind_list(*kinds: Kind) -> List[Kind]:
    """The hook kinds given, as a list."""
    var out = List[Kind]()
    for kind in kinds:
        out.append(kind)
    return out^


def _same_xcode(a: XcodeEntry, b: XcodeEntry) -> Bool:
    return a.version == b.version and a.build == b.build and a.size == b.size and a.sha256 == b.sha256


def same_maintain(a: Maintain, b: Maintain) -> Bool:
    """Whether `a` and `b` carry the same value in every field."""
    if a.run_id != b.run_id or a.action.number() != b.action.number():
        return False
    if len(a.kinds) != len(b.kinds) or len(a.xcodes) != len(b.xcodes) or len(a.xcode_remove) != len(b.xcode_remove):
        return False
    for i in range(len(a.kinds)):
        if a.kinds[i].number() != b.kinds[i].number():
            return False
    for i in range(len(a.xcodes)):
        if not _same_xcode(a.xcodes[i], b.xcodes[i]):
            return False
    for i in range(len(a.xcode_remove)):
        if a.xcode_remove[i] != b.xcode_remove[i]:
            return False
    if Bool(a.drain_deadline_secs) != Bool(b.drain_deadline_secs):
        return False
    if a.drain_deadline_secs and a.drain_deadline_secs.value() != b.drain_deadline_secs.value():
        return False
    return (
        a.linux_scope.number() == b.linux_scope.number()
        and a.macos_path.number() == b.macos_path.number()
        and a.xcode_default == b.xcode_default
        and a.return_secs == b.return_secs
        and a.macos_major == b.macos_major
    )
