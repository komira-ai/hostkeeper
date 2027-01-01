# =============================================================================
# ssh_operators.mojo -- the operators file of `--ssh-operators-file`: who may have a certificate for which host.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_operators.rs (docs/design/ssh-through-coordinator.md, section 5). Default deny: an
# operator the file does not list, or a host outside the lists of the operator's entry, is refused, and so is every operator when the
# file lists none.
#
#     [[operator]]
#     name = "alice"                    # a user (and each API token they own) or a tokens file token
#     classes = ["fleet", "mac-build"]  # host classes (`fleet`, `control-plane`) or host groups
#     hosts = ["node-07"]               # host ids
#
# The file holds no secret. It is read at start, which refuses a file that does not parse, and again at every call that signs, so
# removing an entry takes effect with the next call.
#
# Differences from the Rust code:
# - The text after `the operators file does not parse: ` is komira's toml message or the reason of the shape written here, not the
#   `toml` crate's; the variant and the prefix are what the tests pin.
# - An unreadable file's reason is the text of Mojo's error, not Rust's `io::Error`; the too-long text is the Rust's.
# - `deny_unknown_fields` and the types of the fields are checked by hand over the keys of the tables.
# =============================================================================

from std.os import stat
from std.os.path import exists, isfile
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import debug_str
from hostkeeper_coordinator_fleet.caller import TokenName

comptime MAX_BYTES: Int = 256 * 1024
"""The most bytes the operators file holds."""


struct Class(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The class of a host: `fleet`, or `control-plane` for a host the control-plane CA signs for."""

    var _kind: Int

    comptime FLEET = Class(0)
    comptime CONTROL_PLANE = Class(1)

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def as_str(self) -> String:
        if self == Class.CONTROL_PLANE:
            return String("control-plane")
        return String("fleet")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Target(Copyable, Movable):
    """A host an operator asks for: its id, its host group (empty for none) and its class."""

    var id: String
    var group: String
    var class_: Class

    def __init__(out self, var id: String, var group: String, class_: Class):
        self.id = id^
        self.group = group^
        self.class_ = class_


struct OperatorsError(Copyable, Equatable, Movable, Writable):
    """Why the operators file is refused."""

    var kind: UInt8
    var path: String
    """For `READ`, the path."""
    var text: String
    """For `READ` the reason, for `PARSE` the parser's message, for `BAD_NAME` and `DUPLICATE` the name."""

    comptime READ: UInt8 = 0
    comptime PARSE: UInt8 = 1
    comptime BAD_NAME: UInt8 = 2
    comptime DUPLICATE: UInt8 = 3

    def __init__(out self, kind: UInt8, var path: String, var text: String):
        self.kind = kind
        self.path = path^
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.path == other.path and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == OperatorsError.READ:
            writer.write(self.path, ": ", self.text)
        elif self.kind == OperatorsError.PARSE:
            writer.write("the operators file does not parse: ", self.text)
        elif self.kind == OperatorsError.BAD_NAME:
            writer.write("the operators file names an operator ", debug_str(self.text), " that is not a token name")
        else:
            writer.write("the operators file lists the operator ", debug_str(self.text), " twice")


struct _Entry(Copyable, Movable):
    var name: String
    var classes: List[String]
    var hosts: List[String]

    def __init__(out self, var name: String):
        self.name = name^
        self.classes = List[String]()
        self.hosts = List[String]()


def _parse_error(why: String) -> OperatorsError:
    return OperatorsError(OperatorsError.PARSE, String(), why.copy())


def _get(table: TomlValue, key: String) raises OperatorsError -> TomlValue:
    try:
        return table.get(key).copy()
    except e:
        raise _parse_error(String(e))


def _keys(table: TomlValue) raises OperatorsError -> List[String]:
    try:
        return table.keys()
    except e:
        raise _parse_error(String(e))


def _at(array: TomlValue, index: Int) raises OperatorsError -> TomlValue:
    try:
        return array.at(index).copy()
    except e:
        raise _parse_error(String(e))


def _string(value: TomlValue) raises OperatorsError -> String:
    try:
        return value.as_string()
    except e:
        raise _parse_error(String(e))


def _strings(entry: TomlValue, key: String) raises OperatorsError -> List[String]:
    """The array of strings `key` of the entry holds, each once (a set); empty when the key is absent."""
    var out = List[String]()
    if not entry.has(key):
        return out^
    var array = _get(entry, key)
    if array.kind() != TomlKind.ARRAY:
        raise _parse_error(String("invalid type: the value of `") + key + "` is not a sequence")
    for i in range(len(array)):
        var one = _at(array, i)
        if one.kind() != TomlKind.STRING:
            raise _parse_error(String("invalid type: a value of `") + key + "` is not a string")
        var text = _string(one)
        var seen = False
        for j in range(len(out)):
            if out[j] == text:
                seen = True
        if not seen:
            out.append(text^)
    return out^


def _entry_of(entry: TomlValue) raises OperatorsError -> _Entry:
    if entry.kind() != TomlKind.TABLE:
        raise _parse_error(String("invalid type: an `operator` is not a table"))
    var keys = _keys(entry)
    for i in range(len(keys)):
        if keys[i] != "name" and keys[i] != "classes" and keys[i] != "hosts":
            raise _parse_error(String("unknown field `") + keys[i] + "`, expected one of `name`, `classes`, `hosts`")
    if not entry.has("name"):
        raise _parse_error(String("missing field `name`"))
    var value = _get(entry, "name")
    if value.kind() != TomlKind.STRING:
        raise _parse_error(String("invalid type: `name` is not a string"))
    var out = _Entry(_string(value))
    out.classes = _strings(entry, "classes")
    out.hosts = _strings(entry, "hosts")
    return out^


struct Operators(Copyable, Movable):
    """The operators file, read: each operator's entry."""

    var _entries: List[_Entry]

    def __init__(out self):
        """The file that lists no one (default deny)."""
        self._entries = List[_Entry]()

    @staticmethod
    def parse(text: String) raises OperatorsError -> Operators:
        """Reads the file `text`. Raises `PARSE` for text that is not TOML of this shape (an unknown key, a value of the wrong type, no
        `name`), `BAD_NAME` for a name that is not a token name (the first in file order), and `DUPLICATE` for a name listed twice."""
        var doc: TomlValue
        try:
            doc = parse_toml(text.as_bytes())
        except e:
            raise _parse_error(String(e))
        var keys = _keys(doc)
        for i in range(len(keys)):
            if keys[i] != "operator":
                raise _parse_error(String("unknown field `") + keys[i] + "`, expected `operator`")
        var entries = List[_Entry]()
        if doc.has("operator"):
            var array = _get(doc, "operator")
            if array.kind() != TomlKind.ARRAY:
                raise _parse_error(String("invalid type: `operator` is not a sequence"))
            for i in range(len(array)):
                entries.append(_entry_of(_at(array, i)))
        var seen = List[String]()
        for i in range(len(entries)):
            var name = entries[i].name.copy()
            try:
                _ = TokenName.parse(name)
            except:
                raise OperatorsError(OperatorsError.BAD_NAME, String(), name^)
            for j in range(len(seen)):
                if seen[j] == name:
                    raise OperatorsError(OperatorsError.DUPLICATE, String(), name^)
            seen.append(name^)
        var out = Operators()
        out._entries = entries^
        return out^

    @staticmethod
    def read(path: String) raises OperatorsError -> Operators:
        """Reads the file at `path`: at most `MAX_BYTES`. Raises `READ` naming the path, and what `parse` raises."""
        if not exists(path):
            raise OperatorsError(OperatorsError.READ, path.copy(), String("No such file or directory (os error 2)"))
        var text = String()
        var failed = Optional[String]()
        var size = 0
        try:
            size = Int(stat(path).st_size)
            if size <= MAX_BYTES and isfile(path):
                with open(path, "r") as file:
                    text = file.read()
            elif size <= MAX_BYTES:
                failed = Optional[String]("Is a directory (os error 21)")
        except e:
            failed = Optional[String](String(e))
        if size > MAX_BYTES:
            raise OperatorsError(OperatorsError.READ, path.copy(), String("longer than ", MAX_BYTES, " bytes"))
        if failed:
            raise OperatorsError(OperatorsError.READ, path.copy(), failed.take())
        return Operators.parse(text)

    def lists(self, name: String) -> Bool:
        """Whether the file has an entry for `name`."""
        for i in range(len(self._entries)):
            if self._entries[i].name == name:
                return True
        return False

    def permits(self, name: String, target: Target) -> Bool:
        """Whether the entry of `name` lists the host by id, by its class (`fleet`, `control-plane`) or by its host group."""
        for i in range(len(self._entries)):
            ref entry = self._entries[i]
            if entry.name != name:
                continue
            for j in range(len(entry.hosts)):
                if entry.hosts[j] == target.id:
                    return True
            for j in range(len(entry.classes)):
                if entry.classes[j] == target.class_.as_str():
                    return True
                if target.group.byte_length() > 0 and entry.classes[j] == target.group:
                    return True
        return False
