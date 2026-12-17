# =============================================================================
# platform.mojo -- the platforms a package is built for.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/platform.rs.
#
# One operating system and CPU family each. The set is closed. The daemon knows
# its own platform from the target it was compiled for (`Platform.current`),
# never from a config file or from the machine at run time. Platforms are
# ordered by spelling, so a sorted list of platforms is sorted the same way as
# their spellings.
# =============================================================================

from std.sys import CompilationTarget

from hostkeeper_config.debug_text import debug_str


@fieldwise_init
struct Platform(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """One operating system and CPU family, ordered by spelling."""

    var _value: Int

    comptime LINUX_ARM64 = Platform(0)
    """`linux-arm64`."""
    comptime LINUX_X86_64 = Platform(1)
    """`linux-x86_64`."""
    comptime MACOS_ARM64 = Platform(2)
    """`macos-arm64`."""

    @staticmethod
    def all() -> List[Platform]:
        """Every platform, in the order of their spellings."""
        var out = List[Platform]()
        out.append(Platform.LINUX_ARM64)
        out.append(Platform.LINUX_X86_64)
        out.append(Platform.MACOS_ARM64)
        return out^

    def as_str(self) -> String:
        """The spelling: `linux-x86_64`, `linux-arm64` or `macos-arm64`."""
        if self._value == 0:
            return String("linux-arm64")
        if self._value == 1:
            return String("linux-x86_64")
        return String("macos-arm64")

    @staticmethod
    def current() -> Platform:
        """The platform of the target this code was compiled for."""
        comptime if CompilationTarget.is_macos():
            comptime assert not CompilationTarget.is_x86(), "hostkeeper runs on macos-arm64, not on an Intel Mac"
            return Platform.MACOS_ARM64
        else:
            comptime assert CompilationTarget.is_linux(), "hostkeeper runs on linux-x86_64, linux-arm64 or macos-arm64"
            comptime if CompilationTarget.is_x86():
                return Platform.LINUX_X86_64
            else:
                return Platform.LINUX_ARM64

    @staticmethod
    def parse(text: String) raises UnknownPlatform -> Platform:
        """The platform of exactly one of the three spellings; no other case or spelling is one."""
        var all = Platform.all()
        for i in range(len(all)):
            if all[i].as_str() == text:
                return all[i]
        raise UnknownPlatform.unknown(text)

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
        writer.write(self.as_str())


struct UnknownPlatform(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A spelling that is none of the three platforms."""

    comptime UNKNOWN: Int = 0
    """The one kind: the spelling is no platform."""

    var kind: Int
    """Which refusal this is: `UNKNOWN`."""
    var text: String
    """The spelling that was refused."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def unknown(text: String) -> Self:
        """The refusal of the spelling `text`."""
        return Self(Self.UNKNOWN, text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            debug_str(self.text),
            " is not a platform: one of linux-x86_64, linux-arm64, macos-arm64",
        )
