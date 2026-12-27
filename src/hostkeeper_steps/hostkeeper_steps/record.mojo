# =============================================================================
# record.mojo -- the step record: the updater's memory of one update, as values.
# =============================================================================
#
# The port of the types and the pure methods of crates/hostkeeper-steps/src/
# record.rs (docs/design/hostkeeper-design.md, 6.2), and `unit_name` of
# src/systemd.rs. The record is written and fsynced before each step with the
# step `running`, and again when it ends `done`; it carries a `schema` number,
# and a record newer than this binary is never changed, only reported. Its JSON,
# both ways, is in `record_json`; reading and writing it (the `RecordStore`, the
# crash gate and the write fault) is in `record_store`.
#
# Deviations from the Rust:
#
#   * `Finished` (the verdict and the reason an update ends with) is `runner.rs`'s
#     in Rust; it lives here so that the modules after this one (`selfupdate`,
#     `runner`) can import it without a cycle.
#   * `REASON_UPDATER_OLD` is `runner.rs`'s too, and lives here for the same
#     reason (`REASONS_CLEARED_BY_SELF_UPDATE` names it); the runner's module
#     imports it from here.
#   * Rust's enums with data are structs with a `kind` and the fields of every
#     kind (the fields of the kinds a value is not hold their defaults), with a
#     static constructor per variant: `State`, `Activated`, `Loaded`. `Loaded`'s
#     `Current(Box<Record>)` is a record in an `Optional`.
#   * `Record.finished_detail` and `finished_stderr` give copies, not borrows.
#   * `Progress.read_line` takes the exit code as an `Int`, as the launcher's
#     `StepExit` has it; the `done` state's code is an `Int32`, the `i32` of the
#     Rust.
#   * `PathBuf` is a `String`: the record's `params`.
#   * The Rust `Debug` of a `Record`, `State`, `Progress` and the types in them is
#     not ported (a test compares them with `==`, or by their JSON).
# =============================================================================

from hostkeeper_hook import Class, Phase, Step, StepReport, Verdict, VerdictKind

from hostkeeper_steps.clock import BootId, Stamp
from hostkeeper_steps.force import ForceRecord

comptime SCHEMA: UInt32 = 1
"""The schema this binary writes."""

comptime RECORD_FILE = "step-record.json"
"""The record's file name in the state directory."""

comptime PARAMS_FILE = "params.toml"
"""The params file's name in the state directory."""

comptime REASON_FORCED_OVER = "forced_over"
"""The reason of a hooked update a `force` stopped (design section 5.6, steps 4 to 6)."""

comptime REASON_SELF_UPDATE_FALLBACK = "self_update_fallback"
"""The reason of the `Failed` an update of the updater itself ends with when the binary that runs after it is not the new
one: the fallback, or a hand switch, put the previous one back (design section 6.6)."""

comptime REASON_UPDATER_OLD = "updater_old"
"""The reason of the `Deferred` of a hook that needs a newer updater (`runner.rs` in the Rust)."""

comptime REASON_DAEMON_TOO_OLD = "daemon_too_old"
"""The reason of the `Deferred` of a package that needs a newer daemon."""


def reason_cleared_by_self_update(reason: String) -> Bool:
    """Whether a `Deferred` verdict with `reason` is one a confirmed update of the updater itself clears
    (`REASONS_CLEARED_BY_SELF_UPDATE`): a hook that needs a newer updater, and a package that needs a newer daemon."""
    return reason == REASON_UPDATER_OLD or reason == REASON_DAEMON_TOO_OLD


def unit_name(service: String, step: Step, generation: UInt64) -> String:
    """The unit that runs `step` of `service` in the update numbered `generation`, without the `.service` systemd adds
    (`systemd.rs`): the same name for every run of the step in that update, so that a resumed step finds the unit of the run
    it replaces."""
    return "updater-" + service + "-" + String(step.name()) + "-" + String(generation)


def _same_text(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both none or both the same text."""
    if a and b:
        return a.value() == b.value()
    return not a and not b


def _same_list(a: List[String], b: List[String]) -> Bool:
    """Whether two lists hold the same texts in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _same_u64(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


def _same_u32(a: Optional[UInt32], b: Optional[UInt32]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


def _same_i32(a: Optional[Int32], b: Optional[Int32]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


def _same_stamp(a: Optional[Stamp], b: Optional[Stamp]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


def _same_verdict(a: Optional[Verdict], b: Optional[Verdict]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


@fieldwise_init
struct HookSel(Equatable, ImplicitlyCopyable, Writable):
    """Which release's hook a step runs from."""

    var _value: Int

    comptime NEW = HookSel(0)
    """The staged (new) release: the rule for every step."""
    comptime PREVIOUS = HookSel(1)
    """The previous release: `rollback` only, when the new hook cannot start at all."""

    def name(self) -> String:
        """The word on disk: `new` or `previous`."""
        if self._value == 0:
            return "new"
        return "previous"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("New")
        else:
            writer.write("Previous")


struct State(Copyable, Equatable, Movable):
    """Where a step is: `Pending`, `Running`, `Done` or `Finished`. The fields are those of the kind the state is; the others
    hold their defaults."""

    comptime PENDING: Int = 0
    """The step is chosen and has not started (or its unit was stopped on resume)."""
    comptime RUNNING: Int = 1
    """The step started at `started` and must end by `deadline_secs` on the same boot."""
    comptime DONE: Int = 2
    """The step ended."""
    comptime FINISHED: Int = 3
    """The update is over."""
    var kind: Int
    """Which state: `PENDING`, `RUNNING`, `DONE` or `FINISHED`."""
    var started: Stamp
    """`RUNNING`: when the step started."""
    var deadline_secs: UInt64
    """`RUNNING`: the second it must end by; for an `unbounded` step the second it started, and read by nothing."""
    var unbounded: Bool
    """`RUNNING`: the step had no bound (an updater from before the ceiling on a `prepare` of 0 wrote it for such a
    `prepare`, and did not arm the dead-man). This updater writes it false, and resumes such a step as any other. Written
    only when true, and a record without it reads as bounded."""
    var code: Optional[Int32]
    """`DONE`: the exit code; none when the step was killed."""
    var last_line: Optional[String]
    """`DONE`: the last line the step wrote."""
    var verdict: Verdict
    """`FINISHED`: how the update ended."""
    var reason: Optional[String]
    """`FINISHED`: why."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.started = Stamp(Optional[BootId](), UInt64(0))
        self.deadline_secs = 0
        self.unbounded = False
        self.code = None
        self.last_line = None
        self.verdict = Verdict.halt()
        self.reason = None

    @staticmethod
    def pending() -> Self:
        """The step has not started."""
        return Self(Self.PENDING)

    @staticmethod
    def running(started: Stamp, deadline_secs: UInt64, unbounded: Bool = False) -> Self:
        """The step started at `started` and must end by `deadline_secs`."""
        var state = Self(Self.RUNNING)
        state.started = started.copy()
        state.deadline_secs = deadline_secs
        state.unbounded = unbounded
        return state^

    @staticmethod
    def done(code: Optional[Int32], last_line: Optional[String]) -> Self:
        """The step ended with `code` (none when it was killed) and wrote `last_line`."""
        var state = Self(Self.DONE)
        state.code = code
        state.last_line = last_line.copy()
        return state^

    @staticmethod
    def finished(verdict: Verdict, reason: Optional[String]) -> Self:
        """The update is over, with `verdict` and `reason`."""
        var state = Self(Self.FINISHED)
        state.verdict = verdict.copy()
        state.reason = reason.copy()
        return state^

    def is_finished(self) -> Bool:
        """Whether the update is over."""
        return self.kind == Self.FINISHED

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.RUNNING:
            return (
                self.started == other.started
                and self.deadline_secs == other.deadline_secs
                and self.unbounded == other.unbounded
            )
        if self.kind == Self.DONE:
            return _same_i32(self.code, other.code) and _same_text(self.last_line, other.last_line)
        if self.kind == Self.FINISHED:
            return self.verdict == other.verdict and _same_text(self.reason, other.reason)
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)



struct HookDetail(Copyable, Equatable, Movable):
    """The `detail` of a hook's last line, and the `reason` of the same line (`Progress.detail`)."""

    var reason: Optional[String]
    """The line's `reason`; none when it gave none."""
    var text: String
    """The line's `detail`, as the hook wrote it."""

    def __init__(out self, var reason: Optional[String], var text: String):
        self.reason = reason^
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return _same_text(self.reason, other.reason) and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_detail(a: Optional[HookDetail], b: Optional[HookDetail]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


struct Deferrals(Copyable, Equatable, Movable):
    """The deferrals of `verify` in one verify window (`Progress.deferrals`)."""

    var count: UInt32
    """How many runs of `verify` deferred (exit `75`)."""
    var since: Stamp
    """When the first of them ended."""
    var class_: Class
    """The class the last of them gave (`release` when its line gave none)."""
    var reason: Optional[String]
    """The `reason` the last of them gave; none when it gave none."""
    var detail: Optional[String]
    """The `detail` the last of them gave, as the hook wrote it; none when it gave none."""
    var attempt: UInt32
    """The run of `verify` the last of them was (`Record.attempt`): a run read again after a restart is not counted twice."""

    def __init__(
        out self,
        count: UInt32,
        var since: Stamp,
        class_: Class,
        var reason: Optional[String],
        var detail: Optional[String],
        attempt: UInt32,
    ):
        self.count = count
        self.since = since^
        self.class_ = class_
        self.reason = reason^
        self.detail = detail^
        self.attempt = attempt

    @staticmethod
    def after(before: Optional[Deferrals], report: StepReport, now: Stamp, attempt: UInt32) -> Deferrals:
        """The deferrals after one more, the run `attempt`, whose line is `report` and which ended at `now`: one more counted
        (a count that has reached its largest value stays there), the first's time kept, and the class, reason and detail of
        this one's line."""
        var count = UInt32(1)
        var since = now.copy()
        if before:
            var kept = before.value().count
            count = kept if kept == UInt32(4294967295) else kept + UInt32(1)
            since = before.value().since.copy()
        return Deferrals(count, since^, report.class_, report.reason.copy(), report.detail.copy(), attempt)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.count == other.count
            and self.since == other.since
            and self.class_ == other.class_
            and _same_text(self.reason, other.reason)
            and _same_text(self.detail, other.detail)
            and self.attempt == other.attempt
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_deferrals(a: Optional[Deferrals], b: Optional[Deferrals]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


struct PendingActivate(Copyable, Equatable, Movable):
    """The `activate` of the updater's own package that waits to be done (`Progress.activate`)."""

    var version: String
    """The version whose package is to be installed: the binary that runs."""
    var verdict_promotion_pending: Bool
    """What the `Succeeded` the `activate` ends with says of the promotion."""
    var order_id: Optional[String]
    """The coordinator's id of the order the update ran for, when it came with one: kept as `Progress.report_order_id` when the
    `activate` ends. Written only when set."""

    def __init__(out self, var version: String, verdict_promotion_pending: Bool, var order_id: Optional[String]):
        self.version = version^
        self.verdict_promotion_pending = verdict_promotion_pending
        self.order_id = order_id^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.verdict_promotion_pending == other.verdict_promotion_pending
            and _same_text(self.order_id, other.order_id)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_activate(a: Optional[PendingActivate], b: Optional[PendingActivate]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


struct AwaitingRestart(Copyable, Equatable, Movable):
    """An update of the updater itself waiting for its new binary to start."""

    var version: String
    """The version the update switched to."""
    var verdict_promotion_pending: Bool
    """What the `Succeeded` the new binary confirms says of the promotion."""
    var order_id: Optional[String]
    """The coordinator's id of the order the update ran for, when it came with one: the settlement keeps it as
    `Progress.report_order_id`, whichever binary settles it. Written only when set."""
    var next: Optional[String]
    """The version the link `next` of the binary directory was pointed at before this wait was written: set on a hand-over
    (docs/design/two-programs.md, 4.3). A wait without it was written the old way, `current` switched first. Written only when
    set."""
    var starts: Optional[UInt32]
    """How many times a binary that is not the version waited for has exec'd `next` for this wait: the hand-over's start count.
    Written only when set; none is read as no start yet."""

    def __init__(
        out self,
        var version: String,
        verdict_promotion_pending: Bool,
        var order_id: Optional[String],
        var next: Optional[String],
        starts: Optional[UInt32],
    ):
        self.version = version^
        self.verdict_promotion_pending = verdict_promotion_pending
        self.order_id = order_id^
        self.next = next^
        self.starts = starts

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.verdict_promotion_pending == other.verdict_promotion_pending
            and _same_text(self.order_id, other.order_id)
            and _same_text(self.next, other.next)
            and _same_u32(self.starts, other.starts)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_awaiting(a: Optional[AwaitingRestart], b: Optional[AwaitingRestart]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


struct Progress(Copyable, Equatable, Movable):
    """What the runner remembers between steps, besides the step."""

    var committed: Bool
    """A step reported `reversible: false`."""
    var promotion_pending: Bool
    """The last `verify` reported `promotion_pending`."""
    var then: Optional[Verdict]
    """What to report when the running `rollback` succeeds."""
    var retry: UInt32
    """How many times `rollback` or `cleanup` was run again."""
    var verify_started: Optional[Stamp]
    """When `cutover` succeeded: the verify window began."""
    var watching: Optional[Stamp]
    """When the post-success watcher began; set while it runs."""
    var reason: Optional[String]
    """The `reason` of the step that sent the update to `rollback`."""
    var awaiting_restart: Optional[AwaitingRestart]
    """The update of the updater itself is over but for the restart: its new binary is in place and has not run yet (design
    section 6.6). The record stays unfinished (`done` at `cleanup`) until the next start settles it, so that no binary that
    does not know this field reads it as succeeded. Additive: written only when set."""
    var report_order_id: Optional[String]
    """The coordinator's id of the order whose update of the updater itself this record settled
    (`RecordStore.settle_awaiting_restart`), while its verdict is still to be reported, until the coordinator acknowledges it
    (`RecordStore.verdict_acknowledged`). Additive: written only when set."""
    var activate: Optional[PendingActivate]
    """The update of the updater itself has run its new binary, which confirmed itself, and the `activate` of its own native
    package is still to be done (docs/design/packages-native.md, section 10.4, step 5): the record stays unfinished until that
    `activate` ends it (`RecordStore.settle_activate`). Additive: written only when set."""
    var detail: Optional[HookDetail]
    """The `detail` of the last line that carried one of a step that did not succeed, under that line's `reason`
    (`Progress.read_line`), which `Record.finished_detail` gives with the verdict whose reason it is. Additive."""
    var deferrals: Optional[Deferrals]
    """How `verify` has deferred in this update's verify window: how often, since when, and what its last deferral said.
    Additive."""
    var cause: Optional[HookDetail]
    """The reason and the `detail` of the failure that sent the update to `rollback`, as `reason` and `detail` held them then: a
    `rollback` that succeeds reports that failure with them, whatever its own lines said (`Progress.restore_cause`).
    Additive."""
    var stderr_tail: List[String]
    """The end of the standard error of the last step that did not succeed, empty when it wrote none: what
    `Record.finished_stderr` gives with a verdict other than `Succeeded`. Additive: written only when not empty."""
    var cause_stderr_tail: List[String]
    """`stderr_tail` as it was when the update was sent to `rollback`. Additive: written only when not empty."""
    var rollback_deferred: Optional[Stamp]
    """When the running `rollback` first deferred: its window begins then. None until it defers, and again once another
    `rollback` begins. Additive."""

    def __init__(out self):
        """The default progress: nothing committed, nothing kept."""
        self.committed = False
        self.promotion_pending = False
        self.then = None
        self.retry = 0
        self.verify_started = None
        self.watching = None
        self.reason = None
        self.awaiting_restart = None
        self.report_order_id = None
        self.activate = None
        self.detail = None
        self.deferrals = None
        self.cause = None
        self.stderr_tail = List[String]()
        self.cause_stderr_tail = List[String]()
        self.rollback_deferred = None

    def read_line(mut self, code: Optional[Int], last_line: Optional[String]) -> StepReport:
        """The report of a step that exited with `code` (none when it was killed) and wrote `last_line` (`StepReport.read()`),
        its `detail` kept (`keep_detail`) when the step did not succeed."""
        var text = String()
        if last_line:
            text = last_line.value().copy()
        var report = StepReport.read(text)
        var succeeded = False
        if code:
            succeeded = code.value() == 0
        if not succeeded:
            self.keep_detail(report)
        return report^

    def keep_detail(mut self, report: StepReport):
        """Keeps the `detail` of a hook's line `report`, under its `reason`, in place of the one kept before; a line without a
        `detail` leaves the kept one as it is."""
        if report.detail:
            self.detail = Optional[HookDetail](HookDetail(report.reason.copy(), report.detail.value().copy()))

    def keep_cause(mut self):
        """Keeps, as `cause`, the reason and the detail of the failure that sends the update to `rollback` now: `reason` and,
        when it was kept under that reason, `detail`. A detail kept under another reason is not the failure's."""
        var text = String()
        if self.detail and _same_text(self.detail.value().reason, self.reason):
            text = self.detail.value().text.copy()
        if text.byte_length() == 0:
            self.cause = None
        else:
            self.cause = Optional[HookDetail](HookDetail(self.reason.copy(), text^))
        self.cause_stderr_tail = self.stderr_tail.copy()

    def restore_cause(mut self) -> Optional[String]:
        """The reason a `rollback` that succeeded reports the failure that sent the update to it with: that failure's (`reason`),
        and its detail (`cause`) made the one kept again, so that the lines of the `rollback` (a deferral of it with a text of
        its own) do not take its place."""
        if self.cause:
            self.detail = Optional[HookDetail](self.cause.take())
        self.stderr_tail = self.cause_stderr_tail.copy()
        self.cause_stderr_tail = List[String]()
        return self.reason.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.committed == other.committed
            and self.promotion_pending == other.promotion_pending
            and _same_verdict(self.then, other.then)
            and self.retry == other.retry
            and _same_stamp(self.verify_started, other.verify_started)
            and _same_stamp(self.watching, other.watching)
            and _same_text(self.reason, other.reason)
            and _same_awaiting(self.awaiting_restart, other.awaiting_restart)
            and _same_text(self.report_order_id, other.report_order_id)
            and _same_activate(self.activate, other.activate)
            and _same_detail(self.detail, other.detail)
            and _same_deferrals(self.deferrals, other.deferrals)
            and _same_detail(self.cause, other.cause)
            and _same_list(self.stderr_tail, other.stderr_tail)
            and _same_list(self.cause_stderr_tail, other.cause_stderr_tail)
            and _same_stamp(self.rollback_deferred, other.rollback_deferred)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Activated(Copyable, Equatable, Movable):
    """How the `activate` of the updater's own package ended (`RecordStore.settle_activate`)."""

    comptime SUCCEEDED: Int = 0
    """The package is installed: `Succeeded`, with `reason` (`drift_repaired` when the package was found at a version
    hostkeeper did not set)."""
    comptime FAILED: Int = 1
    """The package could not be installed: `Failed` after the commit (the new binary runs), of `class_`, with the installer's
    `reason` (`dpkg_error`, `installer_error`)."""
    var kind: Int
    """Which end: `SUCCEEDED` or `FAILED`."""
    var class_: Class
    """`FAILED`: whom the failure is blamed on."""
    var reason: Optional[String]
    """`SUCCEEDED`: the reason, if any; `FAILED`: the installer's reason."""

    def __init__(out self, kind: Int, class_: Class, var reason: Optional[String]):
        self.kind = kind
        self.class_ = class_
        self.reason = reason^

    @staticmethod
    def succeeded(var reason: Optional[String]) -> Self:
        """The package is installed, the verdict's reason `reason`."""
        return Self(Self.SUCCEEDED, Class.RELEASE, reason^)

    @staticmethod
    def failed(class_: Class, var reason: String) -> Self:
        """The package could not be installed, of `class_`, for `reason`."""
        return Self(Self.FAILED, class_, Optional[String](reason^))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or not _same_text(self.reason, other.reason):
            return False
        return self.kind == Self.SUCCEEDED or self.class_ == other.class_

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Settlement(Equatable, ImplicitlyCopyable, Writable):
    """How an update waiting for the restart ends (`RecordStore.settle_awaiting_restart`)."""

    var _value: Int

    comptime CONFIRMED = Settlement(0)
    """The new binary runs: `Succeeded`."""
    comptime FELL_BACK = Settlement(1)
    """Another binary runs: `Failed` after the commit, of class release, `REASON_SELF_UPDATE_FALLBACK`."""
    comptime ACTIVATE = Settlement(2)
    """The new binary runs, and its own package is still to be installed (`Progress.activate`): the record stays unfinished, its
    verdict written by the `activate` (`RecordStore.settle_activate`)."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self._value == 0:
            writer.write("Confirmed")
        elif self._value == 1:
            writer.write("FellBack")
        else:
            writer.write("Activate")


struct Finished(Copyable, Equatable, Movable, Writable):
    """How an update ended: the verdict and the reason that goes with it (`Finished` of runner.rs, here so that the modules
    after this one can import it without a cycle)."""

    var verdict: Verdict
    """The verdict."""
    var reason: Optional[String]
    """The reason, when the verdict has one."""

    def __init__(out self, var verdict: Verdict, var reason: Optional[String]):
        self.verdict = verdict^
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return self.verdict == other.verdict and _same_text(self.reason, other.reason)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        writer.write("Finished { verdict: ", self.verdict, ", reason: ")
        if self.reason:
            writer.write('Some("', self.reason.value(), '")')
        else:
            writer.write("None")
        writer.write(" }")


struct Record(Copyable, Equatable, Movable):
    """The step record."""

    var schema: UInt32
    """The schema the record was written under."""
    var service: String
    """The service the update is of."""
    var target_version: String
    """The version the update moves to."""
    var artifact_digest: String
    """The digest of the artifact."""
    var tarball_digest: String
    """The sha256 of the artifact (tarball) the order names."""
    var previous_digest: Optional[String]
    """The digest of the version left, when there is one."""
    var generation: UInt64
    """The number of this update on this host; the unit names carry it."""
    var params: String
    """The params file of this update: written once, the same path for every step, removed when the update ends or is
    abandoned."""
    var step: Step
    """The step the update is at."""
    var attempt: UInt32
    """Which run of the step this is."""
    var state: State
    """Where the step is."""
    var hook: HookSel
    """Which release's hook the step runs from."""
    var progress: Progress
    """What the runner remembers between steps."""
    var order_try: Optional[UInt64]
    """The coordinator's try of the order this update runs for (`Order.try`), when the daemon was given one. Additive: a record
    written before the field existed loads with none, and a record without a try is written without the key."""
    var forced: Bool
    """A `force` of the service stopped this update (design section 5.6, step 4): the runner launches no further step of it and
    closes it `Failed`, `forced_over`. Additive: written only when set."""
    var force: Optional[ForceRecord]
    """The record is the journal of a `force`, not of a hooked update. Additive: written only when set."""
    var after_force_untold: Bool
    """The params file of this update carries `updater.after_force` and the hook has not yet run a step of it to an exit: until
    it has, the next update carries the key too (`after_force_next`). Additive: written only when set."""

    def __init__(
        out self,
        schema: UInt32,
        var service: String,
        var target_version: String,
        var artifact_digest: String,
        var tarball_digest: String,
        var previous_digest: Optional[String],
        generation: UInt64,
        var params: String,
        step: Step,
        attempt: UInt32,
        var state: State,
        hook: HookSel,
        var progress: Progress,
    ):
        """A record with its additive fields unset: no try, not forced, no force journal, nothing untold."""
        self.schema = schema
        self.service = service^
        self.target_version = target_version^
        self.artifact_digest = artifact_digest^
        self.tarball_digest = tarball_digest^
        self.previous_digest = previous_digest^
        self.generation = generation
        self.params = params^
        self.step = step
        self.attempt = attempt
        self.state = state^
        self.hook = hook
        self.progress = progress^
        self.order_try = None
        self.forced = False
        self.force = None
        self.after_force_untold = False

    def unit(self, step: Step) -> String:
        """The deterministic name of the unit a step of this update runs in."""
        return unit_name(self.service, step, self.generation)

    def finished_detail(self) -> Optional[String]:
        """The hook's `detail` of how the update ended: the kept `Progress.detail` when the record is finished with a verdict
        other than `Succeeded` and its line's `reason` is the record's (both none counts as the same), and none otherwise. A
        reason the updater gave of its own (`artifact_changed`, `forced_over`) is no line's, so a detail kept from a step
        before it is not given."""
        if not self.state.is_finished():
            return None
        if self.state.verdict.kind == VerdictKind.SUCCEEDED:
            return None
        if not self.progress.detail:
            return None
        if _same_text(self.progress.detail.value().reason, self.state.reason):
            return Optional[String](self.progress.detail.value().text.copy())
        return None

    def finished_stderr(self) -> List[String]:
        """The end of the standard error of the step that decided how the update ended (`Progress.stderr_tail`) when the record
        is finished with a verdict other than `Succeeded`, and nothing otherwise."""
        if self.state.is_finished() and self.state.verdict.kind != VerdictKind.SUCCEEDED:
            return self.progress.stderr_tail.copy()
        return List[String]()

    def after_force_next(self) -> Bool:
        """Whether the update that follows this record carries `updater.after_force`: this record is the journal of a `force`,
        which stopped whatever update the hook's record holds, or of an update that carries the key and whose hook has not yet
        run a step of it to an exit."""
        return Bool(self.force) or self.after_force_untold

    def close_forced_over(mut self):
        """Closes the update as a `force` closes one it stopped: `forced` set, and `Failed` with the reason `forced_over`, in
        the phase it had reached (after the commit once a step committed), of class environment. Nothing of the update is
        undone."""
        self.forced = True
        var phase = Phase.BEFORE_COMMIT
        if self.progress.committed:
            phase = Phase.AFTER_COMMIT
        self.state = State.finished(Verdict.failed(phase, Class.ENVIRONMENT), Optional[String](String(REASON_FORCED_OVER)))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.schema == other.schema
            and self.service == other.service
            and self.target_version == other.target_version
            and self.artifact_digest == other.artifact_digest
            and self.tarball_digest == other.tarball_digest
            and _same_text(self.previous_digest, other.previous_digest)
            and self.generation == other.generation
            and self.params == other.params
            and self.step == other.step
            and self.attempt == other.attempt
            and self.state == other.state
            and self.hook == other.hook
            and self.progress == other.progress
            and _same_u64(self.order_try, other.order_try)
            and self.forced == other.forced
            and _same_force(self.force, other.force)
            and self.after_force_untold == other.after_force_untold
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _same_force(a: Optional[ForceRecord], b: Optional[ForceRecord]) -> Bool:
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return not Bool(a) and not Bool(b)


struct Loaded(Copyable, Equatable, Movable):
    """What a state directory holds."""

    comptime ABSENT: Int = 0
    """No record."""
    comptime CURRENT: Int = 1
    """A record this binary reads and writes."""
    comptime NEWER: Int = 2
    """A record written by a newer binary: read, never changed."""
    var kind: Int
    """Which: `ABSENT`, `CURRENT` or `NEWER`."""
    var record: Optional[Record]
    """`CURRENT`: the record."""
    var schema: UInt64
    """`NEWER`: its schema."""

    def __init__(out self, kind: Int, var record: Optional[Record], schema: UInt64):
        self.kind = kind
        self.record = record^
        self.schema = schema

    @staticmethod
    def absent() -> Self:
        """No record."""
        return Self(Self.ABSENT, Optional[Record](), UInt64(0))

    @staticmethod
    def current(var record: Record) -> Self:
        """The record `record`."""
        return Self(Self.CURRENT, Optional[Record](record^), UInt64(0))

    @staticmethod
    def newer(schema: UInt64) -> Self:
        """A record of the schema `schema`, which is newer than this binary writes."""
        return Self(Self.NEWER, Optional[Record](), schema)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.CURRENT:
            return self.record.value() == other.record.value()
        if self.kind == Self.NEWER:
            return self.schema == other.schema
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct CrashPoint(Equatable, ImplicitlyCopyable, Writable):
    """A place in the writing of a record, for a test that stops the updater there."""

    comptime BEFORE_WRITE: Int = 0
    """Before the n-th write (counted from 1) touched the disk."""
    comptime AFTER_WRITE: Int = 1
    """After the n-th write was durable."""
    var kind: Int
    """`BEFORE_WRITE` or `AFTER_WRITE`."""
    var n: UInt64
    """The number of the write, counted from 1."""

    def __init__(out self, kind: Int, n: UInt64):
        self.kind = kind
        self.n = n

    @staticmethod
    def before_write(n: UInt64) -> Self:
        """Before the write number `n`."""
        return Self(Self.BEFORE_WRITE, n)

    @staticmethod
    def after_write(n: UInt64) -> Self:
        """After the write number `n`."""
        return Self(Self.AFTER_WRITE, n)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.n == other.n

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `BeforeWrite(2)`."""
        if self.kind == Self.BEFORE_WRITE:
            writer.write("BeforeWrite(", self.n, ")")
        else:
            writer.write("AfterWrite(", self.n, ")")
