# =============================================================================
# xcode_version.mojo -- an Xcode version, its id, its channel and one release of the list.
# =============================================================================
#
# Ports `XcodeVersion`, `VersionError`, `XcodeId`, `Channel` and `XcodeRelease` of crates/hostkeeper-coordinator/src/xcode_feed.rs.
# A version is ordered by its numbers (`27.10` is newer than `27.9`, `27` is `27.0`), and two spellings of one number are two
# values, ordered by their text.
#
# Differences from the Rust: `Ord` is the method `compare` (-1, 0 or 1) and the operators `<`, `<=`, `>` and `>=`; an `enum` is a
# struct with `comptime` kinds, which order as the variants do; `Hash` is not ported (nothing here keys a map by a version).
#
# Not here: the parse of the list and the release the alerts wait for (xcode_feed.mojo), the form the stores keep a release in
# (kept_release.mojo).
# =============================================================================

from hostkeeper_config import debug_str


struct VersionError(Copyable, Equatable, Movable, Writable):
    """Why a version number is refused."""

    var text: String
    """The text that is no version number."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(debug_str(self.text), " is not a version number: dot-separated decimal numbers")


struct XcodeVersion(Copyable, Equatable, Movable, Writable):
    """An Xcode version number as the list writes it (`27.2`, `16.4.1`), ordered by its numbers: `27.10` is newer than `27.9`,
    and `27` is `27.0`."""

    var _text: String
    var _numbers: List[UInt32]

    def __init__(out self, var text: String, var numbers: List[UInt32]):
        self._text = text^
        self._numbers = numbers^

    @staticmethod
    def parse(text: String) raises VersionError -> Self:
        """`text` as a version number: one to four decimal numbers separated by dots, each of at most `UInt32.max`. Raises
        `VersionError` for an empty part, a part of anything but digits, a fifth part or a number that is too large."""
        var bytes = text.as_bytes()
        var numbers = List[UInt32]()
        var value = 0
        var digits = 0
        for i in range(len(bytes) + 1):
            if i == len(bytes) or bytes[i] == 46:
                if digits == 0 or len(numbers) == 4:
                    raise VersionError(text)
                numbers.append(UInt32(value))
                value = 0
                digits = 0
                continue
            var b = Int(bytes[i])
            if b < 48 or b > 57:
                raise VersionError(text)
            value = value * 10 + (b - 48)
            if value > 4294967295:
                raise VersionError(text)
            digits += 1
        return Self(text.copy(), numbers^)

    def as_str(self) -> String:
        """The number as the list wrote it."""
        return self._text.copy()

    def _number(self, i: Int) -> UInt32:
        """The `i`th number, 0 past the last."""
        if i < len(self._numbers):
            return self._numbers[i]
        return 0

    def compare(self, other: Self) -> Int:
        """-1, 0 or 1 as `self` is older than, the same as or newer than `other`: by the numbers (a missing one is 0), then
        by the text."""
        var width = max(len(self._numbers), len(other._numbers))
        for i in range(width):
            var mine = self._number(i)
            var theirs = other._number(i)
            if mine < theirs:
                return -1
            if mine > theirs:
                return 1
        if self._text < other._text:
            return -1
        if self._text > other._text:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self.compare(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self.compare(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self.compare(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self.compare(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._text)


struct XcodeId(Copyable, Equatable, Movable, Writable):
    """One Xcode: its version and its build (`27.2`, `27B52`), ordered by version, then by build."""

    var version: XcodeVersion
    """The version number."""
    var build: String
    """Apple's build, as the list writes it."""

    def __init__(out self, var version: XcodeVersion, build: String):
        self.version = version^
        self.build = build.copy()

    def compare(self, other: Self) -> Int:
        """-1, 0 or 1 as `self` is older than, the same as or newer than `other`: by version, then by build."""
        var order = self.version.compare(other.version)
        if order != 0:
            return order
        if self.build < other.build:
            return -1
        if self.build > other.build:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.build == other.build

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        return self.compare(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self.compare(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self.compare(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self.compare(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.version, " (", self.build, ")")


struct Channel(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What kind of entry of the list a release is."""

    comptime RELEASE: UInt8 = 0
    """A release: the list's `release`."""
    comptime BETA: UInt8 = 1
    """A beta: the list's `beta`, and `dp` (a developer preview)."""
    comptime RELEASE_CANDIDATE: UInt8 = 2
    """A release candidate: the list's `rc`, and `gm` and `gmSeed` (a golden master, the candidate's earlier name)."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def as_str(self) -> String:
        """Its token, as the store keeps it: `release`, `beta` or `rc`."""
        if self.kind == Self.RELEASE:
            return String("release")
        if self.kind == Self.BETA:
            return String("beta")
        return String("rc")

    @staticmethod
    def of_token(text: String) -> Optional[Self]:
        """The channel of the store's token `text`: none for any other text."""
        if text == "release":
            return Optional[Self](Self(Self.RELEASE))
        if text == "beta":
            return Optional[Self](Self(Self.BETA))
        if text == "rc":
            return Optional[Self](Self(Self.RELEASE_CANDIDATE))
        return Optional[Self]()

    @staticmethod
    def of_feed(key: String) -> Optional[Self]:
        """The channel of the list's release type `key` (`release`; `beta`, `dp`; `rc`, `gm`, `gmSeed`): none for a type this
        build does not know."""
        if key == "release":
            return Optional[Self](Self(Self.RELEASE))
        if key == "beta" or key == "dp":
            return Optional[Self](Self(Self.BETA))
        if key == "rc" or key == "gm" or key == "gmSeed":
            return Optional[Self](Self(Self.RELEASE_CANDIDATE))
        return Optional[Self]()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct XcodeRelease(Copyable, Equatable, Movable, Writable):
    """One entry of the list, as the coordinator keeps it."""

    var id: XcodeId
    """Its version and build."""
    var channel: Channel
    """Release, beta or release candidate."""
    var requires_macos: String
    """The macOS version it requires, as the list writes it (`26.6`)."""

    def __init__(out self, var id: XcodeId, channel: Channel, requires_macos: String):
        self.id = id^
        self.channel = channel
        self.requires_macos = requires_macos.copy()

    def compare(self, other: Self) -> Int:
        """-1, 0 or 1: by id, then by channel (release, beta, release candidate), then by the macOS it requires."""
        var order = self.id.compare(other.id)
        if order != 0:
            return order
        if self.channel.kind < other.channel.kind:
            return -1
        if self.channel.kind > other.channel.kind:
            return 1
        if self.requires_macos < other.requires_macos:
            return -1
        if self.requires_macos > other.requires_macos:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.channel == other.channel and self.requires_macos == other.requires_macos

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.id, " ", self.channel, " macOS ", self.requires_macos)
