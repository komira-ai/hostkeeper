# =============================================================================
# prerequisites.mojo -- the host prerequisites: the things outside any package
# that a host group's hosts must have.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/prerequisites.rs.
#
# The coordinator names the prerequisites for each group (feature
# `prerequisites-v1`) and the daemon on each host makes sure of them.
#
# - `Prerequisite`: the prerequisites this release knows, each with its name on
#   the wire and the platform it applies to: `xcode-command-line-tools` on
#   macOS, and on Linux six packages of the distribution's own archive, each
#   named by its package (`crun`, `fuse3`, `ipmitool`, `nftables`, `uidmap`,
#   `xfsprogs`);
# - `is_name`: the grammar of a name, which a daemon checks before it knows the
#   name, so that a name a newer coordinator sends is reported as not known
#   rather than refused whole;
# - `check_set`: a whole set: at most `MAX_PREREQUISITES` names, each by the
#   grammar, none twice;
# - `digest`: the SHA-256 of a set, which the coordinator sends with it and the
#   daemon reports once it holds the set.
# =============================================================================

from crypto import hex_lower_array_32, sha256

comptime MAX_PREREQUISITES: Int = 16
"""The most names of one set."""
comptime MAX_NAME_BYTES: Int = 64
"""The most bytes of one name."""

comptime _HYPHEN: Int = 45
comptime _DIGIT_0: Int = 48
comptime _DIGIT_9: Int = 57
comptime _LOWER_A: Int = 97
comptime _LOWER_Z: Int = 122
comptime _NEWLINE: Int = 10


struct Prerequisite(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A prerequisite this release knows. They are ordered by their names, as the Rust derive orders the variants."""

    comptime CRUN = Self(0)
    """The distribution's package `crun`, the OCI container runtime, on Linux only."""
    comptime FUSE3 = Self(1)
    """The distribution's package `fuse3`, the FUSE 3 tools and library, on Linux only."""
    comptime IPMITOOL = Self(2)
    """The distribution's package `ipmitool`, which talks to the host's BMC, on Linux only."""
    comptime NFTABLES = Self(3)
    """The distribution's package `nftables`, the `nft` firewall tool, on Linux only."""
    comptime UIDMAP = Self(4)
    """The distribution's package `uidmap` (`newuidmap`, `newgidmap`), on Linux only."""
    comptime XCODE_COMMAND_LINE_TOOLS = Self(5)
    """Apple's Command Line Tools for Xcode, on macOS only."""
    comptime XFSPROGS = Self(6)
    """The distribution's package `xfsprogs`, the XFS file system tools, on Linux only."""

    var _value: Int

    def __init__(out self, value: Int):
        self._value = value

    def name(self) -> String:
        """Its name on the wire and in the coordinator's file; for a Linux prerequisite, the name of its distribution
        package."""
        if self._value == 0:
            return "crun"
        if self._value == 1:
            return "fuse3"
        if self._value == 2:
            return "ipmitool"
        if self._value == 3:
            return "nftables"
        if self._value == 4:
            return "uidmap"
        if self._value == 5:
            return "xcode-command-line-tools"
        return "xfsprogs"

    @staticmethod
    def parse(name: String) -> Optional[Self]:
        """The prerequisite named `name`, when this release knows it."""
        var known = KNOWN()
        for i in range(len(known)):
            if known[i].name() == name:
                return Optional[Self](known[i])
        return Optional[Self]()

    def on_macos(self) -> Bool:
        """Whether it applies to a macOS host; a host of another platform reports it not applicable and does nothing
        for it."""
        return self._value == 5

    def on_linux(self) -> Bool:
        """Whether it applies to a Linux host (systemd or OpenRC)."""
        return self._value != 5

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    def __le__(self, other: Self) -> Bool:
        return self._value <= other._value

    def __gt__(self, other: Self) -> Bool:
        return self._value > other._value

    def __ge__(self, other: Self) -> Bool:
        return self._value >= other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def KNOWN() -> List[Prerequisite]:
    """Every prerequisite this release knows, in the order of their names."""
    var out = List[Prerequisite]()
    out.append(Prerequisite.CRUN)
    out.append(Prerequisite.FUSE3)
    out.append(Prerequisite.IPMITOOL)
    out.append(Prerequisite.NFTABLES)
    out.append(Prerequisite.UIDMAP)
    out.append(Prerequisite.XCODE_COMMAND_LINE_TOOLS)
    out.append(Prerequisite.XFSPROGS)
    return out^


struct PrerequisiteSetError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a set of names breaks a rule. A name is named by its place in the set, from 1."""

    comptime TOO_MANY: Int = 0
    """More than `MAX_PREREQUISITES` names (`count`)."""
    comptime NAME: Int = 1
    """A name that breaks the grammar of `is_name` (`place`)."""
    comptime TWICE: Int = 2
    """A name that an earlier one of the set already is (`place`, `first`)."""

    var kind: Int
    """Which refusal this is."""
    var count: Int
    """For `TOO_MANY`: how many there are; 0 otherwise."""
    var place: Int
    """The name's place, from 1; 0 for `TOO_MANY`."""
    var first: Int
    """For `TWICE`: the place of the first, from 1; 0 otherwise."""

    def __init__(out self, kind: Int, count: Int = 0, place: Int = 0, first: Int = 0):
        self.kind = kind
        self.count = count
        self.place = place
        self.first = first

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.count == other.count
            and self.place == other.place
            and self.first == other.first
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write(self.count, " prerequisites, more than the ", MAX_PREREQUISITES, " a set may hold")
        elif self.kind == Self.NAME:
            writer.write(
                "prerequisite ",
                self.place,
                " is not a prerequisite name (1 to ",
                MAX_NAME_BYTES,
                " bytes of a-z, 0-9 and -, starting with a letter, not ending with - or holding --)",
            )
        else:
            writer.write("prerequisite ", self.place, " is prerequisite ", self.first, " again")


def is_name(name: String) -> Bool:
    """Whether `name` keeps the grammar of a prerequisite's name: 1 to `MAX_NAME_BYTES` bytes of `a-z`, `0-9` and `-`,
    a letter first, not ending with `-` and holding no `--`."""
    var bytes = name.as_bytes()
    var count = len(bytes)
    if count < 1 or count > MAX_NAME_BYTES:
        return False
    var first = Int(bytes[0])
    if first < _LOWER_A or first > _LOWER_Z:
        return False
    var previous = 0
    for i in range(count):
        var byte = Int(bytes[i])
        var letter = byte >= _LOWER_A and byte <= _LOWER_Z
        var digit = byte >= _DIGIT_0 and byte <= _DIGIT_9
        if not (letter or digit or byte == _HYPHEN):
            return False
        if byte == _HYPHEN and previous == _HYPHEN:
            return False
        previous = byte
    return previous != _HYPHEN


def check_set(names: List[String]) raises PrerequisiteSetError:
    """Whether `names` keeps the rules of a set: at most `MAX_PREREQUISITES`, each a name by `is_name`, none twice. A
    name this release does not know keeps the rules. Raises the first rule broken."""
    if len(names) > MAX_PREREQUISITES:
        raise PrerequisiteSetError(PrerequisiteSetError.TOO_MANY, count=len(names))
    for index in range(len(names)):
        var place = index + 1
        if not is_name(names[index]):
            raise PrerequisiteSetError(PrerequisiteSetError.NAME, place=place)
        for earlier in range(index):
            if names[earlier] == names[index]:
                raise PrerequisiteSetError(PrerequisiteSetError.TWICE, place=place, first=earlier + 1)


def digest(names: List[String]) -> String:
    """The SHA-256 of `names`, each followed by one newline, in order, as 64 lower-case hex characters."""
    var buffer = List[UInt8]()
    for i in range(len(names)):
        for byte in names[i].as_bytes():
            buffer.append(byte)
        buffer.append(UInt8(_NEWLINE))
    var hash = sha256(Span(buffer))
    return hex_lower_array_32(hash)
