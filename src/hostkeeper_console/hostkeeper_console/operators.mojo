# =============================================================================
# operators.mojo -- the console operators file (`--console-operators-file`, decision D9 of the console broker's design): which
# operators, by the name of their token, may use the console.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/operators.rs. The file is `[[operator]]` tables with `name` (1 to 32 bytes of
# `a-z`, `0-9` and `-`, the characters of the tokens file's names, each named once) and `power` (true unless the entry says
# false). A name that is not in the file has no console access, and no file at all (`Operators.nobody()`) means nobody has.
#
# Differences from the Rust: the text of a TOML error is komira's first line or the serde-shaped text of `toml_shape`, not the
# toml crate's; `Operators` keeps its entries in a list sorted by name (the file is at most 64 KiB), so two values that hold the
# same entries are equal whatever order the file wrote them in.
# =============================================================================

from hostkeeper_config.debug_text import debug_str

from hostkeeper_console.read_error import ReadError, read_text
from hostkeeper_console.toml_shape import (
    ShapeError,
    bool_of,
    entries_of,
    get_of,
    keys_of,
    missing_field,
    parse_document,
    string_of,
    unknown_field,
)

comptime FLAG: StaticString = "--console-operators-file"
"""The flag that names the file, which error texts name instead of its path."""

comptime MAX_FILE_BYTES: UInt64 = 1 << 16
"""The longest file read."""

comptime _MAX_NAME_BYTES = 32


struct OperatorsError(Copyable, Equatable, Movable, Writable):
    """Why the file is refused. The text names the flag, never the path."""

    comptime READ = 0
    """The file could not be read (`read_error` says why)."""
    comptime PARSE = 1
    """The text is not TOML of `[[operator]]` entries with `name` and `power`."""
    comptime NAME = 2
    """An entry's name is no token name."""
    comptime REPEATED = 3
    """Two entries name one operator."""

    var kind: Int
    var text: String
    """The whole message."""
    var read_error: Optional[ReadError]
    """For `READ`, the reason."""

    def __init__(out self, kind: Int, text: String, read_error: Optional[ReadError] = Optional[ReadError]()):
        self.kind = kind
        self.text = text.copy()
        self.read_error = read_error.copy()

    @staticmethod
    def of_read(error: ReadError) -> Self:
        return Self(Self.READ, String(error), Optional[ReadError](error.copy()))

    @staticmethod
    def parse(why: String) -> Self:
        return Self(Self.PARSE, String(FLAG, ": ", why))

    @staticmethod
    def name(index: Int, name: String) -> Self:
        return Self(
            Self.NAME,
            String(FLAG, ": operator ", index, ": the name ", debug_str(name), " is not 1 to 32 bytes of a-z, 0-9 and -"),
        )

    @staticmethod
    def repeated(name: String) -> Self:
        return Self(Self.REPEATED, String(FLAG, ": the operator ", name, " is named twice"))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind or self.text != other.text:
            return False
        if Bool(self.read_error) != Bool(other.read_error):
            return False
        if self.read_error:
            return self.read_error.value() == other.read_error.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


struct Need(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What a console call needs of the operator who makes it."""

    comptime CONSOLE = Need(0)
    """To open, list or close a console."""
    comptime POWER = Need(1)
    """To change a host's power or boot device (`Power`, `SetBootDevice`), which also needs `CONSOLE`."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Console" if self.index == 0 else "Power")


struct Denied(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why an operator may not make a console call."""

    comptime NO_CONSOLE_ACCESS = Denied(0)
    """The name is not in the file, or there is no file."""
    comptime POWER_NOT_PERMITTED = Denied(1)
    """The name is in the file with `power = false`, and the call needs power."""

    var index: Int

    def __init__(out self, index: Int):
        self.index = index

    def token(self) -> String:
        """The token the answer and the runbook name: `no_console_access` or `power_not_permitted`."""
        return String("no_console_access") if self.index == 0 else String("power_not_permitted")

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.token())


def is_name(text: String) -> Bool:
    """Whether `text` is a token's name: 1 to 32 bytes of `a-z`, `0-9` and `-`."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > _MAX_NAME_BYTES:
        return False
    for i in range(len(bytes)):
        var c = bytes[i]
        if not ((c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 45):
            return False
    return True


struct Operators(Copyable, Equatable, Movable):
    """The operators of the file, by name: whether each may change power."""

    var _names: List[String]
    """The names, sorted."""
    var _power: List[Bool]
    """Whether each name may change power."""

    def __init__(out self):
        self._names = List[String]()
        self._power = List[Bool]()

    @staticmethod
    def nobody() -> Self:
        """No operator: what the coordinator holds with no file."""
        return Self()

    def _find(self, name: String) -> Int:
        for i in range(len(self._names)):
            if self._names[i] == name:
                return i
        return -1

    def _add(mut self, name: String, power: Bool):
        var at = len(self._names)
        for i in range(len(self._names)):
            if name < self._names[i]:
                at = i
                break
        self._names.insert(at, name.copy())
        self._power.insert(at, power)

    @staticmethod
    def parse(text: String) raises OperatorsError -> Self:
        """The operators of the file's text `text`: refused when the text is not the file's TOML, names an operator that is no
        token name, or names one twice."""
        var entries = List[Tuple[String, Bool]]()
        var failed = Optional[ShapeError]()
        try:
            entries = _entries(text)
        except e:
            failed = Optional[ShapeError](e^)
        if failed:
            raise OperatorsError.parse(failed.value().text)
        var out = Self()
        for index in range(len(entries)):
            var name = entries[index][0].copy()
            if not is_name(name):
                raise OperatorsError.name(index + 1, name)
            if out._find(name) >= 0:
                raise OperatorsError.repeated(name)
            out._add(name, entries[index][1])
        return out^

    @staticmethod
    def read(path: String) raises OperatorsError -> Self:
        """The operators of the file at `path`: refused when it cannot be read, is over `MAX_FILE_BYTES` or not UTF-8, or its
        text is refused as `parse` refuses it."""
        var text: String
        try:
            text = read_text(path, String(FLAG), MAX_FILE_BYTES)
        except e:
            raise OperatorsError.of_read(e)
        return Self.parse(text)

    def check(self, name: String, need: Need) -> Optional[Denied]:
        """None when the operator `name` may make a call that needs `need`; else why not."""
        var at = self._find(name)
        if at < 0:
            return Optional[Denied](Denied.NO_CONSOLE_ACCESS)
        if not self._power[at] and need == Need.POWER:
            return Optional[Denied](Denied.POWER_NOT_PERMITTED)
        return Optional[Denied]()

    def __eq__(self, other: Self) -> Bool:
        return self._names == other._names and self._power == other._power

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _entries(text: String) raises ShapeError -> List[Tuple[String, Bool]]:
    """The `[[operator]]` entries of the file, in file order, once the whole document is held to its shape."""
    var document = parse_document(text.as_bytes())
    var tables = entries_of(document, String("operator"))
    var known = List[String]()
    known.append(String("name"))
    known.append(String("power"))
    var out = List[Tuple[String, Bool]]()
    for t in range(len(tables)):
        var name = Optional[String]()
        var power = True
        var keys = keys_of(tables[t])
        for i in range(len(keys)):
            if keys[i] == "name":
                name = Optional[String](string_of(get_of(tables[t], keys[i])))
            elif keys[i] == "power":
                power = bool_of(get_of(tables[t], keys[i]))
            else:
                raise unknown_field(keys[i], known)
        if not name:
            raise missing_field(String("name"))
        out.append((name.take(), power))
    return out^
