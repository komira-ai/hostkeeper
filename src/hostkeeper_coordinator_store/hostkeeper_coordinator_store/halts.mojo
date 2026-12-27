# =============================================================================
# halts.mojo -- the halts an operator's ops state keeps, and their acknowledgements.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/ops.rs (lines 140-210): `HaltOrigin` (who
# raised a halt; snake case, `Hook` the default and not written), `Halt` (the standing halt of a service), `HaltAck` (a
# halt report an operator cleared, with `matches` and the conversion from a `Halt`) and `FailureAck` (a failure report an
# operator override acknowledged). `Halt`, `HaltAck` and `FailureAck` deny unknown fields.
#
# Not ported, because the store does not call them: `crate::halt` (the raising, lifting and healing of a halt) and
# `crate::ops_file` (the halts file beside the ops file of a store over files, which is not ported).
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import UpdateResult

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    json_array,
    json_string,
    member,
    present,
    read_array,
    req_string,
    required,
    struct_object,
    unknown_variant,
    variant_name,
)
from hostkeeper_coordinator_store.assignment import read_version


@fieldwise_init
struct HaltOrigin(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Who raised a halt, which says what lifts it. Written in snake case."""

    var _index: Int

    comptime HOOK = HaltOrigin(0)
    """A hook's check: the operator's `clear_halt` lifts it, and so do the halts that heal themselves. A halt read from a
    file that says nothing is this one, the safe side; it is not written."""
    comptime UPDATER = HaltOrigin(1)
    """The updater itself: CI's set of another desired version lifts it too."""
    comptime OPERATOR = HaltOrigin(2)
    """An operator: only `clear_halt`, or a force, lifts it."""

    def is_hook(self) -> Bool:
        """Whether it is `HOOK`, which is not written."""
        return self == Self.HOOK

    def as_str(self) -> String:
        """The name serde writes: `hook`, `updater` or `operator`."""
        if self == Self.HOOK:
            return String("hook")
        if self == Self.UPDATER:
            return String("updater")
        return String("operator")

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The origin `value` names; a name that is none of the three is refused with serde's words."""
        var name = variant_name(value)
        if name == "hook":
            return Self.HOOK
        if name == "updater":
            return Self.UPDATER
        if name == "operator":
            return Self.OPERATOR
        raise unknown_variant(name, field_names("hook updater operator"))

    def to_json(self) -> JsonValue:
        """The origin as a JSON string."""
        return json_string(self.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self == Self.HOOK:
            writer.write("Hook")
        elif self == Self.UPDATER:
            writer.write("Updater")
        else:
            writer.write("Operator")


def _read_report(value: JsonValue, strict: Bool) raises JsonError -> UpdateResult:
    """The `UpdateResult` a JSON value holds, its refusal as a `JsonError` of the same words."""
    try:
        return UpdateResult.from_json(value, strict)
    except e:
        raise JsonError(String(e))


def _report_text(report: Optional[UpdateResult]) -> String:
    """The words of a report in a `Writable`: whether there is one."""
    if report:
        return String("Some(..)")
    return String("None")


struct Halt(Copyable, Equatable, Movable, Writable):
    """A halt of a service: raised by a host's report, cleared by the operator. `deny_unknown_fields`."""

    var node_id: String
    """The host that reported it."""
    var check: String
    """The check that failed."""
    var target: Version
    """The version it was updating to."""
    var report: Optional[UpdateResult]
    """The `last_update` it reported, whole: what an acknowledgement of it matches. None in a file written before reports
    were kept; not written then."""
    var origin: HaltOrigin
    """Who raised it; written only when it is not `HaltOrigin.HOOK`."""

    def __init__(
        out self,
        var node_id: String,
        var check: String,
        var target: Version,
        var report: Optional[UpdateResult],
        origin: HaltOrigin,
    ):
        self.node_id = node_id^
        self.check = check^
        self.target = target^
        self.report = report^
        self.origin = origin

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The halt `value` spells: `node_id`, `check` and `target` required, `report` and `origin` optional, a member this
        type does not name refused."""
        var fields = String("node_id check target report? origin?")
        var obj = struct_object(value, "struct Halt", fields, strict)
        deny_unknown(obj, field_names(String("node_id check target report origin")))
        var node_id = req_string(obj, "node_id", strict)
        var check = req_string(obj, "check", strict)
        var target = read_version(required(obj, "target", strict))
        var report = Optional[UpdateResult]()
        var found = present(obj, "report", strict)
        if found:
            report = Optional[UpdateResult](_read_report(found.take(), strict))
        var origin = HaltOrigin.HOOK
        var named = member(obj, "origin", strict)
        if named:
            origin = HaltOrigin.from_json(named.take())
        return Self(node_id^, check^, target^, report^, origin)

    def to_json(self) -> JsonValue:
        """The halt as serde writes it: `node_id`, `check`, `target`, then the `report` it has and the `origin` unless it is
        `HaltOrigin.HOOK`."""
        var w = ObjectWriter(False)
        w.put_string("node_id", self.node_id)
        w.put_string("check", self.check)
        w.put("target", self.target.to_json())
        if self.report:
            w.put("report", self.report.value().to_json())
        if not self.origin.is_hook():
            w.put("origin", self.origin.to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.node_id == other.node_id
            and self.check == other.check
            and self.target == other.target
            and self.report == other.report
            and self.origin == other.origin
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "Halt { node_id: ", debug_str(self.node_id), ", check: ", debug_str(self.check), ", target: ", self.target,
            ", report: ", _report_text(self.report), ", origin: ", self.origin, " }",
        )


struct HaltAck(Copyable, Equatable, Movable, Writable):
    """A host and the halt report an operator cleared. It matches that report, whole: the same host reporting another
    `last_update`, of the same target too, is a different report. `deny_unknown_fields`."""

    var node_id: String
    """The host."""
    var target: Version
    """The version."""
    var report: Optional[UpdateResult]
    """The `last_update` the host reported. None in a file written before reports were kept: such an acknowledgement matches
    no report, and ends on the host's first beat. Not written then."""

    def __init__(out self, var node_id: String, var target: Version, var report: Optional[UpdateResult]):
        self.node_id = node_id^
        self.target = target^
        self.report = report^

    @staticmethod
    def of_halt(halt: Halt) -> Self:
        """The acknowledgement of `halt`: its host, target and report (`From<Halt> for HaltAck`)."""
        return Self(halt.node_id.copy(), halt.target.copy(), halt.report.copy())

    def matches(self, node: String, report: UpdateResult) -> Bool:
        """Whether this acknowledges `report` of the host `node`: the same host and the very same `last_update`."""
        if self.node_id != node or not self.report:
            return False
        return self.report.value() == report

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The acknowledgement `value` spells: `node_id` and `target` required, `report` optional, a member this type does not
        name refused."""
        var obj = struct_object(value, "struct HaltAck", "node_id target report?", strict)
        deny_unknown(obj, field_names(String("node_id target report")))
        var node_id = req_string(obj, "node_id", strict)
        var target = read_version(required(obj, "target", strict))
        var report = Optional[UpdateResult]()
        var found = present(obj, "report", strict)
        if found:
            report = Optional[UpdateResult](_read_report(found.take(), strict))
        return Self(node_id^, target^, report^)

    def to_json(self) -> JsonValue:
        """The acknowledgement as serde writes it: `node_id`, `target`, then the `report` it has."""
        var w = ObjectWriter(False)
        w.put_string("node_id", self.node_id)
        w.put("target", self.target.to_json())
        if self.report:
            w.put("report", self.report.value().to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.node_id == other.node_id and self.target == other.target and self.report == other.report

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "HaltAck { node_id: ", debug_str(self.node_id), ", target: ", self.target, ", report: ",
            _report_text(self.report), " }",
        )


struct FailureAck(Copyable, Equatable, Movable, Writable):
    """A failure report an operator override acknowledged: the host and the whole report it made, so that a different
    report of the same host is not hidden by it. `deny_unknown_fields`."""

    var node_id: String
    """The host."""
    var report: UpdateResult
    """The `last_update` it reported."""

    def __init__(out self, var node_id: String, var report: UpdateResult):
        self.node_id = node_id^
        self.report = report^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The acknowledgement `value` spells: both fields required, a member this type does not name refused."""
        var obj = struct_object(value, "struct FailureAck", "node_id report", strict)
        deny_unknown(obj, field_names(String("node_id report")))
        var node_id = req_string(obj, "node_id", strict)
        var report = _read_report(required(obj, "report", strict), strict)
        return Self(node_id^, report^)

    def to_json(self) -> JsonValue:
        """The acknowledgement as serde writes it."""
        var w = ObjectWriter(False)
        w.put_string("node_id", self.node_id)
        w.put("report", self.report.to_json())
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return self.node_id == other.node_id and self.report == other.report

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("FailureAck { node_id: ", debug_str(self.node_id), ", target: ", self.report.target, " }")


def read_acks(obj: JsonValue, key: String, strict: Bool) raises JsonError -> List[HaltAck]:
    """The `Vec<HaltAck>` field `key` of the object `obj`, a field with `#[serde(default)]`: empty when it is absent."""
    var out = List[HaltAck]()
    var found = member(obj, key, strict)
    if found:
        var items = read_array(found.take())
        for i in range(len(items)):
            out.append(HaltAck.from_json(items[i], strict))
    return out^


def acks_to_json(acks: List[HaltAck]) -> JsonValue:
    """The acknowledgements as a JSON array, each as `HaltAck.to_json` writes it."""
    var items = List[JsonValue]()
    for i in range(len(acks)):
        items.append(acks[i].to_json())
    return json_array(items^)
