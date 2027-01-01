# =============================================================================
# force.mojo -- a force as the ops state records it while it stands.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/force.rs: `ForceTargets` (the hosts a
# force targets, as the call named them: the whole fleet, a role or a list of hosts; snake case, externally tagged) and
# `ForceRecord` (the force that stands: `deny_unknown_fields`, `release_index` left out when none).
#
# Also ported: `ForceTargets::describe` (the audit's reason of a force) and `ForceRecord::order_id` (the id of the orders it
# makes). Not ported, because the store does not call them: `Plan`, `plan`,
# `settled_at`, `end_by_ci`, `end_by_setter` and the rest of force.rs (the call, its audit entries and the orders: service
# logic over the fleet).
# =============================================================================

from json import JsonValue

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._debug import debug_list, debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    invalid_type,
    json_string,
    json_strings,
    present,
    read_string,
    read_string_list,
    req_bool,
    req_string,
    req_u64,
    required,
    struct_object,
    unknown_variant,
)
from hostkeeper_coordinator_store.assignment import read_version
from hostkeeper_coordinator_store.registry import Digest, IndexRecord


struct ForceTargets(Copyable, Equatable, Movable, Writable):
    """The hosts a force targets, as the call named them: a kind and what the kind carries."""

    var kind: UInt8
    """`FLEET`, `ROLE` or `HOSTS`."""
    var role: String
    """The role of `ROLE`; empty for the others."""
    var hosts: List[String]
    """The node ids of `HOSTS`; empty for the others."""

    comptime FLEET: UInt8 = 0
    """Every host that runs the service."""
    comptime ROLE: UInt8 = 1
    """Every host of a role that runs the service."""
    comptime HOSTS: UInt8 = 2
    """These hosts, by node id."""

    def __init__(out self, kind: UInt8, var role: String, var hosts: List[String]):
        self.kind = kind
        self.role = role^
        self.hosts = hosts^

    @staticmethod
    def fleet() -> Self:
        """Every host that runs the service."""
        return Self(Self.FLEET, String(), List[String]())

    @staticmethod
    def of_role(var name: String) -> Self:
        """Every host of the role `name` that runs the service."""
        return Self(Self.ROLE, name^, List[String]())

    @staticmethod
    def of_hosts(var hosts: List[String]) -> Self:
        """The hosts `hosts`, by node id."""
        return Self(Self.HOSTS, String(), hosts^)

    @staticmethod
    def from_json(value: JsonValue) raises JsonError -> Self:
        """The targets `value` spells, as serde reads the externally tagged enum: the string `"fleet"`, or an object of one
        member: `role` with a string, `hosts` with a list of strings, or `fleet` with `null`."""
        var names = field_names("fleet role hosts")
        if value.is_string():
            if value.text == "fleet":
                return Self.fleet()
            if value.text == "role" or value.text == "hosts":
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
        if name == "role":
            return Self.of_role(read_string(inner))
        if name == "hosts":
            return Self.of_hosts(read_string_list(inner))
        if name != "fleet":
            raise unknown_variant(name, names)
        if not inner.is_null():
            raise invalid_type(inner, "unit")
        return Self.fleet()

    def to_json(self) -> JsonValue:
        """The targets as serde writes them: `"fleet"`, `{"role":"x"}` or `{"hosts":["a","b"]}`."""
        if self.kind == Self.FLEET:
            return json_string("fleet")
        var w = ObjectWriter(False)
        if self.kind == Self.ROLE:
            w.put_string("role", self.role)
        else:
            w.put_strings("hosts", self.hosts)
        return w^.build()

    def describe(self) -> String:
        """The targets as the audit says them: `fleet`, `role storage` or `hosts d1,d2`."""
        if self.kind == Self.FLEET:
            return String("fleet")
        if self.kind == Self.ROLE:
            return "role " + self.role
        return "hosts " + String(",").join(self.hosts)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.role == other.role and self.hosts == other.hosts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FLEET:
            writer.write("Fleet")
        elif self.kind == Self.ROLE:
            writer.write("Role(", debug_str(self.role), ")")
        else:
            writer.write("Hosts(", debug_list(self.hosts), ")")


struct ForceRecord(Copyable, Equatable, Movable, Writable):
    """A force, as the ops state records it while it stands. `deny_unknown_fields`."""

    var version: Version
    """The version forced."""
    var generation: UInt64
    """One more for every force of the service."""
    var reason: String
    """Why, in the operator's words."""
    var by: String
    """The name of the operator's token that forced it."""
    var digest: Digest
    """The digest the release of the version is recorded under."""
    var release_index: Optional[IndexRecord]
    """The record of the release index CI registered for the version, if it registered one; not written when none."""
    var halt_generation: UInt64
    """The halt generation the order carries."""
    var targets: ForceTargets
    """The targets as the call named them."""
    var include_held: Bool
    """The call ordered the held pairs it targeted."""
    var hosts: List[String]
    """The hosts the force orders, by node id."""

    def __init__(
        out self,
        var version: Version,
        generation: UInt64,
        var reason: String,
        var by: String,
        var digest: Digest,
        var release_index: Optional[IndexRecord],
        halt_generation: UInt64,
        var targets: ForceTargets,
        include_held: Bool,
        var hosts: List[String],
    ):
        self.version = version^
        self.generation = generation
        self.reason = reason^
        self.by = by^
        self.digest = digest^
        self.release_index = release_index^
        self.halt_generation = halt_generation
        self.targets = targets^
        self.include_held = include_held
        self.hosts = hosts^

    def order_id(self) -> String:
        """The id of the orders the force makes: `force-<generation>`."""
        return "force-" + String(self.generation)

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The record `value` spells: every field but `release_index` required, a member this type does not name refused."""
        var fields = String("version generation reason by digest release_index? halt_generation targets include_held hosts")
        var obj = struct_object(value, "struct ForceRecord", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var version = read_version(required(obj, "version", strict))
        var generation = req_u64(obj, "generation", strict)
        var reason = req_string(obj, "reason", strict)
        var by = req_string(obj, "by", strict)
        var digest = Digest.from_json(required(obj, "digest", strict))
        var release_index = Optional[IndexRecord]()
        var found = present(obj, "release_index", strict)
        if found:
            release_index = Optional[IndexRecord](IndexRecord.from_json(found.take(), strict))
        var halt_generation = req_u64(obj, "halt_generation", strict)
        var targets = ForceTargets.from_json(required(obj, "targets", strict))
        var include_held = req_bool(obj, "include_held", strict)
        var hosts = read_string_list(required(obj, "hosts", strict))
        return Self(
            version^, generation, reason^, by^, digest^, release_index^, halt_generation, targets^, include_held, hosts^
        )

    def to_json(self) -> JsonValue:
        """The record as serde writes it: the fields in declaration order, `release_index` only when there is one."""
        var w = ObjectWriter(False)
        w.put("version", self.version.to_json())
        w.put_u64("generation", self.generation)
        w.put_string("reason", self.reason)
        w.put_string("by", self.by)
        w.put("digest", self.digest.to_json())
        if self.release_index:
            w.put("release_index", self.release_index.value().to_json())
        w.put_u64("halt_generation", self.halt_generation)
        w.put("targets", self.targets.to_json())
        w.put_bool("include_held", self.include_held)
        w.put("hosts", json_strings(self.hosts))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.generation == other.generation
            and self.reason == other.reason
            and self.by == other.by
            and self.digest == other.digest
            and self.release_index == other.release_index
            and self.halt_generation == other.halt_generation
            and self.targets == other.targets
            and self.include_held == other.include_held
            and self.hosts == other.hosts
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "ForceRecord { version: ", self.version, ", generation: ", self.generation, ", reason: ",
            debug_str(self.reason), ", by: ", debug_str(self.by), ", digest: ", self.digest, ", targets: ", self.targets,
            ", include_held: ", self.include_held, ", hosts: ", debug_list(self.hosts), " }",
        )
