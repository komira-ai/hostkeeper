# =============================================================================
# outcome.mojo -- how an installer step fails: an outcome, a class and a reason, as a hook step ends (packages design
# section 5.1).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/outcome.rs. The reasons are those of `macos-pkg`'s failure table
# (packages-repositories.md section 4.7), with `package_scripts` of packages-native.md section 10.2, and their tokens are
# only ever added.
#
# Deviations from the Rust: the Rust `Reason::ALL` is the function `Reason.all()` and `Reason::class` is `class_of`
# (`class` is not a good name in Mojo); a `Reason` is a value with one of nine numbers, in the order of the Rust enum's
# variants, and `Class` and `Outcome` are two-valued the same way.
# =============================================================================


@fieldwise_init
struct Class(Equatable, ImplicitlyCopyable, Movable):
    """Who has to act: a release that is wrong, or a host that must be fixed or waited for."""

    var _value: Int

    comptime RELEASE = Class(0)
    """The package or the order is wrong; the same bytes fail on every host."""
    comptime ENVIRONMENT = Class(1)
    """The host is wrong or busy; the same bytes may install elsewhere or later."""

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
    """The entry names a repository or a package version, which an artifact entry never does."""
    comptime SIGNATURE = Reason(1)
    """The package is unsigned, its chain is not trusted, or its leaf is no configured signer."""
    comptime MANIFEST_INVALID = Reason(2)
    """The package's shape, identity, version, listing or payload breaks a rule of `stage`."""
    comptime PACKAGE_CONFLICT = Reason(3)
    """Another service records the identifier, or another package's receipt lists a payload file."""
    comptime PACKAGE_SCRIPTS = Reason(4)
    """No longer produced: a package may carry scripts, which `installer` runs. The token stays so a report of an older
    daemon still parses."""
    comptime UNSAFE_DIRECTORY = Reason(5)
    """A parent directory of a payload path is not root's, or another account can write it."""
    comptime PACKAGE_MANAGER_BUSY = Reason(6)
    """The Mac's `installer` is busy with another install."""
    comptime INSTALLER_ERROR = Reason(7)
    """`installer` failed, the receipt does not show the version, or an installed file differs."""
    comptime IO_ERROR = Reason(8)
    """The host's files could not be read or written, or a tool could not be run."""

    @staticmethod
    def all() -> List[Reason]:
        """Every reason, in token order."""
        var out = List[Reason]()
        out.append(Self.INSTALLER_ERROR)
        out.append(Self.IO_ERROR)
        out.append(Self.MANIFEST_INVALID)
        out.append(Self.ORDER_INVALID)
        out.append(Self.PACKAGE_CONFLICT)
        out.append(Self.PACKAGE_MANAGER_BUSY)
        out.append(Self.PACKAGE_SCRIPTS)
        out.append(Self.SIGNATURE)
        out.append(Self.UNSAFE_DIRECTORY)
        return out^

    def token(self) -> String:
        """The reason as the verdict carries it."""
        if self == Self.ORDER_INVALID:
            return "order_invalid"
        if self == Self.SIGNATURE:
            return "signature"
        if self == Self.MANIFEST_INVALID:
            return "manifest_invalid"
        if self == Self.PACKAGE_CONFLICT:
            return "package_conflict"
        if self == Self.PACKAGE_SCRIPTS:
            return "package_scripts"
        if self == Self.UNSAFE_DIRECTORY:
            return "unsafe_directory"
        if self == Self.PACKAGE_MANAGER_BUSY:
            return "package_manager_busy"
        if self == Self.INSTALLER_ERROR:
            return "installer_error"
        return "io_error"

    def class_of(self) -> Class:
        """Who has to act on it."""
        if (
            self == Self.ORDER_INVALID
            or self == Self.MANIFEST_INVALID
            or self == Self.PACKAGE_CONFLICT
            or self == Self.PACKAGE_SCRIPTS
            or self == Self.INSTALLER_ERROR
        ):
            return Class.RELEASE
        return Class.ENVIRONMENT

    def outcome(self) -> Outcome:
        """`Deferred` for a busy installer, which a later try may pass; `Failed` otherwise."""
        if self == Self.PACKAGE_MANAGER_BUSY:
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
"""The reason a step that succeeded reports when it found and corrected drift."""
