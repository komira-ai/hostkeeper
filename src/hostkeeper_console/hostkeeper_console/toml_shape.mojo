# =============================================================================
# toml_shape.mojo -- the checks serde's `deny_unknown_fields` makes of a TOML document, for the console's three files.
# =============================================================================
#
# The Rust reads a file into a struct with `#[serde(deny_unknown_fields)]` and puts the first line of the toml crate's message
# in the error. komira's `toml` gives the parsed document only, so the shape is checked here, in the order serde does: the whole
# document first, table by table in the order the file wrote its keys, a key that is not known refused as it is met, a value of
# the wrong type refused as it is met, and a field that is missing after the last key.
#
# Differences from the Rust: a toml syntax error says komira's message (its first line), not the toml crate's; the texts of the
# shape checks are the serde ones (`unknown field`, `missing field`, `invalid type`), pinned by the tests of each file.
# =============================================================================

from toml import TomlError, TomlKind, TomlRefusal, TomlValue, parse_toml

from hostkeeper_config.debug_text import debug_str


struct ShapeError(Copyable, Movable, Writable):
    """Why the text of a console file is not the TOML the file takes: one line, quoting none of the file."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def first_line(text: String) -> String:
    """`text` up to its first line break."""
    var found = text.find("\n")
    if not found:
        return text.copy()
    return String(text[byte = 0 : found.value()])


def parse_document(bytes: Span[UInt8, _]) raises ShapeError -> TomlValue:
    """The TOML document `bytes` hold; a refusal is its first line."""
    var document: TomlValue
    try:
        document = parse_toml(bytes)
    except e:
        if e.refusal == TomlRefusal.NOT_UTF8:
            raise ShapeError("stream did not contain valid UTF-8")
        raise ShapeError(first_line(e.message))
    return document^


def _list_expected(known: List[String]) -> String:
    var names = List[String]()
    for i in range(len(known)):
        names.append(String("`", known[i], "`"))
    if len(names) == 1:
        return names[0].copy()
    if len(names) == 2:
        return names[0] + " or " + names[1]
    var out = String("one of ")
    for i in range(len(names)):
        if i > 0:
            out += ", "
        out += names[i]
    return out^


def unknown_field(key: String, known: List[String]) -> ShapeError:
    """The refusal of a key that is not one of `known`."""
    return ShapeError(String("unknown field `", key, "`, expected ", _list_expected(known)))


def missing_field(key: String) -> ShapeError:
    """The refusal of a table that lacks `key`."""
    return ShapeError(String("missing field `", key, "`"))


def _describe(value: TomlValue) -> String:
    var kind = value.kind()
    try:
        if kind == TomlKind.STRING:
            return String("string ", debug_str(value.as_string()))
        if kind == TomlKind.INTEGER:
            return String("integer `", value.as_int(), "`")
        if kind == TomlKind.BOOLEAN:
            return String("boolean `", "true" if value.as_bool() else "false", "`")
        if kind == TomlKind.FLOAT:
            return String("floating point `", value.as_float(), "`")
    except:
        pass
    if kind == TomlKind.ARRAY:
        return String("sequence")
    if kind == TomlKind.TABLE:
        return String("map")
    return String("datetime")


def invalid_type(value: TomlValue, expected: String) -> ShapeError:
    """The refusal of `value`, which is not `expected` (`a string`, `a boolean`, `a sequence`, `a map`)."""
    return ShapeError(String("invalid type: ", _describe(value), ", expected ", expected))


def keys_of(table: TomlValue) raises ShapeError -> List[String]:
    """The keys of the table `table`, in the order the file wrote them."""
    var out: List[String]
    try:
        out = table.keys()
    except e:
        raise ShapeError(first_line(e.message))
    return out^


def string_of(value: TomlValue) raises ShapeError -> String:
    """The text of a string value, or the refusal `invalid type`."""
    if value.kind() != TomlKind.STRING:
        raise invalid_type(value, String("a string"))
    var out: String
    try:
        out = value.as_string()
    except e:
        raise ShapeError(first_line(e.message))
    return out^


def bool_of(value: TomlValue) raises ShapeError -> Bool:
    """The value of a boolean value, or the refusal `invalid type`."""
    if value.kind() != TomlKind.BOOLEAN:
        raise invalid_type(value, String("a boolean"))
    var out: Bool
    try:
        out = value.as_bool()
    except e:
        raise ShapeError(first_line(e.message))
    return out


def get_of(table: TomlValue, key: String) raises ShapeError -> TomlValue:
    """A copy of the value of `key` of the table `table`."""
    var found: TomlValue
    try:
        found = table.get(key).copy()
    except e:
        raise ShapeError(first_line(e.message))
    return found^


def at_of(array: TomlValue, index: Int) raises ShapeError -> TomlValue:
    """A copy of element `index` of the array `array`."""
    var found: TomlValue
    try:
        found = array.at(index).copy()
    except e:
        raise ShapeError(first_line(e.message))
    return found^


def entries_of(document: TomlValue, array: String) raises ShapeError -> List[TomlValue]:
    """The tables of the array `array` of the document (none when the document does not have it), after the keys of the
    document are held to `array` alone. Each table is still to be held to its own keys by the caller."""
    var out = List[TomlValue]()
    var keys = keys_of(document)
    var known = List[String]()
    known.append(array.copy())
    for i in range(len(keys)):
        if keys[i] != array:
            raise unknown_field(keys[i], known)
        var found = get_of(document, keys[i])
        if found.kind() != TomlKind.ARRAY:
            raise invalid_type(found, String("a sequence"))
        for k in range(len(found)):
            var item = at_of(found, k)
            if item.kind() != TomlKind.TABLE:
                raise invalid_type(item, String("a map"))
            out.append(item^)
    return out^
