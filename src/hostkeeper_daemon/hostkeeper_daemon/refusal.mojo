# =============================================================================
# refusal.mojo -- why the daemon did not run an order, or stopped without a verdict.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/refusal.rs. One token of a closed set: 1 to 64
# bytes of `[a-z0-9_]`, the token grammar of the protobuf files (`UpdateResult.reason`).
# The set is closed: a later verb adds its own variants here.
#
# Deviations from the Rust: the enum is a struct with a `kind` and `comptime` constants
# (the `Toward` pattern of `hostkeeper_steps.switch`); `Refusal::ALL` is `Refusal.all()`;
# `token()` and `name()` are table lookups; `From<&ManifestRefusal>` and `From<&PlacedError>`
# are `of_manifest` and `of_placed`. `write_to` prints the Rust `Debug` name (`InvalidOrder`),
# not the token.
# =============================================================================

from hostkeeper_config.manifest import Class, ManifestRefusal
from hostkeeper_placed.error import PlacedError


struct Refusal(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why an order was refused or stopped. Raised by the checks, so it is an error type."""

    var kind: UInt8
    """The position in the Rust enum and in `all()`, 0 to 53."""

    def __init__(out self, kind: UInt8):
        self.kind = kind

    comptime INVALID_ORDER = Refusal(0)
    """The order is malformed: no verb, no try, or a field that breaks its grammar. Refused before any lock is taken."""
    comptime NOT_IMPLEMENTED = Refusal(1)
    """The verb is not built into this daemon (the token stays in the closed set)."""
    comptime BUSY = Refusal(2)
    """Another package's order of the service is unfinished, or holds the service's lock."""
    comptime HALTED = Refusal(3)
    """The service is held by a halt until `clear_halt`."""
    comptime HALT_UNREADABLE = Refusal(4)
    """The service's held halt generation cannot be read: no order runs for it until it can."""
    comptime TRY_CONFLICT = Refusal(5)
    """The order has the try of the service's last order and other fields."""
    comptime STALE_TRY = Refusal(6)
    """The order's try is below the try of the service's last order."""
    comptime BELOW_RUNNING = Refusal(7)
    """An `update` to a version below the one the service runs."""
    comptime MANIFEST_MISMATCH = Refusal(8)
    """The package's manifest is refused: its name or version is not the order's, or it breaks a rule of the manifest."""
    comptime DAEMON_TOO_OLD = Refusal(9)
    """The package needs a newer hostkeeper than this daemon (`min_hostkeeper`)."""
    comptime PACKAGE_NOT_FOUND = Refusal(10)
    """The release channel has no such package (no longer produced; the token stays in the closed set)."""
    comptime DIGEST_MISMATCH = Refusal(11)
    """The package's bytes are not the digest the order names."""
    comptime NO_SPACE = Refusal(12)
    """The package cannot be staged: the disk is full."""
    comptime PACKAGE_FAILED = Refusal(13)
    """The package could not be fetched, verified or unpacked for another reason."""
    comptime RECORD_UNREADABLE = Refusal(14)
    """The service's step record cannot be read: no order runs for it until it can."""
    comptime RECORD_NEWER = Refusal(15)
    """The service's step record was written by a newer daemon, and is never changed."""
    comptime STORE_FAILED = Refusal(16)
    """A file of the daemon (the step record, the params file, a service directory) could not be read or written."""
    comptime RELEASE_UNREADABLE = Refusal(17)
    """A release on the host cannot be read now."""
    comptime LAUNCHER_FAILED = Refusal(18)
    """The step launcher failed; the step is left `running` in the record and a resend resumes it."""
    comptime UNSTOPPED = Refusal(19)
    """The dead-man could not stop a step at its bound: the service stays locked."""
    comptime SELF_SERVICE = Refusal(20)
    """A `force` of the service `hostkeeper`, which updates itself by its own path."""
    comptime ALREADY_INSTALLED = Refusal(21)
    """An `install` of a service that has a release installed."""
    comptime NOT_INSTALLED = Refusal(22)
    """An `update` or `force_rollback` of a service with no release installed."""
    comptime INSTALLING = Refusal(23)
    """A `force` of a service whose first install is under way."""
    comptime UNINSTALLING = Refusal(24)
    """An order of a service whose uninstall is unfinished, other than the uninstall itself."""
    comptime UNINSTALL_UNSUPPORTED = Refusal(25)
    """An `uninstall` the installed release has no way to run."""
    comptime PATH_CONFLICT = Refusal(26)
    """A `current` or `previous` of the service is not a link to a version beside it."""
    comptime LINK_FAILED = Refusal(27)
    """`placed.json` could not be read or written, or `current`, `previous` or a directory of the service could not be made or removed."""
    comptime BAD_VERSIONS_UNREADABLE = Refusal(28)
    """An `update` of `hostkeeper` while its local list of bad versions cannot be read."""
    comptime FETCH_FAILED = Refusal(29)
    """The release index or the package could not be downloaded (no longer produced)."""
    comptime ATTESTATION_UNAVAILABLE = Refusal(30)
    """The attestation bundle could not be downloaded (no longer produced)."""
    comptime NOT_ATTESTED = Refusal(31)
    """The package is not attested by the trusted signer (no longer produced)."""
    comptime BAD_ARCHIVE = Refusal(32)
    """The archive breaks a bound or a shape rule of design section 5.5."""
    comptime ARTIFACT_CHANGED = Refusal(33)
    """The version is on the host already and is not what its seal says, or was sealed for another archive."""
    comptime INDEX_INVALID = Refusal(34)
    """The release index is not the index of the version asked for (no longer produced)."""
    comptime INDEX_DIGEST_MISMATCH = Refusal(35)
    """The release index received does not have the SHA-256 the order names (no longer produced)."""
    comptime NO_PACKAGE_FOR_PLATFORM = Refusal(36)
    """The release index lists no package for this host's platform (no longer produced)."""
    comptime RESERVED_VERSION = Refusal(37)
    """The order's version is a name the package directory holds for itself."""
    comptime VERSION_TOO_LONG = Refusal(38)
    """The order's version is too long for the names the package directory derives from it."""
    comptime PACKAGE_IO_ERROR = Refusal(39)
    """The archive, the staging directory or a seal cannot be read or written right now, for a reason other than a full disk."""
    comptime VERIFY_UNAVAILABLE = Refusal(40)
    """On macOS, the check of the staged tree cannot be made now."""
    comptime ORDER_INVALID = Refusal(41)
    """The order's entry is not sound: its digest is not the order's `package_digest`, or a location breaks the grammar."""
    comptime INSTALLER_NOT_LISTED = Refusal(42)
    """The entry's installer is not one this daemon lists (reported as a deferral)."""
    comptime COORDINATOR_TOO_OLD = Refusal(43)
    """The entry is of a repository installer and names no repository (reported as a deferral)."""
    comptime MANIFEST_INVALID = Refusal(44)
    """The entry's manifest breaks a rule of its installer."""
    comptime NO_STORE = Refusal(45)
    """The host's `stores.toml` defines no store a location of the entry names (no longer produced)."""
    comptime STORE_DIGEST_MISMATCH = Refusal(46)
    """Every source that answered gave other bytes than the entry names, and only mirrors did (no longer produced)."""
    comptime NOTHING_RUNNING = Refusal(47)
    """`abort` of a service with no running step and none that could not be stopped."""
    comptime RECORD_READS = Refusal(48)
    """`clear_record` of a step record that reads, is absent, or is of a newer schema."""
    comptime STALE_HALT_GENERATION = Refusal(49)
    """`clear_halt` with a halt generation not above the one the service is held under."""
    comptime NOT_HALTED = Refusal(50)
    """A `maintain` `RETRY` or `PUT_BACK` of a turn that is not halted."""
    comptime PINNED = Refusal(51)
    """The service is pinned: an order that would change what it runs is deferred."""
    comptime PIN_UNREADABLE = Refusal(52)
    """The service's pin cannot be read: it is held as if pinned."""
    comptime NOT_KEPT = Refusal(53)
    """`hostkeeper activate` (or `pin`) of a version the host does not keep whole."""
    def token(self) -> String:
        """The token: 1 to 64 bytes of `[a-z0-9_]`."""
        return _tokens()[Int(self.kind)]

    def name(self) -> String:
        """The Rust variant name, as `Debug` prints it."""
        return _names()[Int(self.kind)]

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: the variant name."""
        writer.write(self.name())

    @staticmethod
    def all() -> List[Refusal]:
        """Every refusal, in the order of the enum (`Refusal::ALL`, 54 entries)."""
        var out = List[Refusal]()
        for i in range(54):
            out.append(Refusal(UInt8(i)))
        return out^

    @staticmethod
    def of_manifest(refusal: ManifestRefusal) -> Refusal:
        """`daemon_too_old` for a manifest that needs a newer daemon (class `Environment`), `manifest_mismatch` for every other
        refusal."""
        if refusal.class_() == Class.ENVIRONMENT:
            return Refusal.DAEMON_TOO_OLD
        return Refusal.MANIFEST_MISMATCH

    @staticmethod
    def of_placed(error: PlacedError) -> Refusal:
        """`path_conflict` for a `current` or `previous` that is not a link to a version beside it, `link_failed` for every failure
        of the host."""
        if error.kind == PlacedError.PATH_CONFLICT:
            return Refusal.PATH_CONFLICT
        return Refusal.LINK_FAILED


def _names() -> List[String]:
    """The Rust variant names, in the order of `Refusal.all()`."""
    var out = List[String]()
    out.append("InvalidOrder")
    out.append("NotImplemented")
    out.append("Busy")
    out.append("Halted")
    out.append("HaltUnreadable")
    out.append("TryConflict")
    out.append("StaleTry")
    out.append("BelowRunning")
    out.append("ManifestMismatch")
    out.append("DaemonTooOld")
    out.append("PackageNotFound")
    out.append("DigestMismatch")
    out.append("NoSpace")
    out.append("PackageFailed")
    out.append("RecordUnreadable")
    out.append("RecordNewer")
    out.append("StoreFailed")
    out.append("ReleaseUnreadable")
    out.append("LauncherFailed")
    out.append("Unstopped")
    out.append("SelfService")
    out.append("AlreadyInstalled")
    out.append("NotInstalled")
    out.append("Installing")
    out.append("Uninstalling")
    out.append("UninstallUnsupported")
    out.append("PathConflict")
    out.append("LinkFailed")
    out.append("BadVersionsUnreadable")
    out.append("FetchFailed")
    out.append("AttestationUnavailable")
    out.append("NotAttested")
    out.append("BadArchive")
    out.append("ArtifactChanged")
    out.append("IndexInvalid")
    out.append("IndexDigestMismatch")
    out.append("NoPackageForPlatform")
    out.append("ReservedVersion")
    out.append("VersionTooLong")
    out.append("PackageIoError")
    out.append("VerifyUnavailable")
    out.append("OrderInvalid")
    out.append("InstallerNotListed")
    out.append("CoordinatorTooOld")
    out.append("ManifestInvalid")
    out.append("NoStore")
    out.append("StoreDigestMismatch")
    out.append("NothingRunning")
    out.append("RecordReads")
    out.append("StaleHaltGeneration")
    out.append("NotHalted")
    out.append("Pinned")
    out.append("PinUnreadable")
    out.append("NotKept")
    return out^


def _tokens() -> List[String]:
    """The tokens, in the order of `Refusal.all()`."""
    var out = List[String]()
    out.append("invalid_order")
    out.append("not_implemented")
    out.append("busy")
    out.append("halted")
    out.append("halt_unreadable")
    out.append("try_conflict")
    out.append("stale_try")
    out.append("below_running")
    out.append("manifest_mismatch")
    out.append("daemon_too_old")
    out.append("package_not_found")
    out.append("digest_mismatch")
    out.append("no_space")
    out.append("package_failed")
    out.append("record_unreadable")
    out.append("record_newer")
    out.append("store_failed")
    out.append("release_unreadable")
    out.append("launcher_failed")
    out.append("unstopped")
    out.append("self_service")
    out.append("already_installed")
    out.append("not_installed")
    out.append("installing")
    out.append("uninstalling")
    out.append("uninstall_unsupported")
    out.append("path_conflict")
    out.append("link_failed")
    out.append("bad_versions_unreadable")
    out.append("fetch_failed")
    out.append("attestation_unavailable")
    out.append("not_attested")
    out.append("bad_archive")
    out.append("artifact_changed")
    out.append("index_invalid")
    out.append("index_digest_mismatch")
    out.append("no_package_for_platform")
    out.append("reserved_version")
    out.append("version_too_long")
    out.append("io_error")
    out.append("verify_unavailable")
    out.append("order_invalid")
    out.append("installer_not_listed")
    out.append("coordinator_too_old")
    out.append("manifest_invalid")
    out.append("no_store")
    out.append("store_digest_mismatch")
    out.append("nothing_running")
    out.append("record_reads")
    out.append("stale_halt_generation")
    out.append("not_halted")
    out.append("pinned")
    out.append("pin_unreadable")
    out.append("not_kept")
    return out^
