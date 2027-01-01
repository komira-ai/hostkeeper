# =============================================================================
# mac_render.mojo -- a property list of managed preferences, as the TOML text of a config file.
# =============================================================================
#
# The port of `RenderError` and `render` of crates/hostkeeper-daemon/src/mac_config.rs. A Mac's managed preferences are a property
# list, XML or binary, whose top level is a dictionary: a dictionary is a table, a nested dictionary a sub-table, a string, a
# boolean and an integer themselves, and an array of strings an array. Nothing the config files hold is else: a date, data or a uid
# is refused, naming its dotted key, as is an integer that does not fit a signed 64-bit one.
#
# Deviations from the Rust:
#   * The text is written here, not by komira's TOML writer (which refuses an array of tables, what the stores file is): the top
#     level as `"key" = value` lines, a nested dictionary as an inline table, so the text reads back to the same table but is not
#     the Rust's byte for byte (the Rust wrote `[table]` sections).
#   * The reason a text is not a property list is komira's `plist` words, not the Rust crate's.
# Not ported: nothing.
# =============================================================================

from plist import PlistKind, PlistValue, read_plist


struct RenderError(Copyable, Equatable, Movable, Writable):
    """Why a property list was not rendered."""

    comptime NOT_PLIST: Int = 0
    """The text is not a property list; `what` is why."""
    comptime NOT_DICTIONARY: Int = 1
    """The top level of the list is not a dictionary."""
    comptime UNSUPPORTED: Int = 2
    """`key` is `what`, which a TOML file cannot hold."""
    comptime INTEGER_RANGE: Int = 3
    """`key` does not fit a signed 64-bit integer."""

    var kind: Int
    var key: String
    var what: String

    def __init__(out self, kind: Int, key: String, what: String):
        self.kind = kind
        self.key = key.copy()
        self.what = what.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.key == other.key and self.what == other.what

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_PLIST:
            writer.write("not a property list: ", self.what)
        elif self.kind == Self.NOT_DICTIONARY:
            writer.write("not a dictionary at its top level")
        elif self.kind == Self.UNSUPPORTED:
            writer.write(self.key, " is ", self.what, ", which a TOML file cannot hold")
        else:
            writer.write(self.key, " does not fit a signed 64-bit integer")


def _dotted(key: String, name: String) -> String:
    if key.byte_length() == 0:
        return name.copy()
    return key + "." + name


def _refuse(mut why: RenderError, kind: Int, key: String, what: String) -> Error:
    """Records the refusal in `why`, which `render` raises, and gives the error that unwinds to it."""
    why = RenderError(kind, key, what)
    return Error("refused")


def _hex4(n: Int) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for shift in range(3, -1, -1):
        out += String(digits[byte = (n >> (4 * shift)) & 15])
    return out^


def quoted(text: String) -> String:
    """`text` as a TOML basic string."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    for b in text.as_bytes():
        if b == UInt8(ord('"')) or b == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(b)
        elif b == UInt8(ord("\n")):
            out.extend("\\n".as_bytes())
        elif b == UInt8(ord("\t")):
            out.extend("\\t".as_bytes())
        elif b < 0x20 or b == 0x7F:
            out.extend(("\\u" + _hex4(Int(b))).as_bytes())
        else:
            out.append(b)
    out.append(UInt8(ord('"')))
    return String(unsafe_from_utf8=Span(out))


def _convert(value: PlistValue, key: String, inline: Bool, mut why: RenderError) raises -> String:
    """`value`, the value of `key`, as TOML: a dictionary as an inline table (the document's top level as lines)."""
    var kind = value.kind()
    if kind == PlistKind.DICTIONARY:
        var out = String()
        var first = True
        for name in value.keys():
            var text = quoted(name) + " = " + _convert(value.get(name), _dotted(key, name), True, why)
            if inline:
                if not first:
                    out += ", "
                out += text
            else:
                out += text + "\n"
            first = False
        if inline:
            return "{ " + out + " }" if not first else String("{}")
        return out^
    if kind == PlistKind.ARRAY:
        var out = String("[")
        for at in range(len(value)):
            if at > 0:
                out += ", "
            out += _convert(value.at(at), key + "[" + String(at) + "]", True, why)
        return out + "]"
    if kind == PlistKind.STRING:
        return quoted(value.as_string())
    if kind == PlistKind.BOOLEAN:
        return "true" if value.as_bool() else "false"
    if kind == PlistKind.REAL:
        return String(value.as_real())
    if kind == PlistKind.INTEGER:
        try:
            return String(value.as_signed())
        except:
            raise _refuse(why, RenderError.INTEGER_RANGE, key, String())
    if kind == PlistKind.DATE:
        raise _refuse(why, RenderError.UNSUPPORTED, key, "a date")
    if kind == PlistKind.DATA:
        raise _refuse(why, RenderError.UNSUPPORTED, key, "data")
    raise _refuse(why, RenderError.UNSUPPORTED, key, "a uid")


def render(bytes: Span[UInt8, _]) raises RenderError -> String:
    """The TOML text of the property list `bytes` (XML or binary), whose top level is a dictionary."""
    var value: PlistValue
    try:
        value = read_plist(bytes)
    except e:
        raise RenderError(RenderError.NOT_PLIST, String(), String(e))
    if value.kind() != PlistKind.DICTIONARY:
        raise RenderError(RenderError.NOT_DICTIONARY, String(), String())
    var why = RenderError(RenderError.NOT_PLIST, String(), "the list could not be read")
    try:
        return _convert(value, String(), False, why)
    except:
        raise why^
