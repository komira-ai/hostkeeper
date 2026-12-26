# =============================================================================
# table.mojo -- what `hk` reads from the command table and fixes itself.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/table.rs: which commands it serves, its
# global flags, the exit code of each code the gateway names, and how a field
# becomes a flag.
# =============================================================================

from hostkeeper_hk.command import Command, Field, FieldKind, Input, Label
from hostkeeper_hk.text import join, one_line, starts_with


comptime HOLD_FIELD = "wait_secs"
"""A request field of this name, an integer flag, holds the call on the
coordinator for that many seconds: the deadline is its value plus
`--timeout-secs`."""

comptime DEFAULT_TIMEOUT_SECS = 30
"""The default of `--timeout-secs`."""


@fieldwise_init
struct Global(Copyable, Movable):
    """A flag `hk` defines itself: its name, the name of its value (empty for
    a switch) and its help."""

    var flag: String
    var value: String
    var help: String


def globals() -> List[Global]:
    """The global flags, in the order `--help` lists them."""
    var out = List[Global]()
    out.append(
        Global(
            "endpoint",
            "URL",
            "The coordinator's private listener, as https://<host>[:<port>]. Needed for a call, unless the "
            "settings file gives it.",
        )
    )
    out.append(
        Global(
            "ca-file",
            "PATH",
            "PEM certificates of the CA the coordinator's certificate must chain to; no other "
            "root is trusted for the coordinator. Needed for a call, unless the settings file "
            "gives it.",
        )
    )
    out.append(
        Global(
            "token-file",
            "PATH",
            "Read the bearer token (an operator token) from this file, which only its owner may "
            "read; one trailing newline is dropped. The token is never an argument, an "
            "environment variable or a line of output. The settings file's `token_file` is the default "
            "when no other credential is given.",
        )
    )
    out.append(
        Global("token-stdin", "", "Read the bearer token from stdin instead.")
    )
    out.append(
        Global(
            "github-oidc-audience",
            "AUDIENCE",
            "In a GitHub Actions job with id-token: write: ask the runner for a fresh ID token "
            "for this audience and call with it; `::add-mask::<token>` is printed on stdout "
            "first.",
        )
    )
    out.append(
        Global(
            "response-file",
            "PATH",
            "Write the answer to this file instead of stdout.",
        )
    )
    out.append(
        Global(
            "timeout-secs",
            "SECONDS",
            "How long to wait to connect, and for the answer, 1 to 999999; a method that holds "
            "the call (a `wait_secs` field) adds its hold.",
        )
    )
    out.append(
        Global("help", "", "Print the help of hk, a service or a method.")
    )
    out.append(
        Global(
            "version",
            "",
            "Print `hk <version>+<commit>`; only before the service, so a method's own "
            "`--version` is its field.",
        )
    )
    return out^


def exit_codes() -> List[Tuple[String, Int]]:
    """The exit code of each code the gateway's error body names. `OK` is
    never an error body's: one that says `OK`, like any name not here, is not
    the gateway's."""
    var out = List[Tuple[String, Int]]()
    out.append(("OK", 0))
    out.append(("CANCELLED", 1))
    out.append(("UNKNOWN", 1))
    out.append(("INVALID_ARGUMENT", 2))
    out.append(("DEADLINE_EXCEEDED", 1))
    out.append(("NOT_FOUND", 1))
    out.append(("ALREADY_EXISTS", 1))
    out.append(("PERMISSION_DENIED", 3))
    out.append(("RESOURCE_EXHAUSTED", 1))
    out.append(("FAILED_PRECONDITION", 2))
    out.append(("ABORTED", 1))
    out.append(("OUT_OF_RANGE", 1))
    out.append(("UNIMPLEMENTED", 1))
    out.append(("INTERNAL", 1))
    out.append(("UNAVAILABLE", 1))
    out.append(("DATA_LOSS", 1))
    out.append(("UNAUTHENTICATED", 3))
    return out^


def meanings() -> List[Tuple[Int, String]]:
    """Each exit code with what it means, for `--help`."""
    var out = List[Tuple[Int, String]]()
    out.append((0, "the call succeeded"))
    out.append(
        (
            1,
            "anything else: no answer, an answer that is not the gateway's, or any other code",
        )
    )
    out.append(
        (
            2,
            "a usage error, or the coordinator refused the request: INVALID_ARGUMENT or "
            "FAILED_PRECONDITION",
        )
    )
    out.append(
        (
            3,
            "the coordinator refused the caller: UNAUTHENTICATED or PERMISSION_DENIED",
        )
    )
    return out^


def is_served(command: Command) -> Bool:
    """Whether `hk` has a command for `command`: every package but the host
    API's, `hostkeeper.agent.v<n>`."""
    return not (
        command.package == "hostkeeper.agent"
        or starts_with(command.package, "hostkeeper.agent.")
    )


def exit_of(name: String) -> Int:
    """The exit code of the gateway code `name`, or -1 for a name that is not
    an error's."""
    for entry in exit_codes():
        if entry[0] == name and entry[1] != 0:
            return entry[1]
    return -1


def json_name(name: String) -> String:
    """A field's name as proto3 JSON spells it: `node_id` is `nodeId`."""
    var out = String()
    var upper = False
    for b in name.as_bytes():
        if b == UInt8(ord("_")):
            upper = True
        elif upper:
            var c = b
            if c >= UInt8(ord("a")) and c <= UInt8(ord("z")):
                c -= 32
            out += chr(Int(c))
            upper = False
        else:
            out += chr(Int(b))
    return out^


struct Enc(Equatable, ImplicitlyCopyable, Movable):
    """How a flag's text becomes a JSON value."""

    var _value: Int

    comptime STRING = Enc(0)
    comptime BOOL = Enc(1)
    comptime ENUM = Enc(2)
    comptime I32 = Enc(3)
    comptime U32 = Enc(4)
    comptime I64 = Enc(5)
    comptime U64 = Enc(6)
    comptime FLOAT = Enc(7)

    def __init__(out self, value: Int):
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


def enc_of(kind: FieldKind) -> Enc:
    """The encoding of a field's kind. A kind that is no flag's (`bytes`, a
    message) is read as a 64-bit unsigned integer, as the Rust `hk` reads
    it."""
    if kind == FieldKind.STRING:
        return Enc.STRING
    if kind == FieldKind.BOOL:
        return Enc.BOOL
    if kind == FieldKind.ENUM:
        return Enc.ENUM
    if kind == FieldKind.INT32 or kind == FieldKind.SINT32 or kind == FieldKind.SFIXED32:
        return Enc.I32
    if kind == FieldKind.UINT32 or kind == FieldKind.FIXED32:
        return Enc.U32
    if kind == FieldKind.INT64 or kind == FieldKind.SINT64 or kind == FieldKind.SFIXED64:
        return Enc.I64
    if kind == FieldKind.FLOAT or kind == FieldKind.DOUBLE:
        return Enc.FLOAT
    return Enc.U64


def is_hold(field: Field) -> Bool:
    """Whether a field holds the call: `HOLD_FIELD`, an integer flag."""
    if field.name != HOLD_FIELD or field.input != Input.FLAG:
        return False
    var enc = enc_of(field.kind)
    return (
        enc == Enc.I32 or enc == Enc.U32 or enc == Enc.I64
    ) or (field.kind == FieldKind.UINT64 or field.kind == FieldKind.FIXED64)


def value_name(field: Field) -> String:
    """What a field's value is called in help."""
    if field.label == Label.MAP:
        return "KEY=VALUE"
    if field.kind == FieldKind.BOOL:
        return "true|false"
    if field.kind == FieldKind.ENUM:
        return "VALUE"
    return field.kind.name().upper()


def shape(field: Field) -> String:
    """A field's type, for the fields that come only through the request
    file."""
    var base = field.type_name
    if base.byte_length() == 0:
        base = field.kind.name().lower()
    if field.label == Label.MAP:
        return "map"
    if field.label == Label.REPEATED:
        return "repeated " + base
    if field.label == Label.ONEOF:
        return base + ", in a oneof"
    return base


def field_flags(field: Field) -> List[Tuple[String, String]]:
    """The flags of one field, each as (flag with its value, help); none for a
    field that comes only through the request file."""
    var out = List[Tuple[String, String]]()
    if field.input == Input.REQUEST_FILE:
        return out^
    if field.input == Input.SECRET_FILE:
        out.append(
            (
                "--" + field.flag + "-file PATH",
                one_line(
                    "Read the secret `"
                    + field.name
                    + "` from this file; one trailing newline is dropped. "
                    + field.doc
                ),
            )
        )
        out.append(
            (
                "--" + field.flag + "-stdin",
                "Read the secret `" + field.name + "` from stdin.",
            )
        )
        return out^
    var help = one_line(field.doc)
    if len(field.enum_values) > 0:
        var values = List[String]()
        for v in field.enum_values:
            values.append(v.flag)
        help = one_line(help + " One of: " + join(values, ", ") + ".")
    if field.label == Label.REPEATED or field.label == Label.MAP:
        help = one_line(help + " Repeat the flag for more.")
    out.append(("--" + field.flag + " " + value_name(field), help))
    return out^
