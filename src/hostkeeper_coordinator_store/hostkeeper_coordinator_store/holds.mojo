# =============================================================================
# holds.mojo -- an operator's hold of a service: where it applies and its mark.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/holds.rs: `HoldScope` (host, role or the
# whole fleet; serde's externally tagged form in snake case: `{"host":"d1"}`, `{"role":"storage"}`, `"fleet"`) and
# `HoldMark` (a service, a scope, the reason, the operator's token name and the time; `deny_unknown_fields`).
#
# Also ported: `HoldScope::covers` and `describe` (the fleet's decisions and the audit's reasons use them). Not ported, because
# the store does not call them: `holding`, `marks_of` (the fleet's
# copy of the ops state), `bad_version`, `on_bad_version`, and the constant `MAX_HOLDS` (a service-layer cap).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._debug import debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    invalid_type,
    json_string,
    read_string,
    req_string,
    req_u64,
    required,
    struct_object,
    unknown_variant,
)


struct HoldScope(Copyable, Equatable, Movable, Writable):
    """Where a hold applies: one host by node id, every host of a role, or every host."""

    var kind: UInt8
    """Which: `HOST`, `ROLE` or `FLEET`."""
    var target: String
    """The node id of `HOST`, the role name of `ROLE`; empty for `FLEET`."""

    comptime HOST: UInt8 = 0
    """One host, by node id."""
    comptime ROLE: UInt8 = 1
    """Every host whose role is this one when the coordinator decides."""
    comptime FLEET: UInt8 = 2
    """Every host."""

    def __init__(out self, kind: UInt8, var target: String):
        self.kind = kind
        self.target = target^

    @staticmethod
    def host(node_id: String) -> Self:
        """The scope of the host `node_id`."""
        return Self(Self.HOST, node_id.copy())

    @staticmethod
    def role(name: String) -> Self:
        """The scope of the hosts of the role `name`."""
        return Self(Self.ROLE, name.copy())

    @staticmethod
    def fleet() -> Self:
        """The scope of every host."""
        return Self(Self.FLEET, String())

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The scope `value` spells, as serde reads the externally tagged enum: the string `"fleet"`, or an object of one
        member, `host` or `role` with a string, or `fleet` with `null`."""
        var names = field_names("host role fleet")
        if value.is_string():
            if value.text == "fleet":
                return Self.fleet()
            if value.text == "host" or value.text == "role":
                raise JsonError("invalid type: unit variant, expected newtype variant")
            raise unknown_variant(value.text, names)
        if not value.is_object():
            raise invalid_type(value, "string or map")
        if value.num_members() != 1:
            raise JsonError("invalid value: map, expected map with a single key")
        var name = String()
        var inner = JsonValue.null()
        try:
            name = value.key_at(0)
            inner = value.value_at(0)
        except e:  # Neither raises: the object has one member.
            raise JsonError(String(e))
        if name == "host":
            return Self.host(read_string(inner))
        if name == "role":
            return Self.role(read_string(inner))
        if name != "fleet":
            raise unknown_variant(name, names)
        if not inner.is_null():
            raise invalid_type(inner, "unit")
        return Self.fleet()

    def to_json(self) -> JsonValue:
        """The scope as serde writes it: `"fleet"`, or an object of one member."""
        if self.kind == Self.FLEET:
            return json_string("fleet")
        var w = ObjectWriter(False)
        if self.kind == Self.HOST:
            w.put_string("host", self.target)
        else:
            w.put_string("role", self.target)
        return w^.build()

    def covers(self, node_id: String, role: String) -> Bool:
        """Whether the scope covers the host `node_id`, whose role is `role` now."""
        if self.kind == Self.HOST:
            return self.target == node_id
        if self.kind == Self.ROLE:
            return self.target == role
        return True

    def describe(self) -> String:
        """The scope as the audit says it: `host d1`, `role storage` or `fleet`."""
        if self.kind == Self.HOST:
            return "host " + self.target
        if self.kind == Self.ROLE:
            return "role " + self.target
        return String("fleet")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.target == other.target

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FLEET:
            writer.write("Fleet")
        elif self.kind == Self.HOST:
            writer.write("Host(", debug_str(self.target), ")")
        else:
            writer.write("Role(", debug_str(self.target), ")")


struct HoldMark(Copyable, Equatable, Movable, Writable):
    """An operator's hold of a service in a scope."""

    var service: String
    """The service held."""
    var scope: HoldScope
    """Where."""
    var reason: String
    """Why, in the operator's words."""
    var by: String
    """The name of the operator's token that set it."""
    var at_unix: UInt64
    """When it was set, in seconds since the epoch; no decision reads it."""

    def __init__(out self, var service: String, var scope: HoldScope, var reason: String, var by: String, at_unix: UInt64):
        self.service = service^
        self.scope = scope^
        self.reason = reason^
        self.by = by^
        self.at_unix = at_unix

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The mark `value` spells: every field is required, and a member this type does not name is refused."""
        var fields = String("service scope reason by at_unix")
        var obj = struct_object(value, "struct HoldMark", fields, strict)
        deny_unknown(obj, field_names(fields))
        var service = req_string(obj, "service", strict)
        var scope = HoldScope.from_json(required(obj, "scope", strict))
        var reason = req_string(obj, "reason", strict)
        var by = req_string(obj, "by", strict)
        var at_unix = req_u64(obj, "at_unix", strict)
        return Self(service^, scope^, reason^, by^, at_unix)

    def to_json(self) -> JsonValue:
        """The mark as serde writes it: the fields in declaration order."""
        var w = ObjectWriter(False)
        w.put_string("service", self.service)
        w.put("scope", self.scope.to_json())
        w.put_string("reason", self.reason)
        w.put_string("by", self.by)
        w.put_u64("at_unix", self.at_unix)
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.service == other.service
            and self.scope == other.scope
            and self.reason == other.reason
            and self.by == other.by
            and self.at_unix == other.at_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "HoldMark { service: ", debug_str(self.service), ", scope: ", self.scope, ", reason: ",
            debug_str(self.reason), ", by: ", debug_str(self.by), ", at_unix: ", self.at_unix, " }",
        )
