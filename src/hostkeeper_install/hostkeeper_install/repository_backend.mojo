# =============================================================================
# repository_backend.mojo -- what differs per package manager (packages-repositories.md section 4).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/backend.rs, as far as the registry of `installer` needs it: the backend
# is a struct that names its installer. The rest of the backend (the commands that read the index, simulate, download, install,
# hold, query and purge) comes with the repository modules and the apt backend, which extend `Backend`.
#
# What the backend reads of its tools' output is the values below: `Stanza` (one version's stanza of the signed index), `Fields`
# (a package file's identity), `Installed` (a package as the database shows it) and `Purged` (how a purge ended), which
# `apt_parse` answers.
#
# Deviations from the Rust: `Backend` is a struct with a kind where Rust's is a trait object (`&'static dyn Backend`).
# =============================================================================

from hostkeeper_release.installer import Installer


struct Stanza(Copyable, Equatable, Movable):
    """The stanza of one package version in the repository's signed index."""

    var sha256: String
    """The SHA-256 of the package file, lower-case hex."""
    var size: UInt64
    """The package file's size in bytes."""
    var filename: Optional[String]
    """The package file's path in the repository (`Filename`); none when the stanza has none."""

    def __init__(out self, sha256: String, size: UInt64, var filename: Optional[String]):
        self.sha256 = sha256.copy()
        self.size = size
        self.filename = filename^

    def __eq__(self, other: Self) -> Bool:
        if self.sha256 != other.sha256 or self.size != other.size:
            return False
        if Bool(self.filename) != Bool(other.filename):
            return False
        if self.filename:
            return self.filename.value() == other.filename.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Fields(Copyable, Equatable, Movable):
    """A package file's identity, as its control fields give it."""

    var package: String
    var version: String
    var architecture: String

    def __eq__(self, other: Self) -> Bool:
        return (
            self.package == other.package
            and self.version == other.version
            and self.architecture == other.architecture
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Installed(Copyable, Equatable, Movable):
    """A package as the host's package database shows it."""

    var version: String
    """The version the database holds."""
    var complete: Bool
    """Whether it is fully installed (`install ok installed`), not half-installed or half-configured."""

    def __eq__(self, other: Self) -> Bool:
        return self.version == other.version and self.complete == other.complete

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Purged(Copyable, Equatable, Movable):
    """How a purge ended."""

    comptime DONE: Int = 0
    """The package is gone, or was never there."""
    comptime BUSY: Int = 1
    """The package manager's lock is held; the purge may be tried again."""
    var kind: Int
    """`DONE` or `BUSY`."""
    var holder: String
    """`BUSY`: the tool's last line, which names the holder."""

    def __init__(out self, kind: Int, holder: String):
        self.kind = kind
        self.holder = holder.copy()

    @staticmethod
    def done() -> Self:
        return Self(Self.DONE, String())

    @staticmethod
    def busy(holder: String) -> Self:
        return Self(Self.BUSY, holder)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.holder == other.holder

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Backend(Copyable, Equatable, Movable):
    """One package manager's side of the repository installer."""

    comptime APT: Int = 0
    """The apt backend."""
    var kind: Int
    """Which package manager this is."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def installer(self) -> Installer:
        """The installer a host announces for this backend."""
        return Installer.APT

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind
