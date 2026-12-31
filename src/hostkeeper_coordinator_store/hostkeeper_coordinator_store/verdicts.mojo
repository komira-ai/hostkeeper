# =============================================================================
# verdicts.mojo -- the verdicts the coordinator has stored.
# =============================================================================
#
# The port of the types and `parse` of crates/hostkeeper-coordinator/src/verdict_file.rs: `Held` (the verdicts by
# service), `Kept` (one service's standing verdicts by host, and its counted verdicts), `Counted` (a host and its
# report), their serde form, and `parse`, the strict reader of the stored text (the database's rows are read through it).
#
# Not ported: everything else of verdict_file.rs (the file's path, `VerdictFile`, the heartbeat's acks, `fill`,
# `to_proto`, `supersede`): the service logic the store does not call, and the files backend.
#
# The reader is as strict as the Rust one: a key it does not know is skipped (no `deny_unknown_fields`), a value that
# does not read, a host id that is none (the key of a standing verdict, a counted verdict's `node_id`) stops the read.
# Difference: serde_json appends ` at line L column C` to the text of its errors; the text here has none, as the
# foundation's `JsonError` has none.
# =============================================================================

from json import JsonValue
from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    expect_object,
    json_array,
    member,
    parse_document,
    read_array,
    read_string,
    required,
    struct_object,
)
from hostkeeper_coordinator_store.errors import VerdictsError
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_wire.names import HostId
from hostkeeper_wire.wire import UpdateResult


def _report(value: JsonValue, strict: Bool) raises JsonError -> UpdateResult:
    """An `UpdateResult` read as serde reads it, its refusal as a `JsonError`."""
    try:
        return UpdateResult.from_json(value, strict)
    except e:
        raise JsonError(e.text.copy())


struct Counted(Copyable, Equatable, Movable):
    """One verdict counted toward an automatic rollback: the host and its report."""

    var node_id: HostId
    """The host (serde: the text of its id, `host_text`)."""
    var report: UpdateResult
    """Its report."""

    def __init__(out self, var node_id: HostId, var report: UpdateResult):
        self.node_id = node_id^
        self.report = report^

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The counted verdict a JSON object (or its array form) says: `node_id` (a host id) and `report` are required."""
        var value = struct_object(raw, "struct Counted", "node_id report", strict)
        var text = read_string(required(value, "node_id", strict))
        var id: HostId
        try:
            id = HostId.parse(text)
        except e:
            raise JsonError("host " + debug_str(text) + ": " + String(e))
        var report = _report(required(value, "report", strict), strict)
        return Self(id^, report^)

    def to_json(self) -> JsonValue:
        """`{"node_id": <id>, "report": <report>}`."""
        var w = ObjectWriter(False)
        w.put_string("node_id", self.node_id.as_str())
        w.put("report", self.report.to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.node_id == other.node_id and self.report == other.report

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Kept(Copyable, Equatable, Movable):
    """The verdicts kept of one service."""

    var standing: OrderedMap[UpdateResult]
    """The last verdict acknowledged to each host, by host id."""
    var counted: List[Counted]
    """The verdicts counted toward an automatic rollback."""

    def __init__(out self):
        self.standing = OrderedMap[UpdateResult]()
        self.counted = List[Counted]()

    def is_empty(self) -> Bool:
        """Whether it holds no standing and no counted verdict."""
        return self.standing.is_empty() and len(self.counted) == 0

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The verdicts of a service a JSON object says; `standing` and `counted` default to none, a key it does not know
        is skipped."""
        var value = struct_object(raw, "struct Kept", "standing? counted?", strict)
        var out = Self()
        var standing = member(value, "standing", strict)
        if standing:
            var map = standing.take()
            expect_object(map, "a map")
            for i in range(map.num_members()):
                var key: String
                var item: JsonValue
                try:
                    key = map.key_at(i)
                    item = map.value_at(i)
                except e:  # Does not raise: `i` is below the member count.
                    raise JsonError(String(e))
                _ = out.standing.insert(key^, _report(item, strict))
        var counted = member(value, "counted", strict)
        if counted:
            var elements = read_array(counted.value())
            for i in range(len(elements)):
                out.counted.append(Counted.from_json(elements[i], strict))
        return out^

    def to_json(self) -> JsonValue:
        """`standing` (a map in key order) and `counted`, each skipped when empty."""
        var w = ObjectWriter(False)
        var standing = ObjectWriter(True)
        for i in range(len(self.standing)):
            standing.put(self.standing.key_at(i), self.standing.value_at(i).to_json())
        w.put_unless_empty("standing", standing^.build())
        var counted = List[JsonValue]()
        for i in range(len(self.counted)):
            counted.append(self.counted[i].to_json())
        w.put_unless_empty("counted", json_array(counted^))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.standing == other.standing and self.counted == other.counted

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Held(Copyable, Equatable, Movable):
    """What the verdicts hold: by service."""

    var services: OrderedMap[Kept]
    """The verdicts kept, by service name."""

    def __init__(out self):
        self.services = OrderedMap[Kept]()

    @staticmethod
    def from_json(raw: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The verdicts a JSON object says; `services` defaults to none, a key it does not know is skipped."""
        var value = struct_object(raw, "struct Held", "services?", strict)
        var out = Self()
        var services = member(value, "services", strict)
        if services:
            var map = services.take()
            expect_object(map, "a map")
            for i in range(map.num_members()):
                var key: String
                var item: JsonValue
                try:
                    key = map.key_at(i)
                    item = map.value_at(i)
                except e:  # Does not raise: `i` is below the member count.
                    raise JsonError(String(e))
                _ = out.services.insert(key^, Kept.from_json(item, strict))
        return out^

    def to_json(self) -> JsonValue:
        """`{"services": {<service>: <kept>, ...}}`, the services in key order; `services` is always written."""
        var w = ObjectWriter(False)
        var services = ObjectWriter(True)
        for i in range(len(self.services)):
            services.put(self.services.key_at(i), self.services.value_at(i).to_json())
        w.put("services", services^.build())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.services == other.services

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def parse(path: String, text: String) raises VerdictsError -> Held:
    """What the stored verdicts `text` hold, read strictly (`verdict_file::parse`); `path` names where it came from. A text
    that is not the JSON of the shape, a counted verdict whose `node_id` is no host id, or a standing verdict under a key
    that is no host id is `VerdictsError.invalid(path, why)`, `why` being `<service>: host <key:?>: <reason>` for a
    standing key."""
    var held: Held
    try:
        held = Held.from_json(parse_document(text), True)
    except e:
        raise VerdictsError.invalid(path, e.text)
    for i in range(len(held.services)):
        var kept = held.services.value_at(i)
        for j in range(len(kept.standing)):
            var host = kept.standing.key_at(j)
            try:
                _ = HostId.parse(host)
            except e:
                raise VerdictsError.invalid(path, held.services.key_at(i) + ": host " + debug_str(host) + ": " + String(e))
    return held^
