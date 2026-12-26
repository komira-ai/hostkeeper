# =============================================================================
# command.mojo -- the shapes of the command table.
# =============================================================================
#
# The port of the types of crates/hostkeeper-proto/src/ctl.rs: one `Command`
# per RPC, one `Field` per field of its request. The table itself is data the
# Rust generator writes (crates/hostkeeper-proto/src/ctl_mojo.rs): the
# modules `commands` (the real protos) and `fixture_commands` (the fixture
# protos of crates/hostkeeper-hk's tests).
#
# How a request field becomes input (`Input`):
#
#   * a scalar or enum field, singular, `optional` or repeated, and a
#     `map<string, string>`, is a flag named after the field in kebab case;
#   * a message field, a member of a `oneof`, a `bytes` field, any other map
#     and a repeated secret come only through the request file (`--request`);
#   * a field marked `(hostkeeper.secret)`, singular, is never a flag: it is
#     read from `--<flag>-file` or `--<flag>-stdin`.
# =============================================================================


struct FieldKind(Equatable, ImplicitlyCopyable, Movable):
    """The protobuf type of a field. A map field is a `MESSAGE` (its entry)
    whose label is `MAP`."""

    var _value: Int

    comptime DOUBLE = FieldKind(0)
    comptime FLOAT = FieldKind(1)
    comptime INT32 = FieldKind(2)
    comptime INT64 = FieldKind(3)
    comptime UINT32 = FieldKind(4)
    comptime UINT64 = FieldKind(5)
    comptime SINT32 = FieldKind(6)
    comptime SINT64 = FieldKind(7)
    comptime FIXED32 = FieldKind(8)
    comptime FIXED64 = FieldKind(9)
    comptime SFIXED32 = FieldKind(10)
    comptime SFIXED64 = FieldKind(11)
    comptime BOOL = FieldKind(12)
    comptime STRING = FieldKind(13)
    comptime BYTES = FieldKind(14)
    comptime ENUM = FieldKind(15)
    comptime MESSAGE = FieldKind(16)

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def name(self) -> String:
        """The kind's name as Rust's `Debug` writes it: `Int32`, `Bool`."""
        var names: List[String] = [
            "Double",
            "Float",
            "Int32",
            "Int64",
            "Uint32",
            "Uint64",
            "Sint32",
            "Sint64",
            "Fixed32",
            "Fixed64",
            "Sfixed32",
            "Sfixed64",
            "Bool",
            "String",
            "Bytes",
            "Enum",
            "Message",
        ]
        return names[self._value]


struct Label(Equatable, ImplicitlyCopyable, Movable):
    """How many values a field holds, and how its presence is kept."""

    var _value: Int

    comptime SINGULAR = Label(0)
    """One value."""
    comptime OPTIONAL = Label(1)
    """A proto3 `optional` scalar."""
    comptime REPEATED = Label(2)
    """Any number of values."""
    comptime MAP = Label(3)
    """A map."""
    comptime ONEOF = Label(4)
    """A member of a `oneof`."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct Input(Equatable, ImplicitlyCopyable, Movable):
    """Where the value of a field comes from on the command line."""

    var _value: Int

    comptime FLAG = Input(0)
    """`--<flag> <value>`, repeated for a repeated field or a map."""
    comptime SECRET_FILE = Input(1)
    """A secret: `--<flag>-file <path>` or `--<flag>-stdin`."""
    comptime REQUEST_FILE = Input(2)
    """Only the request file, `--request <file|->`."""

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


@fieldwise_init
struct EnumValue(Copyable, Movable):
    """A value an enum flag takes."""

    var flag: String
    """The value's name without its enum's prefix, in lower case."""
    var name: String
    """The value's name: `CONVERGENCE_STATE_CONVERGED`."""
    var number: Int


@fieldwise_init
struct Field(Copyable, Movable):
    """One field of a request."""

    var name: String
    """The field's name in the proto: `node_id`."""
    var flag: String
    """The field's name in kebab case: the flag, or the stem of its secret's
    flags."""
    var kind: FieldKind
    var type_name: String
    """The full name of an enum or message field's type; empty otherwise."""
    var label: Label
    var input: Input
    var secret: Bool
    """The field carries `(hostkeeper.secret) = true`."""
    var enum_values: List[EnumValue]
    """The values an enum flag takes; empty for every other field."""
    var doc: String
    """The comment before the field in its proto."""


@fieldwise_init
struct Command(Copyable, Movable):
    """One RPC, as `<service_command> <method_command>` names it."""

    var package: String
    """The proto package of the service: `hostkeeper.operator.v1`."""
    var service: String
    """The service's name: `Releases`."""
    var method: String
    """The RPC's name: `SetDesired`."""
    var path: String
    """The gRPC path, which the gateway also serves."""
    var service_command: String
    """The service's name in kebab case: `releases`."""
    var method_command: String
    """The RPC's name in kebab case: `set-desired`."""
    var service_doc: String
    """The comment before the service in its proto."""
    var doc: String
    """The comment before the RPC in its proto."""
    var request: String
    """The full name of the request message."""
    var response: String
    """The full name of the response message."""
    var fields: List[Field]
    """Every field of the request, as the message declares them."""
