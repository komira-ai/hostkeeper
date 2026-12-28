# =============================================================================
# version_error.mojo -- why a version directory was not published, and how the step record reports it: each `UnpackError` has
# one reason token (`UnpackError.reason`).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/version/error.rs. Whatever the error, nothing outside the staging directory was
# changed and no version directory was created, with one exception: an `IO` or `NO_SPACE` from the last steps of the publish
# (the fsync of the service directory after the rename, the mode 0700 of the version directory and its fsync) leaves the
# version in place, whole and sealed, and the next publish of the same order takes it as it is and makes its directory 0700.
#
# Deviations from the Rust: `UnpackError` is one struct with a `kind` and the fields of every kind, a static constructor per
# Rust variant (`no_space`, `artifact_changed`, ...), and the Rust `Display` text word for word; the `io::Error` is
# hostkeeper_steps' `IoError`.
# =============================================================================

from std.sys.info import CompilationTarget

from hostkeeper_config import debug_str
from hostkeeper_steps._sys import IoError

comptime REASON_NO_SPACE = "no_space"
"""The disk or the quota is full."""
comptime REASON_ARTIFACT_CHANGED = "artifact_changed"
"""The version is on the host but is not what its seal says, or was sealed for another package."""
comptime REASON_DAEMON_TOO_OLD = "daemon_too_old"
"""The seal of a version was written by a newer hostkeeper than this one."""
comptime REASON_RESERVED_VERSION = "reserved_version"
"""The order names a version that is one of the package directory's own names (`current`, `previous`, `*.seal`, `*.tmp`)."""
comptime REASON_VERSION_TOO_LONG = "version_too_long"
"""The reason of `UnpackError.VERSION_TOO_LONG`."""
comptime REASON_IO_ERROR = "io_error"
"""The staging directory or a seal cannot be read or written right now, for a reason that is not a full disk: tried again
later."""

comptime _ENOSPC = 28
"""`ENOSPC` on Linux and on a Mac."""


def _edquot() -> Int:
    """`EDQUOT`: 122 on Linux, 69 on a Mac."""
    comptime if CompilationTarget.is_macos():
        return 69
    else:
        return 122


struct UnpackError(Copyable, Equatable, Movable, Writable):
    """Why `stage_filled` gave no sealed version."""

    comptime NO_SPACE: Int = 0
    """The disk or the quota is full (`source`)."""
    comptime ARTIFACT_CHANGED: Int = 1
    """The version is on the host already and is not what its seal says or what the order names (`version`, `why`). Nothing was
    touched."""
    comptime SEAL_UNREADABLE: Int = 2
    """The version is on the host already and its seal cannot be read now (`version`, `why`). Nothing was touched."""
    comptime SEAL_SCHEMA: Int = 3
    """The version is on the host already with a seal of a schema this daemon does not read (`version`, `found`). Nothing was
    touched."""
    comptime RESERVED_VERSION: Int = 4
    """The order's version is a name the package directory holds for itself (`version`). Nothing was touched."""
    comptime VERSION_TOO_LONG: Int = 5
    """The order's version keeps its rule but is too long for the names the package directory derives from it
    (`.<version>.seal.tmp` would pass 255 bytes) (`version`). Nothing was touched."""
    comptime IO: Int = 6
    """A call of the file system failed (`what`, `source`)."""
    var kind: Int
    """Which error this is."""
    var version: String
    var why: String
    var found: UInt64
    """The schema of the seal, for `SEAL_SCHEMA`."""
    var what: String
    """What was being done, for `IO`."""
    var source: IoError
    """The error beneath, for `NO_SPACE` and `IO`."""

    def __init__(
        out self, kind: Int, version: String, why: String, found: UInt64, what: String, source: IoError
    ):
        self.kind = kind
        self.version = version.copy()
        self.why = why.copy()
        self.found = found
        self.what = what.copy()
        self.source = source.copy()

    @staticmethod
    def no_space(source: IoError) -> Self:
        return Self(Self.NO_SPACE, String(), String(), UInt64(0), String(), source)

    @staticmethod
    def artifact_changed(version: String, why: String) -> Self:
        return Self(Self.ARTIFACT_CHANGED, version, why, UInt64(0), String(), IoError.other(String()))

    @staticmethod
    def seal_unreadable(version: String, why: String) -> Self:
        return Self(Self.SEAL_UNREADABLE, version, why, UInt64(0), String(), IoError.other(String()))

    @staticmethod
    def seal_schema(version: String, found: UInt64) -> Self:
        return Self(Self.SEAL_SCHEMA, version, String(), found, String(), IoError.other(String()))

    @staticmethod
    def reserved_version(version: String) -> Self:
        return Self(Self.RESERVED_VERSION, version, String(), UInt64(0), String(), IoError.other(String()))

    @staticmethod
    def version_too_long(version: String) -> Self:
        return Self(Self.VERSION_TOO_LONG, version, String(), UInt64(0), String(), IoError.other(String()))

    @staticmethod
    def io(what: String, source: IoError) -> Self:
        return Self(Self.IO, String(), String(), UInt64(0), what, source)

    @staticmethod
    def of_io(what: String, source: IoError) -> Self:
        """An error of a file-system call: `NO_SPACE` for `ENOSPC` and `EDQUOT`, `IO` naming `what` otherwise."""
        if source.errno == _ENOSPC or source.errno == _edquot():
            return Self.no_space(source)
        return Self.io(what, source)

    def reason(self) -> String:
        """The reason token a step record reports the error with."""
        if self.kind == Self.NO_SPACE:
            return REASON_NO_SPACE
        if self.kind == Self.ARTIFACT_CHANGED:
            return REASON_ARTIFACT_CHANGED
        if self.kind == Self.SEAL_SCHEMA:
            return REASON_DAEMON_TOO_OLD
        if self.kind == Self.RESERVED_VERSION:
            return REASON_RESERVED_VERSION
        if self.kind == Self.VERSION_TOO_LONG:
            return REASON_VERSION_TOO_LONG
        return REASON_IO_ERROR

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.version == other.version
            and self.why == other.why
            and self.found == other.found
            and self.what == other.what
            and self.source == other.source
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_SPACE:
            writer.write("no space left while publishing: ", self.source)
        elif self.kind == Self.ARTIFACT_CHANGED:
            writer.write("version ", self.version, " is on the host but ", self.why)
        elif self.kind == Self.SEAL_UNREADABLE:
            writer.write("the seal of version ", self.version, " cannot be read: ", self.why)
        elif self.kind == Self.SEAL_SCHEMA:
            writer.write(
                "the seal of version ", self.version, " has schema ", self.found, ", which this daemon does not read"
            )
        elif self.kind == Self.RESERVED_VERSION:
            writer.write("the version ", debug_str(self.version), " is a name the package directory holds for itself")
        elif self.kind == Self.VERSION_TOO_LONG:
            writer.write(
                "the version ",
                debug_str(self.version),
                " is too long for the names the package directory derives from it",
            )
        else:
            writer.write(self.what, ": ", self.source)
