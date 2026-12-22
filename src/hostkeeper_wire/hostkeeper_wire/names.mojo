# =============================================================================
# names.mojo -- the names the wire and the certificates carry: a role, a host
# and a platform.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/names.rs.
#
# A `RoleName` is an open validated string: any well-formed name is a role, and
# this package knows no list of them. A `HostId` is a DNS label. A `Platform` is
# one of the platforms a release is built for, spelled as it is on the wire.
#
# In JSON a role name is a string, validated on read (`RoleName.from_json`) and
# written as a plain string (`RoleName.to_json`), as serde reads and writes the
# Rust type (`#[serde(try_from = "String", into = "String")]`). A JSON value
# that is not a string is refused with the same `RoleNameError` as a string that
# breaks the grammar: neither is a role name.
# =============================================================================

from json import JsonValue

# The longest role name, in bytes.
comptime ROLE_MAX_LEN: Int = 32
# The longest host id: a DNS label (`HostId.MAX_LEN`).
comptime _HOST_ID_MAX_LEN: Int = 63
# The kinds of `HostIdError`, in the order `HostId.parse` checks them.
comptime _EMPTY: Int = 0
comptime _TOO_LONG: Int = 1
comptime _CHARACTER: Int = 2
comptime _EDGE: Int = 3

comptime _HYPHEN: Int = 45
comptime _DIGIT_0: Int = 48
comptime _DIGIT_9: Int = 57
comptime _LOWER_A: Int = 97
comptime _LOWER_Z: Int = 122


def _is_lower(byte: Int) -> Bool:
    return byte >= _LOWER_A and byte <= _LOWER_Z


def _is_label_byte(byte: Int) -> Bool:
    """Whether `byte` is one of `a-z`, `0-9` and `-`."""
    return _is_lower(byte) or (byte >= _DIGIT_0 and byte <= _DIGIT_9) or byte == _HYPHEN


def _is_role_name(name: String) -> Bool:
    """The grammar of a role name: 1 to 32 bytes of `a-z`, `0-9` and `-`, a letter first, not ending with `-`, no `--`.
    """
    var bytes = name.as_bytes()
    var count = len(bytes)
    if count < 1 or count > ROLE_MAX_LEN:
        return False
    if not _is_lower(Int(bytes[0])):
        return False
    var previous = 0
    for i in range(count):
        var byte = Int(bytes[i])
        if not _is_label_byte(byte):
            return False
        if byte == _HYPHEN and previous == _HYPHEN:
            return False
        previous = byte
    return previous != _HYPHEN


struct RoleNameError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A string that is no role name."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("not a role name: 1 to 32 bytes of a-z, 0-9 and -, starting with a letter")


struct RoleName(Copyable, Equatable, Movable, Writable):
    """What a host runs, which decides its turn in an update and how many hosts of its kind may update at once.

    A name is lower-case ASCII letters, digits and `-`: 1 to 32 bytes, starting with a letter, with no trailing or
    doubled `-`. Any such name is a role; whether a service has the role is for its definition to say. `parse` and
    `from_json` are the checked ways to make one; the keyword-only initializer is theirs alone.
    """

    var _name: String

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with a name that keeps the grammar."""
        self._name = _checked.copy()

    @staticmethod
    def parse(name: String) raises RoleNameError -> Self:
        """The role named `name`, or `RoleNameError` when `name` breaks the grammar."""
        if not _is_role_name(name):
            raise RoleNameError()
        return Self(_checked=name)

    @staticmethod
    def from_json(value: JsonValue) raises RoleNameError -> Self:
        """The role a JSON value names: a JSON string that keeps the grammar; anything else is `RoleNameError`."""
        var text = String()
        try:
            # Refuses a value that is not a string.
            text = value.as_string()
        except:
            raise RoleNameError()
        return Self.parse(text)

    def to_json(self) -> JsonValue:
        """The role as a JSON string."""
        return JsonValue.from_string(self._name.copy())

    def as_str(self) -> String:
        """The name as text."""
        return self._name.copy()

    def name(self) -> String:
        """The name as text: `as_str`."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def __le__(self, other: Self) -> Bool:
        return self._name <= other._name

    def __gt__(self, other: Self) -> Bool:
        return self._name > other._name

    def __ge__(self, other: Self) -> Bool:
        return self._name >= other._name

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._name)


@fieldwise_init
struct HostIdError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a string is not a `HostId`: one of `EMPTY`, `TOO_LONG`, `CHARACTER` and `EDGE`."""

    var _kind: Int

    # The id is empty.
    comptime EMPTY = HostIdError(_EMPTY)
    # The id is longer than 63 characters.
    comptime TOO_LONG = HostIdError(_TOO_LONG)
    # The id has a character other than `a-z`, `0-9` and `-`.
    comptime CHARACTER = HostIdError(_CHARACTER)
    # The id starts or ends with `-`.
    comptime EDGE = HostIdError(_EDGE)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == _EMPTY:
            writer.write("a host id is empty")
        elif self._kind == _TOO_LONG:
            writer.write("a host id is longer than ", _HOST_ID_MAX_LEN, " characters")
        elif self._kind == _CHARACTER:
            writer.write("a host id has a character outside a-z, 0-9 and -")
        else:
            writer.write("a host id starts or ends with -")


struct HostId(Copyable, Equatable, Movable, Writable):
    """A host's id: `^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`. It is the certificate's one DNS name, so it is a valid DNS
    label and nothing else. `parse` is the checked way to make one; the keyword-only initializer is its alone.
    """

    var _id: String

    # The longest id: a DNS label.
    comptime MAX_LEN: Int = _HOST_ID_MAX_LEN

    def __init__(out self, *, _checked: String):
        """For `parse` alone, with an id that keeps the rules."""
        self._id = _checked.copy()

    @staticmethod
    def parse(text: String) raises HostIdError -> Self:
        """The host id `text` is, or the first rule it breaks: empty, too long, a character, an edge."""
        var bytes = text.as_bytes()
        var count = len(bytes)
        if count == 0:
            raise HostIdError(_EMPTY)
        if count > Self.MAX_LEN:
            raise HostIdError(_TOO_LONG)
        for i in range(count):
            if not _is_label_byte(Int(bytes[i])):
                raise HostIdError(_CHARACTER)
        if Int(bytes[0]) == _HYPHEN or Int(bytes[count - 1]) == _HYPHEN:
            raise HostIdError(_EDGE)
        return Self(_checked=text)

    def as_str(self) -> String:
        """The id as text."""
        return self._id.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id

    def __lt__(self, other: Self) -> Bool:
        return self._id < other._id

    def __le__(self, other: Self) -> Bool:
        return self._id <= other._id

    def __gt__(self, other: Self) -> Bool:
        return self._id > other._id

    def __ge__(self, other: Self) -> Bool:
        return self._id >= other._id

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._id)


@fieldwise_init
struct Platform(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A platform a release is built for: the `<platform>` of `<name>-<commit>-<platform>.tar.gz`. One of
    `LINUX_X86_64`, `LINUX_ARM64` and `DARWIN_ARM64`, ordered in that order. A host's platform comes from the `os` and
    `arch` entries of its node report (`from_report`).
    """

    var _index: Int

    # `linux-x86_64`.
    comptime LINUX_X86_64 = Platform(0)
    # `linux-arm64`.
    comptime LINUX_ARM64 = Platform(1)
    # `darwin-arm64`.
    comptime DARWIN_ARM64 = Platform(2)

    @staticmethod
    def all() -> List[Platform]:
        """Every platform, in the order `<` gives."""
        var platforms = List[Platform]()
        platforms.append(Self.LINUX_X86_64)
        platforms.append(Self.LINUX_ARM64)
        platforms.append(Self.DARWIN_ARM64)
        return platforms^

    @staticmethod
    def from_report(os: String, arch: String) -> Optional[Platform]:
        """The platform of a node that reports `os` (`linux` or `macos`) and `arch` (`x86_64` or `arm64`); none for
        any other pair, including `macos` on `x86_64`, for which no release is built.
        """
        if os == "linux" and arch == "x86_64":
            return Optional[Platform](Self.LINUX_X86_64)
        if os == "linux" and arch == "arm64":
            return Optional[Platform](Self.LINUX_ARM64)
        if os == "macos" and arch == "arm64":
            return Optional[Platform](Self.DARWIN_ARM64)
        return Optional[Platform]()

    @staticmethod
    def parse(name: String) -> Optional[Platform]:
        """The platform `as_str` names `name` for; none for any other text (the match is exact: no case folding, no
        trimming).
        """
        var platforms = Self.all()
        for i in range(len(platforms)):
            if name == String(platforms[i].as_str()):
                return Optional[Platform](platforms[i])
        return Optional[Platform]()

    def as_str(self) -> StaticString:
        """The name in file names and on the wire: `linux-x86_64`, `linux-arm64` or `darwin-arm64`."""
        if self._index == 0:
            return "linux-x86_64"
        if self._index == 1:
            return "linux-arm64"
        return "darwin-arm64"

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def __lt__(self, other: Self) -> Bool:
        return self._index < other._index

    def __le__(self, other: Self) -> Bool:
        return self._index <= other._index

    def __gt__(self, other: Self) -> Bool:
        return self._index > other._index

    def __ge__(self, other: Self) -> Bool:
        return self._index >= other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())
