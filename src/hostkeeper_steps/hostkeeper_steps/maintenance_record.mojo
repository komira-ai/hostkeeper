# =============================================================================
# maintenance_record.mojo -- the maintenance run record: one host's turn of one run, and the rules every record keeps.
# =============================================================================
#
# The port of record.rs lines 1-246 of crates/hostkeeper-steps/src/maintenance/ (the constants, `Kind`, `RunStep`,
# `KindProgress`, `MaintenanceRecord` and `InvalidRecord`); the record's file is `maintenance_store`, its JSON
# `maintenance_json`. The record is a FORMAT shared with the Rust daemon (B8): the six kinds, the six steps and the
# member names are the ones serde writes, and every kind is kept, the macOS ones too (a record of a Mac turn reads and
# writes; what runs it is the hook of `hostkeeper_daemon_maintenance`, whose kinds include the Mac's).
#
# Deviations from the Rust:
#   * enums are structs over `comptime` Int constants (as `record.State`); `Kind` orders by its ordinal, which is the
#     order a run applies the kinds in (derive(Ord) of the Rust enum);
#   * `Kind.name()` is the `Display` text and the serde word, one and the same; `RunStep.name()` is the serde word (the
#     Rust `Debug` text is `PutBack`, which no one reads);
#   * `following` is public (Rust: `pub(super)`) because `maintenance_machine` is a separate module;
#   * `InvalidRecord` is a struct with a `kind` and its text (the Rust enum's variants carry `&'static str`/`String`);
#   * `MaintenanceRecord.new()` takes `kinds` as a list and sorts a copy (a stable insertion sort by ordinal: Mojo's `sort`
#     of a `List` of a non-`Comparable` struct is not used);
#   * the equality of a record is written out member by member (a list of services is compared by name).
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.clock import BootId

comptime MAINTENANCE_SCHEMA: UInt32 = 1
"""The schema this binary writes."""
comptime MAINTENANCE_DIR = "maintenance"
"""The directory of the record, beside the daemon's state directory."""
comptime MAINTENANCE_RECORD_FILE = "maintenance-record.json"
"""The record's file name in `MAINTENANCE_DIR`."""
comptime MAINTENANCE_CORRUPT_FILE = "maintenance-record.json.corrupt"
"""The name a record that does not read is kept under by `MaintenanceStore.clear_record`, beside where it was."""
comptime HELD_FOR_REPAIR = "held_for_repair"
"""Why a drained turn of `Kind REPAIR` stands halted: it is held for repair until an operator puts it back."""


struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A kind of maintenance, in the order a run applies them: macOS before Xcode (a new Xcode can need a newer macOS), and
    a Linux update before a reboot with nothing to install."""

    comptime MACOS: Int = 0
    """A macOS update or upgrade."""
    comptime XCODE: Int = 1
    """An Xcode install, removal or switch of the default."""
    comptime LINUX: Int = 2
    """A Linux package update."""
    comptime REBOOT: Int = 3
    """A reboot the host needs, with nothing to install."""
    comptime PROBE: Int = 4
    """A probe: read-only programs run on the drained host, nothing installed. A run of it holds no other kind."""
    comptime REPAIR: Int = 5
    """A repair cordon: the host is drained and held, with no stage, no apply and no check, until an operator puts it back.
    The coordinator orders it alone."""
    var ordinal: Int
    """0..5: which kind, in the order a run applies them."""

    def __init__(out self, ordinal: Int):
        self.ordinal = ordinal

    @staticmethod
    def macos() -> Self:
        return Self(Self.MACOS)

    @staticmethod
    def xcode() -> Self:
        return Self(Self.XCODE)

    @staticmethod
    def linux() -> Self:
        return Self(Self.LINUX)

    @staticmethod
    def reboot() -> Self:
        return Self(Self.REBOOT)

    @staticmethod
    def probe() -> Self:
        return Self(Self.PROBE)

    @staticmethod
    def repair() -> Self:
        return Self(Self.REPAIR)

    @staticmethod
    def names() -> List[String]:
        """The six words, in kind order (serde's `expected` list of `unknown variant`)."""
        return ["macos", "xcode", "linux", "reboot", "probe", "repair"]

    @staticmethod
    def from_name(name: String) -> Optional[Kind]:
        """The kind the word `name` names; none for another."""
        var words = Self.names()
        for i in range(len(words)):
            if words[i] == name:
                return Optional[Kind](Kind(i))
        return None

    def name(self) -> String:
        """The word of the kind: its `Display` text and its serde word."""
        var words = Self.names()
        if self.ordinal >= 0 and self.ordinal < len(words):
            return words[self.ordinal]
        return String()

    def __lt__(self, other: Self) -> Bool:
        return self.ordinal < other.ordinal

    def __le__(self, other: Self) -> Bool:
        return self.ordinal <= other.ordinal

    def __eq__(self, other: Self) -> Bool:
        return self.ordinal == other.ordinal

    def __ne__(self, other: Self) -> Bool:
        return self.ordinal != other.ordinal

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct RunStep(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a host's turn is in the sequence of section 5.2 of the design."""

    comptime STAGE: Int = 0
    """The maintenance hook's `prepare`: check the space and download."""
    comptime DRAIN: Int = 1
    """Each service's `drain`, in the group's package order."""
    comptime APPLY: Int = 2
    """The maintenance hook's `cutover <kind>`, once per kind, with its reboot."""
    comptime CHECK: Int = 3
    """The maintenance hook's `verify`."""
    comptime PUT_BACK: Int = 4
    """Each drained service's `resume`, in reverse order."""
    comptime DONE: Int = 5
    """The turn is over."""
    var ordinal: Int
    """0..5: which step."""

    def __init__(out self, ordinal: Int):
        self.ordinal = ordinal

    @staticmethod
    def stage() -> Self:
        return Self(Self.STAGE)

    @staticmethod
    def drain() -> Self:
        return Self(Self.DRAIN)

    @staticmethod
    def apply() -> Self:
        return Self(Self.APPLY)

    @staticmethod
    def check() -> Self:
        return Self(Self.CHECK)

    @staticmethod
    def put_back() -> Self:
        return Self(Self.PUT_BACK)

    @staticmethod
    def done() -> Self:
        return Self(Self.DONE)

    @staticmethod
    def names() -> List[String]:
        """The six serde words, in step order."""
        return ["stage", "drain", "apply", "check", "put_back", "done"]

    @staticmethod
    def from_name(name: String) -> Optional[RunStep]:
        """The step the serde word `name` names; none for another."""
        var words = Self.names()
        for i in range(len(words)):
            if words[i] == name:
                return Optional[RunStep](RunStep(i))
        return None

    def name(self) -> String:
        """The serde word of the step."""
        var words = Self.names()
        if self.ordinal >= 0 and self.ordinal < len(words):
            return words[self.ordinal]
        return String()

    def following(self) -> RunStep:
        """The step after this one; `PUT_BACK` and `DONE` give `DONE`, the last being its own."""
        if self.ordinal >= Self.PUT_BACK:
            return Self.done()
        return Self(self.ordinal + 1)

    def __eq__(self, other: Self) -> Bool:
        return self.ordinal == other.ordinal

    def __ne__(self, other: Self) -> Bool:
        return self.ordinal != other.ordinal

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def _same_boot(a: Optional[BootId], b: Optional[BootId]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _same_text(a: Optional[String], b: Optional[String]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


def _same_services(a: List[ServiceName], b: List[ServiceName]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _applied_text(applied: Bool) -> String:
    """The text a debug line adds to a kind that is applied."""
    if applied:
        return " (applied)"
    return String()


struct KindProgress(Copyable, Equatable, Movable, Writable):
    """One kind of a run and how far it got."""

    var kind: Kind
    var applied: Bool
    """The kind is applied: its `cutover` ended well and, when it rebooted, the host came back on a new boot."""
    var reboot_under_way: Optional[BootId]
    """The kind's reboot is under way: the boot id the host had before it. Written only when set."""

    def __init__(out self, kind: Kind, applied: Bool, var reboot_under_way: Optional[BootId]):
        self.kind = kind
        self.applied = applied
        self.reboot_under_way = reboot_under_way^

    @staticmethod
    def fresh(kind: Kind) -> Self:
        """Nothing applied, no reboot under way."""
        return Self(kind, False, None)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.applied == other.applied
            and _same_boot(self.reboot_under_way, other.reboot_under_way)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.kind, _applied_text(self.applied))
        if self.reboot_under_way:
            writer.write(" (reboot under way from ", self.reboot_under_way.value(), ")")


struct InvalidRecord(Copyable, Equatable, Movable, Writable):
    """A record that breaks a rule of `MaintenanceRecord.check`."""

    comptime EMPTY_ID: Int = 0
    """`run_id` or `order_id` is empty."""
    comptime NO_KINDS: Int = 1
    """No kind."""
    comptime KINDS: Int = 2
    """A kind named twice, or the kinds out of the order they are applied in."""
    comptime REPEATED_SERVICE: Int = 3
    """A service named twice in `services`."""
    comptime DRAINED_NOT_PLANNED: Int = 4
    """`drained` is not the first services of `services`."""
    var kind: Int
    """Which rule: `EMPTY_ID` ... `DRAINED_NOT_PLANNED`."""
    var text: String
    """`EMPTY_ID`: `run_id` or `order_id`; `KINDS`: the kinds named, joined by ", "; `REPEATED_SERVICE`: the service."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def empty_id(which: String) -> Self:
        """The id `which` (`run_id` or `order_id`) is empty."""
        return Self(Self.EMPTY_ID, which)

    @staticmethod
    def no_kinds() -> Self:
        return Self(Self.NO_KINDS, String())

    @staticmethod
    def kinds(named: String) -> Self:
        """The kinds, as they stand (`named` joins their words with ", "), are not each named once in order."""
        return Self(Self.KINDS, named)

    @staticmethod
    def repeated_service(service: String) -> Self:
        return Self(Self.REPEATED_SERVICE, service)

    @staticmethod
    def drained_not_planned() -> Self:
        return Self(Self.DRAINED_NOT_PLANNED, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `#[error]` texts, word for word."""
        if self.kind == Self.EMPTY_ID:
            writer.write("the maintenance record's ", self.text, " is empty")
        elif self.kind == Self.NO_KINDS:
            writer.write("the maintenance record names no kind")
        elif self.kind == Self.KINDS:
            writer.write("the maintenance record's kinds are not each named once, macos first: ", self.text)
        elif self.kind == Self.REPEATED_SERVICE:
            writer.write("the maintenance record names the service ", self.text, " twice")
        else:
            writer.write("the maintenance record's drained services are not the first of its services")


def _sorted(kinds: List[Kind]) -> List[Kind]:
    """A copy of `kinds` in apply order: a stable insertion sort by ordinal."""
    var out = List[Kind]()
    for i in range(len(kinds)):
        var at = len(out)
        while at > 0 and kinds[i] < out[at - 1]:
            at -= 1
        out.insert(at, kinds[i])
    return out^


def _starts_with(services: List[ServiceName], drained: List[ServiceName]) -> Bool:
    """Whether `drained` is the first of `services`, in the same order."""
    if len(drained) > len(services):
        return False
    for i in range(len(drained)):
        if services[i] != drained[i]:
            return False
    return True


struct MaintenanceRecord(Copyable, Equatable, Movable, Writable):
    """The maintenance run record: one host's turn of one run."""

    var schema: UInt32
    var run_id: String
    """The run's id (`Maintain.run_id`)."""
    var order_id: String
    """The id of the `maintain` order the turn was taken by (`Order.order_id`)."""
    var order_try: UInt64
    """The coordinator's try of that order (`Order.try`)."""
    var kinds: List[KindProgress]
    """The kinds of the run, in the order they are applied."""
    var services: List[ServiceName]
    """The services to drain, in the group's package order."""
    var drained: List[ServiceName]
    """The services whose `drain` was launched and whose `resume` has not ended: always the first ones of `services`."""
    var step: RunStep
    var running: Bool
    """The step's launch was written and its end was not."""
    var deferred: Optional[String]
    """Why the turn is deferred: once the drained services are put back it ends deferred. Written only when set."""
    var halted: Optional[String]
    """Why the turn halted: nothing more runs. Written only when set."""
    var put_back: Optional[String]
    """The reason of the halt an operator's Put back ended. Written only when set."""

    def __init__(
        out self,
        schema: UInt32,
        var run_id: String,
        var order_id: String,
        order_try: UInt64,
        var kinds: List[KindProgress],
        var services: List[ServiceName],
        var drained: List[ServiceName],
        step: RunStep,
        running: Bool,
        var deferred: Optional[String],
        var halted: Optional[String],
        var put_back: Optional[String],
    ):
        """Every member given, as the JSON reader has them; nothing is checked."""
        self.schema = schema
        self.run_id = run_id^
        self.order_id = order_id^
        self.order_try = order_try
        self.kinds = kinds^
        self.services = services^
        self.drained = drained^
        self.step = step
        self.running = running
        self.deferred = deferred^
        self.halted = halted^
        self.put_back = put_back^

    @staticmethod
    def new(
        run_id: String, order_id: String, order_try: UInt64, kinds: List[Kind], var services: List[ServiceName]
    ) raises InvalidRecord -> MaintenanceRecord:
        """The record of a new turn: schema `MAINTENANCE_SCHEMA`, at `STAGE`, nothing launched, nothing applied or drained.
        `kinds` may come in any order; the record keeps them in the order they are applied."""
        var progress = List[KindProgress]()
        var sorted = _sorted(kinds)
        for i in range(len(sorted)):
            progress.append(KindProgress.fresh(sorted[i]))
        var record = MaintenanceRecord(
            MAINTENANCE_SCHEMA,
            run_id.copy(),
            order_id.copy(),
            order_try,
            progress^,
            services^,
            List[ServiceName](),
            RunStep.stage(),
            False,
            None,
            None,
            None,
        )
        record.check()
        return record^

    def repairs(self) -> Bool:
        """Whether the turn is a repair cordon: its kinds hold `Kind REPAIR`. Such a turn runs no stage, no apply and no
        check: it drains, then stands halted `HELD_FOR_REPAIR` until an operator's Put back, and is never retried."""
        for i in range(len(self.kinds)):
            if self.kinds[i].kind == Kind.repair():
                return True
        return False

    def check(self) raises InvalidRecord:
        """The rules every record keeps: both ids given; one kind at least, each once, in the order they are applied; each
        service once; the drained services the first of the services."""
        if self.run_id.byte_length() == 0:
            raise InvalidRecord.empty_id("run_id")
        if self.order_id.byte_length() == 0:
            raise InvalidRecord.empty_id("order_id")
        if len(self.kinds) == 0:
            raise InvalidRecord.no_kinds()
        for i in range(1, len(self.kinds)):
            if not (self.kinds[i - 1].kind < self.kinds[i].kind):
                var named = String()
                for k in range(len(self.kinds)):
                    if k > 0:
                        named += ", "
                    named += self.kinds[k].kind.name()
                raise InvalidRecord.kinds(named)
        for at in range(len(self.services)):
            for earlier in range(at):
                if self.services[earlier] == self.services[at]:
                    raise InvalidRecord.repeated_service(self.services[at].as_str())
        if not _starts_with(self.services, self.drained):
            raise InvalidRecord.drained_not_planned()

    def __eq__(self, other: Self) -> Bool:
        if len(self.kinds) != len(other.kinds):
            return False
        for i in range(len(self.kinds)):
            if self.kinds[i] != other.kinds[i]:
                return False
        return (
            self.schema == other.schema
            and self.run_id == other.run_id
            and self.order_id == other.order_id
            and self.order_try == other.order_try
            and _same_services(self.services, other.services)
            and _same_services(self.drained, other.drained)
            and self.step == other.step
            and self.running == other.running
            and _same_text(self.deferred, other.deferred)
            and _same_text(self.halted, other.halted)
            and _same_text(self.put_back, other.put_back)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """A one-line debug text: the run, the step, whether it runs, and the kinds with how far each got."""
        writer.write("MaintenanceRecord(run_id=", self.run_id, ", step=", self.step)
        if self.running:
            writer.write(" running")
        writer.write(", kinds=[")
        for i in range(len(self.kinds)):
            if i > 0:
                writer.write(", ")
            writer.write(self.kinds[i])
        writer.write("])")
