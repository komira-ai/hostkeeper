# =============================================================================
# maintenance_runs.mojo -- the maintenance runs the coordinator stores.
# =============================================================================
#
# The port of the data of crates/hostkeeper-coordinator/src/maintenance_runs.rs: the four string enums `Kind`, `Step`,
# `Skip` and `Act` (the `named!` macro's enums: each value has its name, which the ops state and the database's rows
# write, and a serde form that is that name), a host's turn `RunHost`, a run `Run`, `MAX_RUNS`, and their serde form
# (field names, the defaults and skips of the Rust attributes, `deny_unknown_fields`, the order of the keys).
#
# Not ported, because the store never calls them: the mapping of each enum to its proto value (`proto`), `Step::in_turn`
# and `may_start`, the order ids (`order_id`, `next_order_id`, `order_id_of`), `queue`, `refused`, `shown_step`,
# `put_back_undrained`, `put_back_before_drain`, `bakes`, the state of a run (`state_at`, `ended_at`, `halted_groups`,
# `holds_turn`, `shown`, `cancel`, `is_repair`, `holds_for_repair`, `cordons_for_repair`, `window_ended`), `prune` and
# `new_id`: the service logic of the maintenance decisions, which a later step ports with the code that calls it.
#
# `sample_runs` is the Rust test helper `maintenance_runs::tests::sample`: four runs that cover every field, for the
# tests of the stores that keep runs.
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    deny_unknown,
    field_names,
    json_array,
    json_string,
    json_strings,
    member,
    opt_u32,
    opt_u64,
    present,
    read_array,
    read_string,
    read_string_list,
    req_string,
    required,
    req_u64,
    string_or,
    struct_object,
    u32_or,
    u64_or,
)
from hostkeeper_coordinator_store._debug import debug_str

comptime MAX_RUNS: Int = 256
"""How many runs are kept: past it, the oldest runs that have ended are dropped when a run is scheduled."""


# =============================================================================
# The named enums.
# =============================================================================


def _index_of(names: List[String], name: String) -> Int:
    """The place of `name` in `names`, or -1."""
    for i in range(len(names)):
        if names[i] == name:
            return i
    return -1


def _read_named(value: JsonValue, names: List[String], ty: String) raises JsonError -> Int:
    """The place in `names` of the name the JSON string `value` holds; else the refusal of the `named!` reader:
    ``"x" is not a <ty>`` (a value that is no string is serde's `invalid type`)."""
    var name = read_string(value)
    var at = _index_of(names, name)
    if at < 0:
        raise JsonError(debug_str(name) + " is not a " + ty)
    return at


def _same[T: Equatable & Copyable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether two options are both none or hold equal values."""
    if a:
        if b:
            return a.value() == b.value()
        return False
    return not b


def _kind_names() -> List[String]:
    return ["macos", "xcode", "linux", "reboot", "probe", "repair"]


def _step_names() -> List[String]:
    return [
        "waiting",
        "staging",
        "draining",
        "applying",
        "rebooting",
        "checking",
        "putting_back",
        "done",
        "deferred",
        "halted",
        "not_back",
        "not_reached",
        "skipped",
    ]


def _skip_names() -> List[String]:
    return [
        "no_maintenance_v1", "held", "excluded", "mdm_conflict", "no_update_account", "filevault_not_ready"
    ]


def _act_names() -> List[String]:
    return ["retry", "put_back"]


@fieldwise_init
struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A kind of maintenance a run applies: `macos`, `xcode`, `linux`, `reboot`, `probe` (never due, a run of it holds no
    other kind) or `repair` (the coordinator's own cordon of one host; a run of it holds no other kind)."""

    var _index: Int

    comptime MACOS = Kind(0)
    comptime XCODE = Kind(1)
    comptime LINUX = Kind(2)
    comptime REBOOT = Kind(3)
    comptime PROBE = Kind(4)
    comptime REPAIR = Kind(5)

    @staticmethod
    def all() -> List[Kind]:
        """Every value, in order (`Kind::ALL`)."""
        var out = List[Kind]()
        for i in range(len(_kind_names())):
            out.append(Kind(i))
        return out^

    def as_str(self) -> String:
        """The name the ops state and the rows write."""
        return _kind_names()[self._index].copy()

    @staticmethod
    def parse(name: String) -> Optional[Kind]:
        """The value named `name`, if it is one (the name is case sensitive)."""
        var at = _index_of(_kind_names(), name)
        if at < 0:
            return Optional[Kind]()
        return Optional[Kind](Kind(at))

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Kind:
        """The kind a JSON string names; a name that is none is refused as `"x" is not a Kind`."""
        return Kind(_read_named(value, _kind_names(), "Kind"))

    def to_json(self) -> JsonValue:
        """The name as a JSON string."""
        return json_string(self.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct Step(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a host's turn of a run stands: `waiting`, `staging`, `draining`, `applying`, `rebooting`, `checking`,
    `putting_back`, `done`, `deferred`, `halted`, `not_back`, `not_reached` or `skipped`."""

    var _index: Int

    comptime WAITING = Step(0)
    comptime STAGING = Step(1)
    comptime DRAINING = Step(2)
    comptime APPLYING = Step(3)
    comptime REBOOTING = Step(4)
    comptime CHECKING = Step(5)
    comptime PUTTING_BACK = Step(6)
    comptime DONE = Step(7)
    comptime DEFERRED = Step(8)
    comptime HALTED = Step(9)
    comptime NOT_BACK = Step(10)
    comptime NOT_REACHED = Step(11)
    comptime SKIPPED = Step(12)

    @staticmethod
    def all() -> List[Step]:
        """Every value, in order (`Step::ALL`)."""
        var out = List[Step]()
        for i in range(len(_step_names())):
            out.append(Step(i))
        return out^

    def as_str(self) -> String:
        """The name the ops state and the rows write."""
        return _step_names()[self._index].copy()

    @staticmethod
    def parse(name: String) -> Optional[Step]:
        """The value named `name`, if it is one."""
        var at = _index_of(_step_names(), name)
        if at < 0:
            return Optional[Step]()
        return Optional[Step](Step(at))

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Step:
        """The step a JSON string names; a name that is none is refused as `"x" is not a Step`."""
        return Step(_read_named(value, _step_names(), "Step"))

    def to_json(self) -> JsonValue:
        """The name as a JSON string."""
        return json_string(self.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct Skip(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a host is left out of a run: `no_maintenance_v1`, `held`, `excluded`, `mdm_conflict`, `no_update_account` or
    `filevault_not_ready`."""

    var _index: Int

    comptime NO_MAINTENANCE_V1 = Skip(0)
    comptime HELD = Skip(1)
    comptime EXCLUDED = Skip(2)
    comptime MDM_CONFLICT = Skip(3)
    comptime NO_UPDATE_ACCOUNT = Skip(4)
    comptime FILEVAULT_NOT_READY = Skip(5)

    @staticmethod
    def all() -> List[Skip]:
        """Every value, in order (`Skip::ALL`)."""
        var out = List[Skip]()
        for i in range(len(_skip_names())):
            out.append(Skip(i))
        return out^

    def as_str(self) -> String:
        """The name the ops state and the rows write."""
        return _skip_names()[self._index].copy()

    @staticmethod
    def parse(name: String) -> Optional[Skip]:
        """The value named `name`, if it is one."""
        var at = _index_of(_skip_names(), name)
        if at < 0:
            return Optional[Skip]()
        return Optional[Skip](Skip(at))

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Skip:
        """The reason a JSON string names; a name that is none is refused as `"x" is not a Skip`."""
        return Skip(_read_named(value, _skip_names(), "Skip"))

    def to_json(self) -> JsonValue:
        """The name as a JSON string."""
        return json_string(self.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


@fieldwise_init
struct Act(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What an operator asked of a halted turn: `retry` or `put_back`."""

    var _index: Int

    comptime RETRY = Act(0)
    comptime PUT_BACK = Act(1)

    @staticmethod
    def all() -> List[Act]:
        """Every value, in order (`Act::ALL`)."""
        var out = List[Act]()
        for i in range(len(_act_names())):
            out.append(Act(i))
        return out^

    def as_str(self) -> String:
        """The name the ops state and the rows write."""
        return _act_names()[self._index].copy()

    @staticmethod
    def parse(name: String) -> Optional[Act]:
        """The value named `name`, if it is one."""
        var at = _index_of(_act_names(), name)
        if at < 0:
            return Optional[Act]()
        return Optional[Act](Act(at))

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Act:
        """The act a JSON string names; a name that is none is refused as `"x" is not a Act`."""
        return Act(_read_named(value, _act_names(), "Act"))

    def to_json(self) -> JsonValue:
        """The name as a JSON string."""
        return json_string(self.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


def _read_kinds(obj: JsonValue, key: String, strict: Bool) raises JsonError -> List[Kind]:
    """A `#[serde(default)]` `Vec<Kind>` field: empty when absent."""
    var out = List[Kind]()
    var found = member(obj, key, strict)
    if not found:
        return out^
    var elements = read_array(found.value())
    for i in range(len(elements)):
        out.append(Kind.from_json(elements[i]))
    return out^


def _kinds_json(kinds: List[Kind]) -> JsonValue:
    var items = List[JsonValue]()
    for i in range(len(kinds)):
        items.append(kinds[i].to_json())
    return json_array(items^)


# =============================================================================
# RunHost and Run.
# =============================================================================


struct RunHost(Copyable, Equatable, Movable):
    """One host's turn of a run (`RunHost`). Every field has the Rust field's name and meaning; an empty string, an empty
    list, 0 and none are what the Rust skips when it writes."""

    var host_id: String
    """The host, by node id."""
    var host_group: String
    """Its host group when the run took it; empty: none."""
    var step: Step
    """Where its turn stands."""
    var since_unix: UInt64
    """When it entered its step."""
    var kinds: List[Kind]
    """The kinds its turn applies."""
    var applied: List[Kind]
    """The kinds applied so far, in the order applied."""
    var skipped_because: Optional[Skip]
    """Why it is left out."""
    var reason: String
    """Why it halted or deferred, as its daemon words it; empty otherwise."""
    var offered_again: UInt32
    """How many times it was offered its turn again after a deferral."""
    var baked_beats: UInt32
    """Done: the healthy heartbeats in a row it has sent since."""
    var queued: Optional[Act]
    """Halted: the operator's act queued for its daemon."""
    var order_try: UInt64
    """The last try of the order of its turn the coordinator made."""

    def __init__(out self, var host_id: String, step: Step, since_unix: UInt64):
        """A turn at `step` since `since_unix`, with every other field at its default (what the Rust test helper `host`
        builds)."""
        self.host_id = host_id^
        self.host_group = String()
        self.step = step
        self.since_unix = since_unix
        self.kinds = List[Kind]()
        self.applied = List[Kind]()
        self.skipped_because = Optional[Skip]()
        self.reason = String()
        self.offered_again = 0
        self.baked_beats = 0
        self.queued = Optional[Act]()
        self.order_try = 0

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The turn a JSON object (or its array form) says. A key it does not know is refused (`deny_unknown_fields`);
        `host_id`, `step` and `since_unix` are required."""
        var value = struct_object(
            raw,
            "struct RunHost",
            "host_id host_group? step since_unix kinds? applied? skipped_because? reason? offered_again? baked_beats?"
            " queued? order_try?",
            strict,
        )
        deny_unknown(
            value,
            field_names(
                "host_id host_group step since_unix kinds applied skipped_because reason offered_again baked_beats"
                " queued order_try"
            ),
        )
        var host_id = req_string(value, "host_id", strict)
        var host_group = string_or(value, "host_group", String(), strict)
        var step = Step.from_json(required(value, "step", strict))
        var since_unix = req_u64(value, "since_unix", strict)
        var out = Self(host_id^, step, since_unix)
        out.host_group = host_group^
        out.kinds = _read_kinds(value, "kinds", strict)
        out.applied = _read_kinds(value, "applied", strict)
        var skipped = present(value, "skipped_because", strict)
        if skipped:
            out.skipped_because = Optional[Skip](Skip.from_json(skipped.value()))
        out.reason = string_or(value, "reason", String(), strict)
        out.offered_again = u32_or(value, "offered_again", 0, strict)
        out.baked_beats = u32_or(value, "baked_beats", 0, strict)
        var queued = present(value, "queued", strict)
        if queued:
            out.queued = Optional[Act](Act.from_json(queued.value()))
        out.order_try = u64_or(value, "order_try", 0, strict)
        return out^

    def to_json(self) -> JsonValue:
        """The turn as serde writes it: the keys in declaration order, a key skipped when empty, 0 or none."""
        var w = ObjectWriter(False)
        w.put_string("host_id", self.host_id)
        if self.host_group.byte_length() > 0:
            w.put_string("host_group", self.host_group)
        w.put("step", self.step.to_json())
        w.put_u64("since_unix", self.since_unix)
        w.put_unless_empty("kinds", _kinds_json(self.kinds))
        w.put_unless_empty("applied", _kinds_json(self.applied))
        if self.skipped_because:
            w.put("skipped_because", self.skipped_because.value().to_json())
        if self.reason.byte_length() > 0:
            w.put_string("reason", self.reason)
        if self.offered_again != 0:
            w.put_u32("offered_again", self.offered_again)
        if self.baked_beats != 0:
            w.put_u32("baked_beats", self.baked_beats)
        if self.queued:
            w.put("queued", self.queued.value().to_json())
        if self.order_try != 0:
            w.put_u64("order_try", self.order_try)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.host_group == other.host_group
            and self.step == other.step
            and self.since_unix == other.since_unix
            and self.kinds == other.kinds
            and self.applied == other.applied
            and _same(self.skipped_because, other.skipped_because)
            and self.reason == other.reason
            and self.offered_again == other.offered_again
            and self.baked_beats == other.baked_beats
            and _same(self.queued, other.queued)
            and self.order_try == other.order_try
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Run(Copyable, Equatable, Movable):
    """A maintenance run, as the coordinator stores it (`Run`). Every field has the Rust field's name and meaning."""

    var id: String
    """Its id: the `run_id` of each host's `maintain` order."""
    var kinds: List[Kind]
    """The kinds it applies, as scheduled; empty: every kind due on each host."""
    var host_ids: List[String]
    """The hosts it was scheduled on; empty when it names a host group."""
    var host_group: String
    """The host group it was scheduled on; empty when it names hosts."""
    var window_start_unix: UInt64
    """When its window opens; 0: when it was scheduled."""
    var window_end_unix: UInt64
    """When its window ends; 0: no end."""
    var batch: Optional[UInt32]
    """How many hosts of each group at once; none: each group's `batch`."""
    var drain_deadline_secs: Optional[UInt64]
    """How long a drain may wait; 0: no deadline; none: each group's."""
    var take_last_host: Bool
    """Whether it may take every host of a group."""
    var reason: String
    """Why it was scheduled."""
    var by: String
    """Who scheduled it."""
    var scheduled_unix: UInt64
    """When it was scheduled."""
    var cancelled_unix: Optional[UInt64]
    """When an operator cancelled it; none while no one has."""
    var xcode_sha256: String
    """For a run of `probe` that checks an Xcode archive: its SHA-256. Empty: none."""
    var hosts: List[RunHost]
    """Its hosts, by node id."""

    def __init__(out self, var id: String, var reason: String, var by: String, scheduled_unix: UInt64):
        """A run with the four required fields and every other field at its default (what the Rust test helper `run`
        builds, with no hosts)."""
        self.id = id^
        self.kinds = List[Kind]()
        self.host_ids = List[String]()
        self.host_group = String()
        self.window_start_unix = 0
        self.window_end_unix = 0
        self.batch = Optional[UInt32]()
        self.drain_deadline_secs = Optional[UInt64]()
        self.take_last_host = False
        self.reason = reason^
        self.by = by^
        self.scheduled_unix = scheduled_unix
        self.cancelled_unix = Optional[UInt64]()
        self.xcode_sha256 = String()
        self.hosts = List[RunHost]()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The run a JSON object (or its array form) says. A key it does not know is refused (`deny_unknown_fields`);
        `id`, `reason`, `by` and `scheduled_unix` are required."""
        var value = struct_object(
            raw,
            "struct Run",
            "id kinds? host_ids? host_group? window_start_unix? window_end_unix? batch? drain_deadline_secs?"
            " take_last_host? reason by scheduled_unix cancelled_unix? xcode_sha256? hosts?",
            strict,
        )
        deny_unknown(
            value,
            field_names(
                "id kinds host_ids host_group window_start_unix window_end_unix batch drain_deadline_secs"
                " take_last_host reason by scheduled_unix cancelled_unix xcode_sha256 hosts"
            ),
        )
        var id = req_string(value, "id", strict)
        var kinds = _read_kinds(value, "kinds", strict)
        var host_ids = List[String]()
        var named = member(value, "host_ids", strict)
        if named:
            host_ids = read_string_list(named.value())
        var host_group = string_or(value, "host_group", String(), strict)
        var window_start = u64_or(value, "window_start_unix", 0, strict)
        var window_end = u64_or(value, "window_end_unix", 0, strict)
        var batch = opt_u32(value, "batch", strict)
        var drain = opt_u64(value, "drain_deadline_secs", strict)
        var take_last = bool_or(value, "take_last_host", False, strict)
        var reason = req_string(value, "reason", strict)
        var by = req_string(value, "by", strict)
        var scheduled = req_u64(value, "scheduled_unix", strict)
        var cancelled = opt_u64(value, "cancelled_unix", strict)
        var xcode = string_or(value, "xcode_sha256", String(), strict)
        var hosts = List[RunHost]()
        var listed = member(value, "hosts", strict)
        if listed:
            var elements = read_array(listed.value())
            for i in range(len(elements)):
                hosts.append(RunHost.from_json(elements[i], strict))
        var out = Self(id^, reason^, by^, scheduled)
        out.kinds = kinds^
        out.host_ids = host_ids^
        out.host_group = host_group^
        out.window_start_unix = window_start
        out.window_end_unix = window_end
        out.batch = batch
        out.drain_deadline_secs = drain
        out.take_last_host = take_last
        out.cancelled_unix = cancelled
        out.xcode_sha256 = xcode^
        out.hosts = hosts^
        return out^

    def to_json(self) -> JsonValue:
        """The run as serde writes it: the keys in declaration order, a key skipped when empty, 0, false or none (a drain
        deadline of 0 is kept: it means no deadline); `hosts` is always written."""
        var w = ObjectWriter(False)
        w.put_string("id", self.id)
        w.put_unless_empty("kinds", _kinds_json(self.kinds))
        w.put_unless_empty("host_ids", json_strings(self.host_ids))
        if self.host_group.byte_length() > 0:
            w.put_string("host_group", self.host_group)
        if self.window_start_unix != 0:
            w.put_u64("window_start_unix", self.window_start_unix)
        if self.window_end_unix != 0:
            w.put_u64("window_end_unix", self.window_end_unix)
        if self.batch:
            w.put_u32("batch", self.batch.value())
        if self.drain_deadline_secs:
            w.put_u64("drain_deadline_secs", self.drain_deadline_secs.value())
        if self.take_last_host:
            w.put_bool("take_last_host", True)
        w.put_string("reason", self.reason)
        w.put_string("by", self.by)
        w.put_u64("scheduled_unix", self.scheduled_unix)
        if self.cancelled_unix:
            w.put_u64("cancelled_unix", self.cancelled_unix.value())
        if self.xcode_sha256.byte_length() > 0:
            w.put_string("xcode_sha256", self.xcode_sha256)
        var hosts = List[JsonValue]()
        for i in range(len(self.hosts)):
            hosts.append(self.hosts[i].to_json())
        w.put("hosts", json_array(hosts^))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.kinds == other.kinds
            and self.host_ids == other.host_ids
            and self.host_group == other.host_group
            and self.window_start_unix == other.window_start_unix
            and self.window_end_unix == other.window_end_unix
            and _same(self.batch, other.batch)
            and _same(self.drain_deadline_secs, other.drain_deadline_secs)
            and self.take_last_host == other.take_last_host
            and self.reason == other.reason
            and self.by == other.by
            and self.scheduled_unix == other.scheduled_unix
            and _same(self.cancelled_unix, other.cancelled_unix)
            and self.xcode_sha256 == other.xcode_sha256
            and self.hosts == other.hosts
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# =============================================================================
# The sample runs.
# =============================================================================


def _one_kind(kind: Kind) -> List[Kind]:
    var out = List[Kind]()
    out.append(kind)
    return out^


def _one_text(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def _turn(id: String, group: String, step: Step, since: UInt64, kinds: List[Kind]) -> RunHost:
    var host = RunHost(id.copy(), step, since)
    host.host_group = group.copy()
    host.kinds = kinds.copy()
    return host^


def _left_out(id: String, group: String, why: Skip, kinds: List[Kind]) -> RunHost:
    var host = _turn(id, group, Step.SKIPPED, 0, kinds)
    host.skipped_because = Optional[Skip](why)
    return host^


def sample_runs() -> List[Run]:
    """A few runs for the tests of the stores that keep runs (`maintenance_runs::tests::sample`): they round-trip
    exactly. The first names hosts and has a window, a batch, a drain deadline of 0 and takes the last host; its hosts,
    sorted by id, are waiting, left out for each `Skip` (one without a group), not reached, and waiting with `macos` left
    out. The second names a host group, has no window, batch or drain deadline, was cancelled, and has a done host that
    applied kinds and baked 2 heartbeats, and a halted one with a reason. The third names one host, has a batch of 1 and
    a drain deadline of 900, an Xcode digest, and a host staging under its turn's second offer. The fourth is a repair
    run: one host, the last host taken, its host halted held for repair."""
    var none = List[Kind]()
    var first = Run("run-1900000000-1", "kernel patch", "operator ana", 1_900_000_000)
    first.kinds = [Kind.MACOS, Kind.LINUX]
    first.host_ids = [
        "host-a", "host-b", "host-c", "host-d", "host-e", "host-e1", "host-e2", "host-e3"
    ]
    first.window_start_unix = 1_900_000_100
    first.window_end_unix = 1_900_003_600
    first.batch = Optional[UInt32](2)
    first.drain_deadline_secs = Optional[UInt64](0)
    first.take_last_host = True
    first.hosts.append(_turn("host-a", "web", Step.WAITING, 0, [Kind.MACOS, Kind.LINUX]))
    first.hosts.append(_left_out("host-b", "web", Skip.NO_MAINTENANCE_V1, _one_kind(Kind.LINUX)))
    first.hosts.append(_left_out("host-c", "db", Skip.HELD, none))
    first.hosts.append(_left_out("host-d", "", Skip.EXCLUDED, none))
    first.hosts.append(_turn("host-e", "web", Step.NOT_REACHED, 1_900_000_050, _one_kind(Kind.MACOS)))
    first.hosts.append(_left_out("host-e1", "web", Skip.MDM_CONFLICT, _one_kind(Kind.MACOS)))
    var e2 = _turn("host-e2", "web", Step.WAITING, 0, _one_kind(Kind.XCODE))
    e2.skipped_because = Optional[Skip](Skip.NO_UPDATE_ACCOUNT)
    first.hosts.append(e2^)
    first.hosts.append(_left_out("host-e3", "web", Skip.FILEVAULT_NOT_READY, _one_kind(Kind.MACOS)))

    var second = Run("run-1900000050-1", "put back", "token ci", 1_900_000_050)
    second.host_group = "web"
    second.cancelled_unix = Optional[UInt64](1_900_000_200)
    var done = _turn("host-f", "web", Step.DONE, 1_900_000_150, [Kind.LINUX, Kind.REBOOT])
    done.applied = [Kind.LINUX, Kind.REBOOT]
    done.baked_beats = 2
    second.hosts.append(done^)
    var halted = _turn("host-g", "web", Step.HALTED, 1_900_000_160, _one_kind(Kind.LINUX))
    halted.reason = "drain failed"
    second.hosts.append(halted^)
    second.hosts.append(_turn("host-h", "web", Step.NOT_REACHED, 1_900_000_200, _one_kind(Kind.LINUX)))

    var third = Run("run-1900000090-2", "check", "operator ana", 1_900_000_090)
    third.kinds = _one_kind(Kind.PROBE)
    third.host_ids = _one_text("host-i")
    third.batch = Optional[UInt32](1)
    third.drain_deadline_secs = Optional[UInt64](900)
    third.xcode_sha256 = String("0123456789abcdef") * 4
    var staging = _turn("host-i", "mac", Step.STAGING, 1_900_000_100, _one_kind(Kind.PROBE))
    staging.offered_again = 1
    third.hosts.append(staging^)

    var fourth = Run(
        "run-1900000300-1", "repair: hardware_fault memory_uncorrectable/DIMM D1", "coordinator", 1_900_000_300
    )
    fourth.kinds = _one_kind(Kind.REPAIR)
    fourth.host_ids = _one_text("host-j")
    fourth.drain_deadline_secs = Optional[UInt64](0)
    fourth.take_last_host = True
    var repair = _turn("host-j", "web", Step.HALTED, 1_900_000_400, _one_kind(Kind.REPAIR))
    repair.reason = "held_for_repair"
    fourth.hosts.append(repair^)

    var out = List[Run]()
    out.append(first^)
    out.append(second^)
    out.append(third^)
    out.append(fourth^)
    return out^
