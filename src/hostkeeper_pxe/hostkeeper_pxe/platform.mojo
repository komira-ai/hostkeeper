# =============================================================================
# platform.mojo -- the platforms network install has a boot set for: `linux-x86_64` and `linux-arm64`
# (docs/design/network-install.md, section 3). The port of crates/hostkeeper-pxe/src/platform.rs. A Mac never boots from
# the network.
# =============================================================================

from hostkeeper_config import debug_str


struct BootPlatform(Equatable, ImplicitlyCopyable, Movable, Writable):
    """A Linux platform with a boot set. Ordered by spelling (`<` below), so the platforms of a run are fetched, sealed and
    listed in the order of their names: `linux-arm64` before `linux-x86_64`."""

    var _value: Int

    comptime LINUX_ARM64 = BootPlatform(0)
    """`linux-arm64`."""
    comptime LINUX_X86_64 = BootPlatform(1)
    """`linux-x86_64`."""

    def __init__(out self, value: Int):
        self._value = value

    @staticmethod
    def all() -> List[BootPlatform]:
        """Both, in the order of their spellings."""
        var out = List[BootPlatform]()
        out.append(BootPlatform.LINUX_ARM64)
        out.append(BootPlatform.LINUX_X86_64)
        return out^

    @staticmethod
    def parse(text: String) raises NoBootSet -> BootPlatform:
        """The platform spelled `text`; any other spelling, a Mac's included, is refused by name."""
        for platform in BootPlatform.all():
            if platform.as_str() == text:
                return platform
        raise NoBootSet(text)

    def as_str(self) -> String:
        """The spelling, as `netboot.json` keys its boot sets: `linux-arm64`, `linux-x86_64`."""
        if self._value == 0:
            return "linux-arm64"
        return "linux-x86_64"

    def deb_arch(self) -> String:
        """The architecture as a deb names it: `arm64`, `amd64`."""
        if self._value == 0:
            return "arm64"
        return "amd64"

    def efi_arch(self) -> String:
        """The architecture as a UEFI boot file names it: `aa64`, `x64`."""
        if self._value == 0:
            return "aa64"
        return "x64"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct NoBootSet(Copyable, Equatable, Movable, Writable):
    """A spelling that is neither Linux platform."""

    var spelling: String

    def __init__(out self, spelling: String):
        self.spelling = spelling.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.spelling == other.spelling

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(debug_str(self.spelling), " is not a platform with a boot set: linux-x86_64 or linux-arm64")
