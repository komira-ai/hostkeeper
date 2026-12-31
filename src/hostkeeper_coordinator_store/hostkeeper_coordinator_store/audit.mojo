# =============================================================================
# audit.mojo -- the audit entry, the audit line, and the filter and query that pick entries.
# =============================================================================
#
# The port of the types of crates/hostkeeper-coordinator/src/audit_file.rs (`Detail`, `AuditLine` with `of` and
# `into_logged`, `Logged`, `Actor`, `Filter` with `keeps`, `Query`) and of `AuditEntry`, `AuditEntry::new` and
# `AUDIT_RING` of crates/hostkeeper-coordinator/src/ops.rs. Also ported: the `AuditBy` trait (who made a change: a name and
# the API token it called with; `Named` is the Rust impl for a plain name) with `AuditEntry.of`, and `announce`
# (ops.rs: the line the operations store logs for each entry it lands, on the target `hostkeeper_coordinator::audit`;
# komira `log` has no `target:` argument, so the target is the first field of the line). Not ported: the audit file's
# segments, rotation, readers and torn lines (the files backend is not ported, Decision D5).
#
# The serde forms are kept: an `AuditEntry` as the ops state's ring holds it (`deny_unknown_fields`; `subject`,
# `source` and `api_token` are `#[serde(skip)]`, so neither written nor accepted), an `AuditLine` as the audit file
# holds it (five keys in order; `detail` keeps the keys it has; a key it does not know is passed over).
# =============================================================================

from json import JsonValue
from log import ArgStr, ArgU64, Field, info

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    json_string,
    json_u64,
    opt_string,
    req_string,
    req_u64,
    required,
    struct_object,
)

comptime AUDIT_RING: Int = 64
"""How many changes the ops state's ring remembers."""

comptime COORDINATOR_NAME: StaticString = "coordinator"
"""The name the coordinator's own changes are made under (`reconcile::COORDINATOR`)."""

comptime CI_NAME: StaticString = "ci"
"""The name CI's changes are made under (`reconcile::CI`)."""


def _same(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional strings are both none or both the same text."""
    if not a:
        return not b
    if not b:
        return False
    return a.value() == b.value()


def _json_of(text: Optional[String]) -> Optional[JsonValue]:
    """The JSON text of an optional string, none when it is none."""
    if not text:
        return Optional[JsonValue]()
    return Optional[JsonValue](json_string(text.value()))


def _write_field(mut writer: Some[Writer], name: StaticString, text: Optional[String]):
    """Writes ` name: "text"` for a field that is there."""
    if text:
        writer.write(" ", name, "=", text.value())


trait AuditBy:
    """Who made a change (`AuditBy`): a name, and the API token the change was called with, if any."""

    def by_name(self) -> String:
        """The name the change is made under."""
        ...

    def by_token(self) -> Optional[String]:
        """The API token the change was called with, none for a change made by a name alone."""
        ...


struct Named(AuditBy, Copyable, Movable):
    """A plain name as the maker of a change (`coordinator`, `ci`, an operator's name): the Rust impl of `AuditBy` for
    `str`."""

    var name: String
    """The name."""

    def __init__(out self, name: String):
        self.name = name.copy()

    def by_name(self) -> String:
        return self.name.copy()

    def by_token(self) -> Optional[String]:
        return Optional[String]()


@fieldwise_init
struct AuditEntry(Copyable, Equatable, Movable, Writable):
    """One change, as the ring and the log say it (`ops::AuditEntry`)."""

    var seq: UInt64
    """Its number: one more than the entry before it."""
    var by: String
    """Who made it: the operator's name, `coordinator`, `ci`, `mdm-nonce` or `mdm-gate`."""
    var action: String
    """What it was (`exclude`, `halt`, ...)."""
    var service: Optional[String]
    """The service it concerned, if any."""
    var node_id: Optional[String]
    """The node it concerned, if any."""
    var host_group: Optional[String]
    """The host group it concerned, if any."""
    var reason: Optional[String]
    """The operator's reason, if one was given."""
    var subject: Optional[String]
    """The user or API token the action concerned (`#[serde(skip)]`: not in the ring's JSON)."""
    var source: Optional[String]
    """The peer address a login came from (`#[serde(skip)]`)."""
    var api_token: Optional[String]
    """The API token the operator `by` called with (`#[serde(skip)]`)."""

    @staticmethod
    def of[B: AuditBy](by: B, action: String) -> Self:
        """An entry by `by` for `action` (`AuditEntry::new(&by, ...)`): its name, and its API token when it has one."""
        return Self.by_operator(by.by_name(), by.by_token(), action)

    @staticmethod
    def new(by: String, action: String) -> Self:
        """An entry by the plain name `by` for `action`; the store numbers it (`AuditEntry::new("alice", ...)`)."""
        return Self.by_operator(by, Optional[String](), action)

    @staticmethod
    def by_operator(by: String, api_token: Optional[String], action: String) -> Self:
        """An entry by an operator named `by` who called with the API token `api_token`, if any
        (`AuditEntry::new(&operator, ...)`: `by_name`, `by_token`)."""
        return Self(
            0,
            by.copy(),
            action.copy(),
            Optional[String](),
            Optional[String](),
            Optional[String](),
            Optional[String](),
            Optional[String](),
            Optional[String](),
            api_token.copy(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.seq == other.seq
            and self.by == other.by
            and self.action == other.action
            and _same(self.service, other.service)
            and _same(self.node_id, other.node_id)
            and _same(self.host_group, other.host_group)
            and _same(self.reason, other.reason)
            and _same(self.subject, other.subject)
            and _same(self.source, other.source)
            and _same(self.api_token, other.api_token)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("AuditEntry #", self.seq, " by=", self.by, " action=", self.action)
        _write_field(writer, "service", self.service)
        _write_field(writer, "node_id", self.node_id)
        _write_field(writer, "host_group", self.host_group)
        _write_field(writer, "reason", self.reason)
        _write_field(writer, "subject", self.subject)
        _write_field(writer, "source", self.source)
        _write_field(writer, "api_token", self.api_token)

    def to_json(self) -> JsonValue:
        """The ring's JSON: `seq`, `by`, `action`, then the `service`, `node_id`, `host_group` and `reason` it has
        (`skip_serializing_if = "Option::is_none"`); `subject`, `source` and `api_token` are never written."""
        var w = ObjectWriter(False)
        w.put_u64("seq", self.seq)
        w.put_string("by", self.by)
        w.put_string("action", self.action)
        w.put_some("service", _json_of(self.service))
        w.put_some("node_id", _json_of(self.node_id))
        w.put_some("host_group", _json_of(self.host_group))
        w.put_some("reason", _json_of(self.reason))
        return w^.build()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The entry the ring's JSON holds (`deny_unknown_fields`: a key it does not know, `subject`, `source` and
        `api_token` included, is refused). `strict` as `_json` explains."""
        var obj = struct_object(
            value, "struct AuditEntry", "seq by action service? node_id? host_group? reason?", strict
        )
        deny_unknown(obj, field_names("seq by action service node_id host_group reason"))
        var seq = req_u64(obj, "seq", strict)
        var by = req_string(obj, "by", strict)
        var action = req_string(obj, "action", strict)
        return Self(
            seq,
            by^,
            action^,
            opt_string(obj, "service", strict),
            opt_string(obj, "node_id", strict),
            opt_string(obj, "host_group", strict),
            opt_string(obj, "reason", strict),
            Optional[String](),
            Optional[String](),
            Optional[String](),
        )


@fieldwise_init
struct Detail(Copyable, Equatable, Movable, Writable):
    """What a change concerned: the keys it has (`audit_file::Detail`)."""

    var service: Optional[String]
    var node_id: Optional[String]
    var host_group: Optional[String]
    var reason: Optional[String]
    var subject: Optional[String]
    var source: Optional[String]
    var api_token: Optional[String]

    def __init__(out self):
        """The detail with no key (`Detail::default()`)."""
        self.service = Optional[String]()
        self.node_id = Optional[String]()
        self.host_group = Optional[String]()
        self.reason = Optional[String]()
        self.subject = Optional[String]()
        self.source = Optional[String]()
        self.api_token = Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            _same(self.service, other.service)
            and _same(self.node_id, other.node_id)
            and _same(self.host_group, other.host_group)
            and _same(self.reason, other.reason)
            and _same(self.subject, other.subject)
            and _same(self.source, other.source)
            and _same(self.api_token, other.api_token)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Detail")
        _write_field(writer, "service", self.service)
        _write_field(writer, "node_id", self.node_id)
        _write_field(writer, "host_group", self.host_group)
        _write_field(writer, "reason", self.reason)
        _write_field(writer, "subject", self.subject)
        _write_field(writer, "source", self.source)
        _write_field(writer, "api_token", self.api_token)

    def to_json(self) -> JsonValue:
        """The keys it has, in the order `service`, `node_id`, `host_group`, `reason`, `subject`, `source`,
        `api_token`; `{}` when it has none."""
        var w = ObjectWriter(False)
        w.put_some("service", _json_of(self.service))
        w.put_some("node_id", _json_of(self.node_id))
        w.put_some("host_group", _json_of(self.host_group))
        w.put_some("reason", _json_of(self.reason))
        w.put_some("subject", _json_of(self.subject))
        w.put_some("source", _json_of(self.source))
        w.put_some("api_token", _json_of(self.api_token))
        return w^.build()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The detail a line holds; a key it does not know is passed over, a missing key is none."""
        var obj = struct_object(
            value,
            "struct Detail",
            "service? node_id? host_group? reason? subject? source? api_token?",
            strict,
        )
        return Self(
            opt_string(obj, "service", strict),
            opt_string(obj, "node_id", strict),
            opt_string(obj, "host_group", strict),
            opt_string(obj, "reason", strict),
            opt_string(obj, "subject", strict),
            opt_string(obj, "source", strict),
            opt_string(obj, "api_token", strict),
        )


@fieldwise_init
struct Logged(Copyable, Equatable, Movable, Writable):
    """An entry of the audit log with the time its line gives it: none for an entry of the ring of a store with no
    audit file (`audit_file::Logged`)."""

    var entry: AuditEntry
    var at_unix: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        if self.entry != other.entry:
            return False
        if not self.at_unix:
            return not other.at_unix
        return Bool(other.at_unix) and self.at_unix.value() == other.at_unix.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Logged(", self.entry)
        if self.at_unix:
            writer.write(" at_unix=", self.at_unix.value())
        writer.write(")")


@fieldwise_init
struct AuditLine(Copyable, Equatable, Movable, Writable):
    """One line of the audit file (`audit_file::AuditLine`)."""

    var seq: UInt64
    var at_unix: UInt64
    var by: String
    var action: String
    var detail: Detail

    @staticmethod
    def of(entry: AuditEntry, at_unix: UInt64) -> Self:
        """The line for `entry`, made at `at_unix`."""
        return Self(
            entry.seq,
            at_unix,
            entry.by.copy(),
            entry.action.copy(),
            Detail(
                entry.service.copy(),
                entry.node_id.copy(),
                entry.host_group.copy(),
                entry.reason.copy(),
                entry.subject.copy(),
                entry.source.copy(),
                entry.api_token.copy(),
            ),
        )

    def into_logged(var self) -> Logged:
        """The entry the line records, with its time."""
        return Logged(
            AuditEntry(
                self.seq,
                self.by.copy(),
                self.action.copy(),
                self.detail.service.copy(),
                self.detail.node_id.copy(),
                self.detail.host_group.copy(),
                self.detail.reason.copy(),
                self.detail.subject.copy(),
                self.detail.source.copy(),
                self.detail.api_token.copy(),
            ),
            Optional[UInt64](self.at_unix),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.seq == other.seq
            and self.at_unix == other.at_unix
            and self.by == other.by
            and self.action == other.action
            and self.detail == other.detail
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("AuditLine #", self.seq, " at_unix=", self.at_unix, " by=", self.by, " action=", self.action)
        writer.write(" ", self.detail)

    def to_json(self) -> JsonValue:
        """The line as the file holds it, without its newline: `seq`, `at_unix`, `by`, `action`, `detail`."""
        var w = ObjectWriter(False)
        w.put_u64("seq", self.seq)
        w.put_u64("at_unix", self.at_unix)
        w.put_string("by", self.by)
        w.put_string("action", self.action)
        w.put("detail", self.detail.to_json())
        return w^.build()

    @staticmethod
    def from_json(value: JsonValue, strict: Bool) raises JsonError -> Self:
        """The line a JSON text holds; a key it does not know is passed over (a newer build's)."""
        var obj = struct_object(value, "struct AuditLine", "seq at_unix by action detail", strict)
        var seq = req_u64(obj, "seq", strict)
        var at_unix = req_u64(obj, "at_unix", strict)
        var by = req_string(obj, "by", strict)
        var action = req_string(obj, "action", strict)
        var detail = Detail.from_json(required(obj, "detail", strict), strict)
        return Self(seq, at_unix, by^, action^, detail^)


@fieldwise_init
struct Actor(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Who made a change, by the name it was made under (`audit_file::Actor`)."""

    var _index: Int

    comptime OPERATOR = Actor(0)
    """An operator's token: any name but the two below."""
    comptime CI = Actor(1)
    """CI's OIDC token."""
    comptime COORDINATOR = Actor(2)
    """The coordinator itself."""

    @staticmethod
    def of(by: String) -> Actor:
        """The actor of a change made under the name `by`."""
        if by == String(COORDINATOR_NAME):
            return Actor.COORDINATOR
        if by == String(CI_NAME):
            return Actor.CI
        return Actor.OPERATOR

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self._index == 1:
            writer.write("Ci")
        elif self._index == 2:
            writer.write("Coordinator")
        else:
            writer.write("Operator")


def _holds(wanted: Optional[String], have: Optional[String]) -> Bool:
    """Whether the condition `wanted` (none: no condition) holds of the entry's `have`."""
    if not wanted:
        return True
    return Bool(have) and have.value() == wanted.value()


struct Filter(Copyable, Movable):
    """Which entries of the audit log a page keeps: each condition given holds of it (`audit_file::Filter`). `actions`
    keeps an entry whose action is any of them; an empty list keeps every action."""

    var actor: Optional[Actor]
    var by_name: Optional[String]
    var actions: List[String]
    var service: Optional[String]
    var node_id: Optional[String]
    var host_group: Optional[String]

    def __init__(out self):
        """The filter that keeps every entry (`Filter::default()`)."""
        self.actor = Optional[Actor]()
        self.by_name = Optional[String]()
        self.actions = List[String]()
        self.service = Optional[String]()
        self.node_id = Optional[String]()
        self.host_group = Optional[String]()

    def __init__(
        out self,
        actor: Optional[Actor],
        by_name: Optional[String],
        var actions: List[String],
        service: Optional[String],
        node_id: Optional[String],
        host_group: Optional[String],
    ):
        self.actor = actor
        self.by_name = by_name.copy()
        self.actions = actions^
        self.service = service.copy()
        self.node_id = node_id.copy()
        self.host_group = host_group.copy()

    def keeps(self, entry: AuditEntry) -> Bool:
        """Whether the filter keeps `entry`: the six conditions, all of them."""
        if self.actor and Actor.of(entry.by) != self.actor.value():
            return False
        if not _holds(self.by_name, Optional[String](entry.by)):
            return False
        if len(self.actions) > 0:
            var listed = False
            for action in self.actions:
                if action == entry.action:
                    listed = True
                    break
            if not listed:
                return False
        return (
            _holds(self.service, entry.service)
            and _holds(self.node_id, entry.node_id)
            and _holds(self.host_group, entry.host_group)
        )


struct Query(Copyable, Movable):
    """Which entries a page of the audit log holds: those numbered above `since_seq` that `filter` keeps, at most
    `limit` of them (at least 1), the oldest of them or, with `newest`, the newest; oldest first either way
    (`audit_file::Query`)."""

    var since_seq: UInt64
    var limit: Int
    var newest: Bool
    var filter: Filter

    def __init__(out self, since_seq: UInt64, limit: Int, newest: Bool, var filter: Filter):
        self.since_seq = since_seq
        self.limit = limit
        self.newest = newest
        self.filter = filter^


def _or_empty(text: Optional[String]) -> String:
    if text:
        return text.value().copy()
    return String()


def announce(entry: AuditEntry):
    """Logs `entry` as the line of an operator's change (`ops::announce`): its number, who, what, the service, the node
    and the reason, an absent one as an empty text."""
    info["operator change", "hostkeeper_coordinator_store.audit"](
        Field("target", ArgStr(String("hostkeeper_coordinator::audit"))),
        Field("seq", ArgU64(entry.seq)),
        Field("by", ArgStr(entry.by.copy())),
        Field("action", ArgStr(entry.action.copy())),
        Field("service", ArgStr(_or_empty(entry.service))),
        Field("node_id", ArgStr(_or_empty(entry.node_id))),
        Field("reason", ArgStr(_or_empty(entry.reason))),
    )
