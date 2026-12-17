# =============================================================================
# installer.mojo -- the installers a manifest's rules know.
# =============================================================================
#
# The port of crates/hostkeeper-release/src/installer.rs: `apt` and
# `macos-pkg`, what each is, and which is a backend of the repository
# installer. An installer is read from exactly one of its spellings.
# =============================================================================

from hostkeeper_config import debug_str

comptime ARCHIVE_INSTALLER = "hostkeeper-archive"
"""The name earlier releases used for hostkeeper's archive installer; never an installer of this package."""


struct UnknownInstaller(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """A name that is none of the installers this package knows."""

    comptime UNKNOWN: Int = 0
    """The one kind: a name that is no installer."""

    var kind: Int
    """Always `UNKNOWN`."""
    var text: String
    """The name as given."""

    def __init__(out self, text: String):
        self.kind = Self.UNKNOWN
        self.text = text.copy()

    @staticmethod
    def unknown(text: String) -> Self:
        """The refusal of the name `text`."""
        return Self(text)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(debug_str(self.text), " is not an installer this daemon knows")

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text


@fieldwise_init
struct Installer(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """An installer this package has the manifest rules of, ordered by spelling."""

    var _value: Int

    comptime APT = Installer(0)
    """`apt`: the repository installer's backend for apt."""
    comptime MACOS_PKG = Installer(1)
    """`macos-pkg`: a signed macOS flat package, fetched as an artifact."""

    @staticmethod
    def all() -> List[Installer]:
        """Every installer, in the order of their spellings."""
        var out = List[Installer]()
        out.append(Self.APT)
        out.append(Self.MACOS_PKG)
        return out^

    def as_str(self) -> String:
        """The name the entry and the daemon's list spell it with."""
        if self._value == 0:
            return "apt"
        return "macos-pkg"

    def is_native(self) -> Bool:
        """Whether it installs the platform's own package; both installers do."""
        return True

    def is_repository(self) -> Bool:
        """Whether it is a backend of the repository installer, whose entries are repository entries."""
        return self._value == 0

    @staticmethod
    def parse(text: String) raises UnknownInstaller -> Installer:
        """The installer of exactly one of the spellings; no other case or spelling."""
        var all = Self.all()
        for i in range(len(all)):
            if all[i].as_str() == text:
                return all[i]
        raise UnknownInstaller.unknown(text)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())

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
