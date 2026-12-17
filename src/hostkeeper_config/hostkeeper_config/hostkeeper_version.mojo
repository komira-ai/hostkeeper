# =============================================================================
# hostkeeper_version.mojo -- a version of hostkeeper, `major.minor.patch`.
# =============================================================================
#
# The port of `HostkeeperVersion` and `BadHostkeeperVersion` of
# crates/hostkeeper-config/src/manifest.rs: three whole numbers with no
# pre-release or build suffix, ordered by the three numbers in turn.
# =============================================================================

from hostkeeper_config._text import all_digits, parse_u64, split
from hostkeeper_config.debug_text import debug_str


struct BadHostkeeperVersion(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a text is not a `HostkeeperVersion`."""

    comptime BAD: Int = 0
    """The one kind: the text is not `major.minor.patch`."""

    var kind: Int
    """Which refusal this is: `BAD`."""
    var text: String
    """The text that was refused."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def bad(text: String) -> Self:
        """The refusal of `text`."""
        return Self(Self.BAD, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            debug_str(self.text),
            " is not major.minor.patch: three whole numbers without leading zeros or a suffix",
        )


def _number(part: String) -> Optional[UInt64]:
    """One number of a version: digits, and no leading zero but in `0` itself."""
    if part.byte_length() == 0 or not all_digits(part):
        return Optional[UInt64]()
    if part.byte_length() > 1 and part.startswith("0"):
        return Optional[UInt64]()
    return parse_u64(part)


@fieldwise_init
struct HostkeeperVersion(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A version of hostkeeper: `major.minor.patch`, ordered by the three numbers in turn."""

    var major: UInt64
    """The first number."""
    var minor: UInt64
    """The second number."""
    var patch: UInt64
    """The third number."""

    @staticmethod
    def parse(text: String) raises BadHostkeeperVersion -> HostkeeperVersion:
        """The version `text` writes: exactly three numbers between dots, each without a leading zero."""
        var parts = split(text, 46)
        if len(parts) != 3:
            raise BadHostkeeperVersion.bad(text)
        var numbers = List[UInt64]()
        for i in range(3):
            var number = _number(parts[i])
            if not number:
                raise BadHostkeeperVersion.bad(text)
            numbers.append(number.value())
        return HostkeeperVersion(numbers[0], numbers[1], numbers[2])

    def __eq__(self, other: Self) -> Bool:
        return self.major == other.major and self.minor == other.minor and self.patch == other.patch

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.major != other.major:
            return self.major < other.major
        if self.minor != other.minor:
            return self.minor < other.minor
        return self.patch < other.patch

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.major, ".", self.minor, ".", self.patch)
