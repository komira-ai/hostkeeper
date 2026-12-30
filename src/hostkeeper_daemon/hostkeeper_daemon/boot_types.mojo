# =============================================================================
# boot_types.mojo -- what the start pass reports: the stages, the outcome of each service's update, and the `BootReport`.
# =============================================================================
#
# The port of the value types of crates/hostkeeper-daemon/src/boot.rs (lines 54-285): `BOOT_ID_FILE`, `REASON_JOURNAL_UNAVAILABLE`,
# `Stage`, `Outcome`, `BootStep`, `ServiceBoot`, `journal_unavailable` and `BootReport`. The alerts of the start (`ALERT_*`,
# `alert_line`, `warn_line`) are `alerts`; `BootError` is the leaf `boot_error`; the boot pass itself is `boot`, and its helpers
# `boot_id`, `boot_rebuild`, `boot_params`, `boot_step`.
#
# Deviations from the Rust:
#   * Each enum is a struct with a `kind` and `comptime` constants, one constructor per variant, `write_to` printing Rust's
#     `Debug` text byte for byte (`Corrupt("why")`, `Interrupted { refusal: Busy, detail: "x" }`, ...) and `__eq__`.
#   * `BTreeMap<String, ServiceBoot>` is `ServiceBoots`: names kept sorted in byte order beside their entries, with `set`, `get`,
#     `of` (the tests' `services["web"]` of a report, which raises where Rust panics), `entry_or_idle` (the `entry().or_insert_with`
#     of the boot pass, by index) and `at` / `put_at` for the walk.
#   * `Option<Result<(), String>>`, `Option<Result<Settled, String>>` and `Option<Result<Option<String>, String>>` are
#     `Optional[ReadyResult]`, `Optional[SelfUpdateResult]` and `Optional[AdoptedResult]`: a struct holding the `Ok` value and the
#     `Err` text (empty `error` for `Ok` of `ReadyResult`; `error` is `Optional` where the `Ok` value is itself optional).
#   * `own_job` is absent (H29: the Mac's launchd check).
#   * `BootReport` is not `Equatable`: nothing compares two reports.
# =============================================================================

from hostkeeper_config.debug_text import debug_str
from hostkeeper_hook import Verdict
from hostkeeper_steps.layout import Settled
from hostkeeper_steps.record import Finished
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.archive_versions import ArchiveVersion
from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.package_dirs import PackageDirs
from hostkeeper_daemon.refusal import Refusal

comptime BOOT_ID_FILE = ".boot-id"
"""The file of the boot id the last start pass wrote, in the state directory beside the services' directories. It holds the id
alone. Its name begins with `.`, which no service name has, so it never takes the place of a service's directory."""

comptime REASON_JOURNAL_UNAVAILABLE = "journal_unavailable"
"""The reason of the `Deferred` of an update whose step record cannot be written."""


struct Stage(Equatable, ImplicitlyCopyable, Movable, Writable):
    """A part of the start, in the order the start runs them."""

    var kind: Int
    """Which stage."""

    comptime UNLINK_REGISTRATION_SOCKET = Stage(0)
    """A registration socket kbf's agent left is removed, before any unit is touched."""
    comptime CLEAR_POLICY_RC_D = Stage(1)
    """A `policy-rc.d` file hostkeeper wrote and a killed run left is removed, before any package-manager call."""
    comptime BEFORE_RECORDS = Stage(2)
    """The leftovers of crashed stages are removed."""
    comptime READ_RECORDS = Stage(3)
    """Every step record is read and rewritten for the resume table."""
    comptime WRITE_BOOT_ID = Stage(4)
    """The boot id is written."""
    comptime RESUME_UNINSTALLS = Stage(5)
    """Tombstoned uninstalls are resumed."""
    comptime RUN_UPDATES = Stage(6)
    """Each unfinished update runs to its verdict."""
    comptime RESTART_WATCHERS = Stage(7)
    """The post-success watchers restart."""
    comptime START_RUN_UNITS = Stage(8)
    """The run units of apt services that no enablement link starts, of each service whose hook names no `boot` step, start."""
    comptime BOOT_STEPS = Stage(9)
    """The `boot` step of each service runs."""
    comptime READY = Stage(10)
    """The readiness notice is sent."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: the variant name."""
        if self.kind == 0:
            writer.write("UnlinkRegistrationSocket")
        elif self.kind == 1:
            writer.write("ClearPolicyRcD")
        elif self.kind == 2:
            writer.write("BeforeRecords")
        elif self.kind == 3:
            writer.write("ReadRecords")
        elif self.kind == 4:
            writer.write("WriteBootId")
        elif self.kind == 5:
            writer.write("ResumeUninstalls")
        elif self.kind == 6:
            writer.write("RunUpdates")
        elif self.kind == 7:
            writer.write("RestartWatchers")
        elif self.kind == 8:
            writer.write("StartRunUnits")
        elif self.kind == 9:
            writer.write("BootSteps")
        else:
            writer.write("Ready")


struct Outcome(Copyable, Equatable, Movable, Writable):
    """What the start pass did with a service's update."""

    comptime IDLE: Int = 0
    """There was no step record, or its update had ended: nothing to resume."""
    comptime CORRUPT: Int = 1
    """The record cannot be parsed: the service is held until `clear_record` (`text`)."""
    comptime RECORD_NEWER: Int = 2
    """The record was written by a newer daemon: it is never changed, and holds the service (`schema`)."""
    comptime UNREADABLE: Int = 3
    """The record could not be read: the service is held, and the boot id is not written (`text`)."""
    comptime UNRESUMABLE: Int = 4
    """The update could not be rebuilt from the record and its version directory: it is held (`text`)."""
    comptime JOURNAL_UNAVAILABLE: Int = 5
    """The record (or the boot id) could not be written: no hook of the service ran, and its update is `Deferred` with the reason
    `journal_unavailable` (`text`)."""
    comptime FINISHED: Int = 6
    """The update ran to this verdict (`finished`)."""
    comptime UNINSTALL: Int = 7
    """The uninstall a tombstone left unfinished was resumed and ran to this verdict (`finished`). Its `boot` step does not run."""
    comptime WATCHING: Int = 8
    """The update is in the post-success watcher, which runs on a thread of the daemon."""
    comptime INTERRUPTED: Int = 9
    """The runner stopped without a verdict; the record says where (`refusal`, `detail`). After `unstopped` the service stays
    locked."""

    var kind: Int
    """Which outcome."""
    var text: String
    """`CORRUPT`, `UNREADABLE`, `UNRESUMABLE`, `JOURNAL_UNAVAILABLE`: why."""
    var schema: UInt64
    """`RECORD_NEWER`: the schema the newer daemon wrote."""
    var finished: Optional[Finished]
    """`FINISHED`, `UNINSTALL`: how it ended."""
    var refusal: Refusal
    """`INTERRUPTED`: the token."""
    var detail: String
    """`INTERRUPTED`: the text for the log."""

    def __init__(
        out self,
        kind: Int,
        text: String,
        schema: UInt64,
        var finished: Optional[Finished],
        refusal: Refusal,
        detail: String,
    ):
        self.kind = kind
        self.text = text.copy()
        self.schema = schema
        self.finished = finished^
        self.refusal = refusal
        self.detail = detail.copy()

    @staticmethod
    def _plain(kind: Int) -> Self:
        return Self(kind, String(), 0, Optional[Finished](), Refusal.INVALID_ORDER, String())

    @staticmethod
    def _with_text(kind: Int, text: String) -> Self:
        return Self(kind, text, 0, Optional[Finished](), Refusal.INVALID_ORDER, String())

    @staticmethod
    def idle() -> Self:
        """There was nothing to resume."""
        return Self._plain(Self.IDLE)

    @staticmethod
    def corrupt(why: String) -> Self:
        """The record cannot be parsed."""
        return Self._with_text(Self.CORRUPT, why)

    @staticmethod
    def record_newer(schema: UInt64) -> Self:
        """The record was written by a newer daemon, of schema `schema`."""
        return Self(Self.RECORD_NEWER, String(), schema, Optional[Finished](), Refusal.INVALID_ORDER, String())

    @staticmethod
    def unreadable(why: String) -> Self:
        """The record could not be read."""
        return Self._with_text(Self.UNREADABLE, why)

    @staticmethod
    def unresumable(why: String) -> Self:
        """The update could not be rebuilt."""
        return Self._with_text(Self.UNRESUMABLE, why)

    @staticmethod
    def journal_unavailable(why: String) -> Self:
        """The record (or the boot id) could not be written."""
        return Self._with_text(Self.JOURNAL_UNAVAILABLE, why)

    @staticmethod
    def finished_with(var finished: Finished) -> Self:
        """The update ran to `finished`."""
        return Self(Self.FINISHED, String(), 0, Optional[Finished](finished^), Refusal.INVALID_ORDER, String())

    @staticmethod
    def uninstall(var finished: Finished) -> Self:
        """The uninstall a tombstone left was resumed and ran to `finished`."""
        return Self(Self.UNINSTALL, String(), 0, Optional[Finished](finished^), Refusal.INVALID_ORDER, String())

    @staticmethod
    def watching() -> Self:
        """The update is in the post-success watcher."""
        return Self._plain(Self.WATCHING)

    @staticmethod
    def interrupted(refusal: Refusal, detail: String) -> Self:
        """The runner stopped without a verdict."""
        return Self(Self.INTERRUPTED, String(), 0, Optional[Finished](), refusal, detail)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.RECORD_NEWER:
            return self.schema == other.schema
        if self.kind == Self.FINISHED or self.kind == Self.UNINSTALL:
            if Bool(self.finished) != Bool(other.finished):
                return False
            return not Bool(self.finished) or self.finished.value() == other.finished.value()
        if self.kind == Self.INTERRUPTED:
            return self.refusal == other.refusal and self.detail == other.detail
        if self.kind == Self.CORRUPT or self.kind == Self.UNREADABLE or self.kind == Self.UNRESUMABLE:
            return self.text == other.text
        if self.kind == Self.JOURNAL_UNAVAILABLE:
            return self.text == other.text
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Idle`, `Corrupt("why")`, `RecordNewer(5)`, `Finished(Finished { ... })`,
        `Interrupted { refusal: Busy, detail: "x" }`."""
        if self.kind == Self.IDLE:
            writer.write("Idle")
        elif self.kind == Self.CORRUPT:
            writer.write("Corrupt(", debug_str(self.text), ")")
        elif self.kind == Self.RECORD_NEWER:
            writer.write("RecordNewer(", self.schema, ")")
        elif self.kind == Self.UNREADABLE:
            writer.write("Unreadable(", debug_str(self.text), ")")
        elif self.kind == Self.UNRESUMABLE:
            writer.write("Unresumable(", debug_str(self.text), ")")
        elif self.kind == Self.JOURNAL_UNAVAILABLE:
            writer.write("JournalUnavailable(", debug_str(self.text), ")")
        elif self.kind == Self.FINISHED:
            writer.write("Finished(", self.finished.value(), ")")
        elif self.kind == Self.UNINSTALL:
            writer.write("Uninstall(", self.finished.value(), ")")
        elif self.kind == Self.WATCHING:
            writer.write("Watching")
        else:
            writer.write("Interrupted { refusal: ", self.refusal, ", detail: ", debug_str(self.detail), " }")


struct BootStep(Copyable, Equatable, Movable, Writable):
    """What became of a service's `boot` step."""

    comptime NOT_RUN: Int = 0
    """Nothing to run: no `current`, or its manifest names no `boot` step."""
    comptime HELD: Int = 1
    """Not run: the service's update is unfinished, its record is held or cannot be written, or the boot id could not be
    written."""
    comptime SUCCEEDED: Int = 2
    """It ran and exited 0."""
    comptime FAILED: Int = 3
    """It failed, or could not be run (`why`): logged as an alert. Nothing is rolled back."""

    var kind: Int
    """Which."""
    var why: String
    """`FAILED`: why."""

    def __init__(out self, kind: Int, why: String):
        self.kind = kind
        self.why = why.copy()

    @staticmethod
    def not_run() -> Self:
        """Nothing to run."""
        return Self(Self.NOT_RUN, String())

    @staticmethod
    def held() -> Self:
        """Not run, the service being held."""
        return Self(Self.HELD, String())

    @staticmethod
    def succeeded() -> Self:
        """It ran and exited 0."""
        return Self(Self.SUCCEEDED, String())

    @staticmethod
    def failed(why: String) -> Self:
        """It failed, for `why`."""
        return Self(Self.FAILED, why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and (self.kind != Self.FAILED or self.why == other.why)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `NotRun`, `Held`, `Succeeded`, `Failed("why")`."""
        if self.kind == Self.NOT_RUN:
            writer.write("NotRun")
        elif self.kind == Self.HELD:
            writer.write("Held")
        elif self.kind == Self.SUCCEEDED:
            writer.write("Succeeded")
        else:
            writer.write("Failed(", debug_str(self.why), ")")


def journal_unavailable() -> Finished:
    """The verdict of an update whose record cannot be written: `Deferred`, `journal_unavailable` (the class is environment: the
    host, not the release, is at fault)."""
    return Finished(Verdict.deferred(Optional[UInt64]()), Optional[String](String(REASON_JOURNAL_UNAVAILABLE)))


def _same_action(a: Optional[ResumeAction], b: Optional[ResumeAction]) -> Bool:
    """Whether two optional resume cells are equal."""
    if Bool(a) != Bool(b):
        return False
    return not Bool(a) or a.value() == b.value()


struct ServiceBoot(Copyable, Equatable, Movable):
    """What the start did with one service."""

    var action: Optional[ResumeAction]
    """The cell of the resume table its unfinished update was in."""
    var outcome: Outcome
    """What became of the update."""
    var boot_step: BootStep
    """What became of the `boot` step."""

    def __init__(out self, var action: Optional[ResumeAction], var outcome: Outcome, var boot_step: BootStep):
        self.action = action^
        self.outcome = outcome^
        self.boot_step = boot_step^

    @staticmethod
    def idle() -> Self:
        """A service with nothing to resume."""
        return Self.of(Optional[ResumeAction](), Outcome.idle())

    @staticmethod
    def of(var action: Optional[ResumeAction], var outcome: Outcome) -> Self:
        """A service that was resumed (or not) as `action`, ended as `outcome`, its `boot` step not yet run."""
        return Self(action^, outcome^, BootStep.not_run())

    def verdict(self) -> Optional[Finished]:
        """The verdict the start reached for the service's update, if it reached one."""
        if self.outcome.kind == Outcome.FINISHED or self.outcome.kind == Outcome.UNINSTALL:
            return Optional[Finished](self.outcome.finished.value().copy())
        if self.outcome.kind == Outcome.JOURNAL_UNAVAILABLE:
            return Optional[Finished](journal_unavailable())
        return Optional[Finished]()

    def __eq__(self, other: Self) -> Bool:
        return (
            _same_action(self.action, other.action)
            and self.outcome == other.outcome
            and self.boot_step == other.boot_step
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ServiceBoots(Copyable, Movable, Sized):
    """The services of a report, by name, in byte order (`BTreeMap<String, ServiceBoot>`)."""

    var _names: List[String]
    var _entries: List[ServiceBoot]

    def __init__(out self):
        self._names = List[String]()
        self._entries = List[ServiceBoot]()

    def _find(self, service: String) -> Int:
        """The index of `service`'s entry, or the index it would be inserted at, negated and less one (`-(at + 1)`)."""
        for i in range(len(self._names)):
            if self._names[i] == service:
                return i
            if service < self._names[i]:
                return -(i + 1)
        return -(len(self._names) + 1)

    def set(mut self, service: String, var entry: ServiceBoot):
        """Sets the entry of `service`, replacing the one there."""
        var at = self._find(service)
        if at >= 0:
            self._entries[at] = entry^
            return
        var slot = -(at + 1)
        self._names.insert(slot, service.copy())
        self._entries.insert(slot, entry^)

    def get(self, service: String) -> Optional[ServiceBoot]:
        """The entry of `service`, if the report has one."""
        var at = self._find(service)
        if at < 0:
            return Optional[ServiceBoot]()
        return Optional[ServiceBoot](self._entries[at].copy())

    def of(self, service: String) raises -> ServiceBoot:
        """The entry of `service`: the tests' `services["web"]` of a report. Raises when the report has none."""
        var at = self._find(service)
        if at < 0:
            raise Error("no service " + service + " in the report")
        return self._entries[at].copy()

    def entry_or_idle(mut self, service: String) -> Int:
        """The index of the entry of `service`, made idle first when the report has none (`entry().or_insert_with`)."""
        var at = self._find(service)
        if at >= 0:
            return at
        var slot = -(at + 1)
        self._names.insert(slot, service.copy())
        self._entries.insert(slot, ServiceBoot.idle())
        return slot

    def __len__(self) -> Int:
        return len(self._names)

    def is_empty(self) -> Bool:
        """Whether the report has no service."""
        return len(self._names) == 0

    def names(self) -> List[String]:
        """The names of the services, in order."""
        return self._names.copy()

    def at(self, index: Int) -> ServiceBoot:
        """The entry at `index` of `names()`."""
        return self._entries[index].copy()

    def put_at(mut self, index: Int, var entry: ServiceBoot):
        """Replaces the entry at `index` of `names()`."""
        self._entries[index] = entry^


struct ReadyResult(Copyable, Equatable, Movable):
    """How the readiness notice went: `ok`, or the text of why it was not sent."""

    var ok: Bool
    """Whether it was sent."""
    var error: String
    """Why it was not."""

    def __init__(out self, ok: Bool, error: String):
        self.ok = ok
        self.error = error.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.ok == other.ok and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SelfUpdateResult(Copyable, Equatable, Movable):
    """What the start settled of the update of hostkeeper itself, or why it could not: `settled` when it did, else `error`."""

    var settled: Optional[Settled]
    """What it settled; none when it could not."""
    var error: String
    """Why it could not."""

    def __init__(out self, settled: Optional[Settled], error: String):
        self.settled = settled
        self.error = error.copy()

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.settled) != Bool(other.settled):
            return False
        if Bool(self.settled) and self.settled.value() != other.settled.value():
            return False
        return self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct AdoptedResult(Copyable, Equatable, Movable):
    """The version of hostkeeper's own package the start adopted (none when it adopted none), or why it could not (`error`)."""

    var version: Optional[String]
    """The version adopted."""
    var error: Optional[String]
    """Why it could not adopt; none when it could (or had nothing to)."""

    def __init__(out self, version: Optional[String], error: Optional[String]):
        self.version = version.copy()
        self.error = error.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct BootReport(Copyable, Movable):
    """What the start did."""

    var rebooted: Bool
    """The host booted since the last start pass wrote the boot id."""
    var boot_id_written: Bool
    """The boot id was written."""
    var services: ServiceBoots
    """Every service with a state directory or a package directory, by name."""
    var stages: List[Stage]
    """The parts of the start, in the order they ran."""
    var archive_versions: List[ArchiveVersion]
    """The archive versions the start deleted, or could not, after the boot pass."""
    var unit_links: List[String]
    """The dangling unit links an earlier move left that the start removed, before the boot pass."""
    var package_dirs: PackageDirs
    """The package directories an earlier release left otherwise that the start gave the modes of the store's layout, and the
    services whose archive version it opened to their users."""
    var archive_units_started: List[String]
    """The run units of an archive version the start opened that it started again."""
    var ready: Optional[ReadyResult]
    """How the readiness notice went: none before it was sent."""
    var self_update: Optional[SelfUpdateResult]
    """What the start settled of the update of hostkeeper itself that waited for the restart, or why it could not: none before
    the start did it."""
    var own_activate: Optional[OwnActivate]
    """How the start's try of the `activate` of hostkeeper's own package went: none when none waited."""
    var adopted: Optional[AdoptedResult]
    """The version of hostkeeper's own package the start adopted, none when it adopted none, or why it could not: none before
    the start looked."""

    def __init__(out self):
        self.rebooted = False
        self.boot_id_written = False
        self.services = ServiceBoots()
        self.stages = List[Stage]()
        self.archive_versions = List[ArchiveVersion]()
        self.unit_links = List[String]()
        self.package_dirs = PackageDirs()
        self.archive_units_started = List[String]()
        self.ready = Optional[ReadyResult]()
        self.self_update = Optional[SelfUpdateResult]()
        self.own_activate = Optional[OwnActivate]()
        self.adopted = Optional[AdoptedResult]()
