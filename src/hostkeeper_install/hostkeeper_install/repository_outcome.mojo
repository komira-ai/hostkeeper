# =============================================================================
# repository_outcome.mojo -- how a step of the repository installer fails: an outcome, a class and a reason, as a hook
# step ends (packages.md section 5.1).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/outcome.rs. The reasons are those of packages-repositories.md
# section 4.5, the entry's own (section 2.3), those of packages-native.md section 10.2 and the two of `macos-pkg` the
# others lack (section 4.7: `unsafe_directory`, `installer_error`), so that the daemon reports a `macos-pkg` step's failure
# as it reports this installer's (`Failure.from_pkg`, the Rust `From`); their tokens are only ever added.
#
# Deviations from the Rust: the Rust `Reason::ALL` is the function `Reason.all()` and `Reason::class` is `class_of`
# (`class` is not a good name in Mojo); a `Reason` is a value with one of 21 numbers, in the order of the Rust enum's
# variants, and `Class` and `Outcome` are two-valued the same way.
# =============================================================================

from hostkeeper_install.outcome import Failure as PkgFailure, Reason as PkgReason


@fieldwise_init
struct Class(Equatable, ImplicitlyCopyable, Movable):
    """Who has to act: a release that is wrong, or a host that must be fixed or waited for."""

    var _value: Int

    comptime RELEASE = Class(0)
    """The package or the order is wrong; the same bytes fail on every host."""
    comptime ENVIRONMENT = Class(1)
    """The host is wrong or busy; the same bytes may install elsewhere or later."""

    def token(self) -> String:
        """The class as the verdict carries it."""
        if self == Self.RELEASE:
            return "release"
        return "environment"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


@fieldwise_init
struct Outcome(Equatable, ImplicitlyCopyable, Movable):
    """Whether the order failed, or is to be sent again later."""

    var _value: Int

    comptime FAILED = Outcome(0)
    """`Failed`: the step ended and changed nothing it was not allowed to keep."""
    comptime DEFERRED = Outcome(1)
    """`Deferred`: the step did not start its change; the order is to be sent again."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


@fieldwise_init
struct Reason(Equatable, ImplicitlyCopyable, Movable):
    """Why a step failed."""

    var _value: Int

    comptime ORDER_INVALID = Reason(0)
    """The entry's shape is not its installer's: an artifact entry naming a repository or a package version, or a repository entry naming an artifact (section 2.3)."""
    comptime COORDINATOR_TOO_OLD = Reason(1)
    """A repository installer's entry with no repository: only a coordinator that dropped the field can send it (section 2.3)."""
    comptime REPOSITORY_UNKNOWN = Reason(2)
    """The order's repository is not an entry of this host's configuration."""
    comptime FETCH_FAILED = Reason(3)
    """The repository could not be reached, or the download failed."""
    comptime SIGNATURE = Reason(4)
    """The suite's signature did not verify, or its `Valid-Until` passed."""
    comptime NOT_IN_REPOSITORY = Reason(5)
    """The index lists no package of that version for this host's architecture."""
    comptime PACKAGE_DIGEST_MISMATCH = Reason(6)
    """The index's SHA-256 of the package is not the order's pin."""
    comptime PACKAGE_TOO_LARGE = Reason(7)
    """The index's size of the package is over `max_package_bytes`."""
    comptime STORE_DIGEST_MISMATCH = Reason(8)
    """The index named the pin, but the downloaded file is other bytes."""
    comptime MANIFEST_INVALID = Reason(9)
    """The package's control fields or the entry's manifest break a rule of `stage`, or the hook program the manifest names is not an executable regular file of the package."""
    comptime PACKAGE_SCRIPTS = Reason(10)
    """No longer produced: a package may carry maintainer scripts. The token stays so a report of an older daemon still parses."""
    comptime PACKAGE_CONFLICT = Reason(11)
    """Another service records the same package."""
    comptime DEPENDENCY_MISSING = Reason(12)
    """A dependency is neither installed nor in the one repository."""
    comptime DEPENDENCY_CHANGES = Reason(13)
    """The install would change another package, or a purge would leave a dependent one."""
    comptime PACKAGE_MANAGER_BUSY = Reason(14)
    """The package manager's lock is held past the step's bound."""
    comptime DPKG_INTERRUPTED = Reason(15)
    """Dpkg was interrupted before this run and needs `dpkg --configure -a`."""
    comptime DPKG_ERROR = Reason(16)
    """The install failed, or the package manager does not show the version after it."""
    comptime IO_ERROR = Reason(17)
    """The host's files could not be read or written, or a tool could not be run."""
    comptime UNSAFE_DIRECTORY = Reason(18)
    """`macos-pkg`: a parent directory of a payload path is not root's, or another account can write it."""
    comptime INSTALLER_ERROR = Reason(19)
    """`macos-pkg`: `installer` failed, the receipt does not show the version, or an installed file differs."""
    comptime UNIT_NOT_LOADED = Reason(20)
    """After the install, systemd does not load the package's own unit: a unit an earlier release left in `/etc/systemd/system/` hides it (`repository_loaded`)."""

    @staticmethod
    def all() -> List[Reason]:
        """Every reason, in token order."""
        var out = List[Reason]()
        out.append(Self.COORDINATOR_TOO_OLD)
        out.append(Self.DEPENDENCY_CHANGES)
        out.append(Self.DEPENDENCY_MISSING)
        out.append(Self.DPKG_ERROR)
        out.append(Self.DPKG_INTERRUPTED)
        out.append(Self.FETCH_FAILED)
        out.append(Self.INSTALLER_ERROR)
        out.append(Self.IO_ERROR)
        out.append(Self.MANIFEST_INVALID)
        out.append(Self.NOT_IN_REPOSITORY)
        out.append(Self.ORDER_INVALID)
        out.append(Self.PACKAGE_CONFLICT)
        out.append(Self.PACKAGE_DIGEST_MISMATCH)
        out.append(Self.PACKAGE_MANAGER_BUSY)
        out.append(Self.PACKAGE_SCRIPTS)
        out.append(Self.PACKAGE_TOO_LARGE)
        out.append(Self.REPOSITORY_UNKNOWN)
        out.append(Self.SIGNATURE)
        out.append(Self.STORE_DIGEST_MISMATCH)
        out.append(Self.UNIT_NOT_LOADED)
        out.append(Self.UNSAFE_DIRECTORY)
        return out^

    def token(self) -> String:
        """The reason as the verdict carries it."""
        if self == Self.ORDER_INVALID:
            return "order_invalid"
        if self == Self.COORDINATOR_TOO_OLD:
            return "coordinator_too_old"
        if self == Self.REPOSITORY_UNKNOWN:
            return "repository_unknown"
        if self == Self.FETCH_FAILED:
            return "fetch_failed"
        if self == Self.SIGNATURE:
            return "signature"
        if self == Self.NOT_IN_REPOSITORY:
            return "not_in_repository"
        if self == Self.PACKAGE_DIGEST_MISMATCH:
            return "package_digest_mismatch"
        if self == Self.PACKAGE_TOO_LARGE:
            return "package_too_large"
        if self == Self.STORE_DIGEST_MISMATCH:
            return "store_digest_mismatch"
        if self == Self.MANIFEST_INVALID:
            return "manifest_invalid"
        if self == Self.PACKAGE_SCRIPTS:
            return "package_scripts"
        if self == Self.PACKAGE_CONFLICT:
            return "package_conflict"
        if self == Self.DEPENDENCY_MISSING:
            return "dependency_missing"
        if self == Self.DEPENDENCY_CHANGES:
            return "dependency_changes"
        if self == Self.PACKAGE_MANAGER_BUSY:
            return "package_manager_busy"
        if self == Self.DPKG_INTERRUPTED:
            return "dpkg_interrupted"
        if self == Self.DPKG_ERROR:
            return "dpkg_error"
        if self == Self.IO_ERROR:
            return "io_error"
        if self == Self.UNSAFE_DIRECTORY:
            return "unsafe_directory"
        if self == Self.INSTALLER_ERROR:
            return "installer_error"
        return "unit_not_loaded"

    def class_of(self) -> Class:
        """Who has to act on it (section 4.5's table)."""
        if (
            self == Self.ORDER_INVALID
            or self == Self.PACKAGE_DIGEST_MISMATCH
            or self == Self.PACKAGE_TOO_LARGE
            or self == Self.MANIFEST_INVALID
            or self == Self.PACKAGE_SCRIPTS
            or self == Self.PACKAGE_CONFLICT
            or self == Self.DPKG_ERROR
            or self == Self.INSTALLER_ERROR
        ):
            return Class.RELEASE
        return Class.ENVIRONMENT

    def outcome(self) -> Outcome:
        """`Deferred` for what a later try may pass with nothing changed on the host (section 4.5); `Failed` otherwise."""
        if (
            self == Self.COORDINATOR_TOO_OLD
            or self == Self.FETCH_FAILED
            or self == Self.NOT_IN_REPOSITORY
            or self == Self.STORE_DIGEST_MISMATCH
            or self == Self.PACKAGE_MANAGER_BUSY
        ):
            return Outcome.DEFERRED
        return Outcome.FAILED

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value


struct Failure(Copyable, Equatable, Movable, Writable):
    """A step's failure: its reason and what the daemon reports with it."""

    var _reason: Reason
    var _detail: String

    def __init__(out self, reason: Reason, detail: String):
        """A failure for `reason`, with `detail` as the report's text."""
        self._reason = reason
        self._detail = detail.copy()

    @staticmethod
    def from_pkg(failure: PkgFailure) -> Failure:
        """A `macos-pkg` step's failure as this installer's: the same reason, by its token, so the same class and outcome,
        and the same detail."""
        var pkg = failure.reason()
        var reason = Reason.IO_ERROR
        if pkg == PkgReason.ORDER_INVALID:
            reason = Reason.ORDER_INVALID
        elif pkg == PkgReason.SIGNATURE:
            reason = Reason.SIGNATURE
        elif pkg == PkgReason.MANIFEST_INVALID:
            reason = Reason.MANIFEST_INVALID
        elif pkg == PkgReason.PACKAGE_CONFLICT:
            reason = Reason.PACKAGE_CONFLICT
        elif pkg == PkgReason.PACKAGE_SCRIPTS:
            reason = Reason.PACKAGE_SCRIPTS
        elif pkg == PkgReason.UNSAFE_DIRECTORY:
            reason = Reason.UNSAFE_DIRECTORY
        elif pkg == PkgReason.PACKAGE_MANAGER_BUSY:
            reason = Reason.PACKAGE_MANAGER_BUSY
        elif pkg == PkgReason.INSTALLER_ERROR:
            reason = Reason.INSTALLER_ERROR
        return Failure(reason, failure.detail())

    def reason(self) -> Reason:
        """Why the step failed."""
        return self._reason

    def detail(self) -> String:
        """What the report says beside the reason."""
        return self._detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._reason == other._reason and self._detail == other._detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._reason.token(), ": ", self._detail)


comptime DRIFT_REPAIRED = "drift_repaired"
"""The reason a step that succeeded reports when it found and corrected drift (section 4.4)."""
