# =============================================================================
# target_error.mojo -- why a set's targets are refused, and why one entry is.
# =============================================================================
#
# The port of the two error enums of crates/hostkeeper-release/src/target.rs,
# `TargetError` and `EntryError`. Each is one struct with a `kind` (the Rust
# variant, numbered in the order the Rust enum declares them) and the payload
# of every variant; a field a kind does not use is empty or 0. Display is
# word for word the Rust `#[error(...)]` text, and `{:?}` of a string is
# `debug_str`.
#
# A factory is the snake_case of its variant's name. Where that name is also a
# field of the struct (`installer`, `digest`, `store`, `locator`, `manifest`,
# `repository`, `package`, `entry`), the factory has a trailing underscore.
# A nested error is kept as its Display text in `why`, except the manifest
# error inside `EntryError.MANIFEST` and the entry error inside
# `TargetError.ENTRY`, which stay typed.
# =============================================================================

from hostkeeper_config import Platform, UnknownPlatform, debug_str

from hostkeeper_release.grammar import LocatorError
from hostkeeper_release.manifest_error import ManifestError


struct EntryError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why one entry is refused."""

    comptime TOO_LARGE: Int = 0
    """Over `MAX_ENTRY_BYTES` encoded; `bytes` is the size."""
    comptime INSTALLER: Int = 1
    """The installer is not 1 to 32 bytes of `[a-z0-9-]`; `installer`."""
    comptime DIGEST: Int = 2
    """A digest is not 64 lower-case hex characters; `of`, `digest`."""
    comptime ZERO_BYTES: Int = 3
    """The artifact's size is 0."""
    comptime NO_ATTESTATION: Int = 4
    """No attestation on an artifact entry that is not of `macos-pkg`."""
    comptime MACOS_PKG_ATTESTATION: Int = 5
    """A `macos-pkg` entry with an attestation."""
    comptime ATTESTATION_BYTES: Int = 6
    """The attestation's size is 0 or over the limit; `size`."""
    comptime LOCATIONS: Int = 7
    """No location or too many; `of`, `count`."""
    comptime STORE: Int = 8
    """A location's store is not a store's name; `store`."""
    comptime LOCATOR: Int = 9
    """A location's locator breaks the grammar; `locator`, `why`."""
    comptime LOCATOR_BYTES: Int = 10
    """The locators of the entry are too long in all; `count`."""
    comptime NO_MANIFEST: Int = 11
    """No manifest."""
    comptime MANIFEST: Int = 12
    """The manifest breaks a rule; `manifest`."""
    comptime VERSION_WITHOUT_REPOSITORY: Int = 13
    """An artifact entry with a `package_version`."""
    comptime REPOSITORY: Int = 14
    """A repository entry's `repository` is not a name; `repository`."""
    comptime NO_PACKAGE_VERSION: Int = 15
    """A repository entry with no `package_version`."""
    comptime PACKAGE_VERSION: Int = 16
    """A repository entry's `package_version` breaks its grammar; `version`."""
    comptime ARTIFACT_FIELD: Int = 17
    """A repository entry with a field of an artifact; `field`."""
    comptime NO_BYTES: Int = 18
    """A `macos-pkg` repository entry with no `bytes`."""
    comptime NO_PACKAGE: Int = 19
    """A repository entry whose manifest has no `package`."""
    comptime PACKAGE: Int = 20
    """A repository entry's `manifest.package` breaks its grammar; `package`."""

    var kind: Int
    """One of the constants above."""
    var bytes: Int
    """The encoded size (TOO_LARGE)."""
    var size: UInt64
    """The attestation's size (ATTESTATION_BYTES)."""
    var installer: String
    """The installer's spelling (INSTALLER)."""
    var of: String
    """`artifact`, `attestation` or `package` (DIGEST); `artifact` or `attestation` (LOCATIONS)."""
    var digest: String
    """The digest (DIGEST)."""
    var count: Int
    """How many locations (LOCATIONS) or locator bytes (LOCATOR_BYTES)."""
    var store: String
    """The store (STORE)."""
    var locator: String
    """The locator (LOCATOR)."""
    var why: String
    """The text of the locator error (LOCATOR)."""
    var repository: String
    """The repository (REPOSITORY)."""
    var version: String
    """The package version (PACKAGE_VERSION)."""
    var field: String
    """The artifact field a repository entry sets (ARTIFACT_FIELD)."""
    var package: String
    """The package name (PACKAGE)."""
    var manifest: Optional[ManifestError]
    """The manifest's refusal (MANIFEST)."""

    def __init__(
        out self,
        kind: Int,
        *,
        bytes: Int = 0,
        size: UInt64 = 0,
        installer: String = "",
        of: String = "",
        digest: String = "",
        count: Int = 0,
        store: String = "",
        locator: String = "",
        why: String = "",
        repository: String = "",
        version: String = "",
        field: String = "",
        package: String = "",
        manifest: Optional[ManifestError] = None,
    ):
        """An error of `kind` with the payload its kind uses."""
        self.kind = kind
        self.bytes = bytes
        self.size = size
        self.installer = installer
        self.of = of
        self.digest = digest
        self.count = count
        self.store = store
        self.locator = locator
        self.why = why
        self.repository = repository
        self.version = version
        self.field = field
        self.package = package
        self.manifest = manifest.copy()

    @staticmethod
    def too_large(bytes: Int) -> Self:
        """The entry is `bytes` bytes encoded."""
        return Self(Self.TOO_LARGE, bytes=bytes)

    @staticmethod
    def installer_(installer: String) -> Self:
        """The installer's name breaks its grammar."""
        return Self(Self.INSTALLER, installer=installer)

    @staticmethod
    def digest_(of: String, digest: String) -> Self:
        """The `of` digest is not 64 lower-case hex characters."""
        return Self(Self.DIGEST, of=of, digest=digest)

    @staticmethod
    def zero_bytes() -> Self:
        """The artifact's size is 0."""
        return Self(Self.ZERO_BYTES)

    @staticmethod
    def no_attestation() -> Self:
        """The entry has no attestation."""
        return Self(Self.NO_ATTESTATION)

    @staticmethod
    def macos_pkg_attestation() -> Self:
        """The `macos-pkg` entry has an attestation."""
        return Self(Self.MACOS_PKG_ATTESTATION)

    @staticmethod
    def attestation_bytes(size: UInt64) -> Self:
        """The attestation's size is 0 or over the limit."""
        return Self(Self.ATTESTATION_BYTES, size=size)

    @staticmethod
    def locations(of: String, count: Int) -> Self:
        """The `of` has `count` locations, not 1 to 8."""
        return Self(Self.LOCATIONS, of=of, count=count)

    @staticmethod
    def store_(store: String) -> Self:
        """The store is not a store's name."""
        return Self(Self.STORE, store=store)

    @staticmethod
    def locator_(locator: String, e: LocatorError) -> Self:
        """The locator breaks the grammar for the reason `e`."""
        return Self(Self.LOCATOR, locator=locator, why=String(e))

    @staticmethod
    def locator_bytes(count: Int) -> Self:
        """The entry's locators are `count` bytes in all."""
        return Self(Self.LOCATOR_BYTES, count=count)

    @staticmethod
    def no_manifest() -> Self:
        """The entry has no manifest."""
        return Self(Self.NO_MANIFEST)

    @staticmethod
    def manifest_(e: ManifestError) -> Self:
        """The manifest breaks a rule."""
        return Self(Self.MANIFEST, manifest=Optional[ManifestError](e.copy()))

    @staticmethod
    def version_without_repository() -> Self:
        """The entry has a `package_version` and no repository."""
        return Self(Self.VERSION_WITHOUT_REPOSITORY)

    @staticmethod
    def repository_(repository: String) -> Self:
        """The repository is not a repository's name."""
        return Self(Self.REPOSITORY, repository=repository)

    @staticmethod
    def no_package_version() -> Self:
        """The repository entry has no `package_version`."""
        return Self(Self.NO_PACKAGE_VERSION)

    @staticmethod
    def package_version(version: String) -> Self:
        """The `package_version` breaks its grammar."""
        return Self(Self.PACKAGE_VERSION, version=version)

    @staticmethod
    def artifact_field(field: String) -> Self:
        """The repository entry sets `field`, a field of an artifact."""
        return Self(Self.ARTIFACT_FIELD, field=field)

    @staticmethod
    def no_bytes() -> Self:
        """The `macos-pkg` repository entry has no `bytes`."""
        return Self(Self.NO_BYTES)

    @staticmethod
    def no_package() -> Self:
        """The manifest of a repository entry has no `package`."""
        return Self(Self.NO_PACKAGE)

    @staticmethod
    def package_(package: String) -> Self:
        """The package's name breaks its grammar."""
        return Self(Self.PACKAGE, package=package)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        var kind = self.kind
        if kind == Self.TOO_LARGE:
            writer.write("the entry is ", self.bytes, " bytes encoded, more than 24576")
        elif kind == Self.INSTALLER:
            writer.write(
                "the installer ",
                debug_str(self.installer),
                " is not 1 to 32 bytes of a-z, 0-9 and `-`",
            )
        elif kind == Self.DIGEST:
            writer.write(
                "the ",
                self.of,
                " digest ",
                debug_str(self.digest),
                " is not 64 lower-case hex characters",
            )
        elif kind == Self.ZERO_BYTES:
            writer.write("the artifact's bytes is 0")
        elif kind == Self.NO_ATTESTATION:
            writer.write("the entry has no attestation")
        elif kind == Self.MACOS_PKG_ATTESTATION:
            writer.write(
                "the macos-pkg entry has an attestation; a package's signature and"
                " the pin are its trust, and no daemon checks one"
            )
        elif kind == Self.ATTESTATION_BYTES:
            writer.write("the attestation's bytes is ", self.size, ", not 1 to 1048576")
        elif kind == Self.LOCATIONS:
            writer.write("the ", self.of, " has ", self.count, " locations, not 1 to 8")
        elif kind == Self.STORE:
            writer.write(
                "the store ",
                debug_str(self.store),
                " is not 1 to 32 bytes of a-z, 0-9 and `-`",
            )
        elif kind == Self.LOCATOR:
            writer.write("the locator ", debug_str(self.locator), " ", self.why)
        elif kind == Self.LOCATOR_BYTES:
            writer.write(
                "the entry's locators are ", self.count, " bytes in all, more than 2048"
            )
        elif kind == Self.NO_MANIFEST:
            writer.write("the entry has no manifest")
        elif kind == Self.MANIFEST:
            if self.manifest:
                writer.write(self.manifest.value())
        elif kind == Self.VERSION_WITHOUT_REPOSITORY:
            writer.write("the entry has a package_version and no repository")
        elif kind == Self.REPOSITORY:
            writer.write(
                "the repository ",
                debug_str(self.repository),
                " is not 1 to 32 bytes of a-z, 0-9 and `-`",
            )
        elif kind == Self.NO_PACKAGE_VERSION:
            writer.write("the repository entry has no package_version")
        elif kind == Self.PACKAGE_VERSION:
            writer.write(
                "the package_version ",
                debug_str(self.version),
                " is not 1 to 128 bytes of A-Z, a-z, 0-9 and `.+~:_-` with a digit first",
            )
        elif kind == Self.ARTIFACT_FIELD:
            writer.write(
                "the repository entry sets ",
                self.field,
                ", a field of an artifact; it names no artifact",
            )
        elif kind == Self.NO_BYTES:
            writer.write("the macos-pkg repository entry needs bytes, the size of the .pkg")
        elif kind == Self.NO_PACKAGE:
            writer.write("the manifest of a repository entry needs package")
        else:
            writer.write(
                "the package ",
                debug_str(self.package),
                " is not 1 to 128 bytes of A-Z, a-z, 0-9 and `+._@-` with a letter or digit first",
            )

    def __eq__(self, other: Self) -> Bool:
        """Whether both are of one kind and write one text."""
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ in kind or text."""
        return not (self == other)


struct TargetError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a set's targets are refused (`target_invalid`)."""

    comptime NO_PLATFORM: Int = 0
    """No platform has a list."""
    comptime UNKNOWN_PLATFORM: Int = 1
    """A key is not one of the three platforms; `why`."""
    comptime ENTRIES: Int = 2
    """A list has no entry or too many; `platform`, `count`."""
    comptime DUPLICATE_INSTALLER: Int = 3
    """Two entries of one list name one installer; `platform`, `installer`."""
    comptime SELF_LIST: Int = 4
    """The service `hostkeeper` with a list that is not one native entry; `platform`."""
    comptime ENTRY: Int = 5
    """An entry breaks a rule; `platform`, `at`, `entry`."""

    var kind: Int
    """One of the constants above."""
    var platform: String
    """The platform's spelling."""
    var why: String
    """The text of the platform error (UNKNOWN_PLATFORM)."""
    var count: Int
    """How many entries the list has (ENTRIES)."""
    var installer: String
    """The installer named twice (DUPLICATE_INSTALLER)."""
    var at: Int
    """The entry's place in the list, from 0 (ENTRY)."""
    var entry: Optional[EntryError]
    """The rule the entry breaks (ENTRY)."""

    def __init__(
        out self,
        kind: Int,
        *,
        platform: String = "",
        why: String = "",
        count: Int = 0,
        installer: String = "",
        at: Int = 0,
        entry: Optional[EntryError] = None,
    ):
        """An error of `kind` with the payload its kind uses."""
        self.kind = kind
        self.platform = platform
        self.why = why
        self.count = count
        self.installer = installer
        self.at = at
        self.entry = entry.copy()

    @staticmethod
    def no_platform() -> Self:
        """The targets name no platform."""
        return Self(Self.NO_PLATFORM)

    @staticmethod
    def unknown_platform(e: UnknownPlatform) -> Self:
        """A key of the targets is not a platform."""
        return Self(Self.UNKNOWN_PLATFORM, why=String(e))

    @staticmethod
    def entries(platform: Platform, count: Int) -> Self:
        """The list of `platform` has `count` entries."""
        return Self(Self.ENTRIES, platform=platform.as_str(), count=count)

    @staticmethod
    def duplicate_installer(platform: Platform, installer: String) -> Self:
        """The list of `platform` has two entries of `installer`."""
        return Self(
            Self.DUPLICATE_INSTALLER, platform=platform.as_str(), installer=installer
        )

    @staticmethod
    def self_list(platform: Platform) -> Self:
        """The list of `platform` for the service hostkeeper is not one native entry."""
        return Self(Self.SELF_LIST, platform=platform.as_str())

    @staticmethod
    def entry_(platform: Platform, at: Int, e: EntryError) -> Self:
        """Entry `at` of `platform` breaks the rule `e`."""
        return Self(
            Self.ENTRY,
            platform=platform.as_str(),
            at=at,
            entry=Optional[EntryError](e.copy()),
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `#[error(...)]` text of this kind."""
        var kind = self.kind
        if kind == Self.NO_PLATFORM:
            writer.write("the targets name no platform")
        elif kind == Self.UNKNOWN_PLATFORM:
            writer.write("the targets key ", self.why)
        elif kind == Self.ENTRIES:
            writer.write(
                "the list of ",
                self.platform,
                " has ",
                self.count,
                " entries, not 1 to 8",
            )
        elif kind == Self.DUPLICATE_INSTALLER:
            writer.write(
                "the list of ",
                self.platform,
                " has two entries of the installer ",
                debug_str(self.installer),
            )
        elif kind == Self.SELF_LIST:
            writer.write(
                "the list of ",
                self.platform,
                " for the service hostkeeper is not one native entry",
            )
        else:
            writer.write("entry ", self.at, " of ", self.platform, ": ")
            if self.entry:
                writer.write(self.entry.value())

    def __eq__(self, other: Self) -> Bool:
        """Whether both are of one kind and write one text."""
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ in kind or text."""
        return not (self == other)
