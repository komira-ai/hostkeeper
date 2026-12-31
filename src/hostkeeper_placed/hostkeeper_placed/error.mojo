# =============================================================================
# error.mojo -- why reading or switching the host's links refused or failed.
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/error.rs. `PlacedError.class_()` and `PlacedError.reason()` say how a step or
# force record reports it, in the form `hostkeeper_config.manifest.ManifestRefusal` uses. An error enum is one struct of a
# `kind` (`PATH_CONFLICT`, `CORRUPT`, `NEWER_SCHEMA`, `IO`, `LOCKED`, `UNITS`, `FOREIGN_LOCK`) with the fields of every kind,
# a static constructor per variant, and `write_to` writing the Rust `Display`. The `source` of an `Io` or a `Locked` error
# is the `IoError` it carries.
# =============================================================================

from hostkeeper_config.manifest import Class

from hostkeeper_placed._sys import IoError
from hostkeeper_placed.unit_control import UnitControlError

comptime SCHEMA_READ: UInt64 = 1
"""The schema this daemon reads and writes (`store.SCHEMA`; it is here so that the error can name it)."""


struct Owner(Copyable, Equatable, Movable, Writable):
    """What holds a path where a link of `current` or `previous` was expected."""

    comptime FILE: Int = 0
    """A regular file."""
    comptime DIRECTORY: Int = 1
    """A directory."""
    comptime LINK: Int = 2
    """A link to a target that is not a version beside it."""
    comptime OTHER: Int = 3
    """A socket, a pipe or a device."""
    var kind: Int
    """Which owner this is."""
    var target: String
    """The target of `LINK`."""

    def __init__(out self, kind: Int, target: String):
        self.kind = kind
        self.target = target.copy()

    @staticmethod
    def file() -> Self:
        """A regular file."""
        return Self(Self.FILE, String())

    @staticmethod
    def directory() -> Self:
        """A directory."""
        return Self(Self.DIRECTORY, String())

    @staticmethod
    def link(target: String) -> Self:
        """A link to `target`."""
        return Self(Self.LINK, target)

    @staticmethod
    def other() -> Self:
        """A socket, a pipe or a device."""
        return Self(Self.OTHER, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.target == other.target

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FILE:
            writer.write("a regular file")
        elif self.kind == Self.DIRECTORY:
            writer.write("a directory")
        elif self.kind == Self.LINK:
            writer.write("a link to ", self.target)
        else:
            writer.write("a socket, pipe or device")


struct PlacedError(Copyable, Movable, Writable):
    """Why reading or switching the host's links refused or failed."""

    comptime PATH_CONFLICT: Int = 0
    """`current` or `previous` is not a link to a version beside it: `Failed`, class release, `path_conflict`. Nothing was
    overwritten."""
    comptime CORRUPT: Int = 1
    """`placed.json` cannot be read as a record; it is left as it is."""
    comptime NEWER_SCHEMA: Int = 2
    """`placed.json` was written by a newer daemon; it is left as it is."""
    comptime IO: Int = 3
    """An operation on a path failed."""
    comptime LOCKED: Int = 4
    """Another daemon holds the lock of `placed.json`."""
    comptime UNITS: Int = 5
    """A call to the service manager failed (`#[error(transparent)]`)."""
    comptime FOREIGN_LOCK: Int = 6
    """`Store.save()` was given the lock of another record."""
    var kind: Int
    """Which failure this is."""
    var path: String
    """The path of `PATH_CONFLICT`, `CORRUPT`, `NEWER_SCHEMA`, `IO` and `LOCKED`."""
    var owner: Owner
    """What holds the path of `PATH_CONFLICT`."""
    var why: String
    """Why `CORRUPT`."""
    var schema: UInt64
    """The schema of `NEWER_SCHEMA`."""
    var op: String
    """What `IO` was doing: `read`, `write`, `fsync`, `rename`, `link`, `remove`, `inspect`, `read the link`, `list`, `open`."""
    var source: Optional[IoError]
    """The error of `IO` and `LOCKED`."""
    var units_error: Optional[UnitControlError]
    """The error of `UNITS` (the field is not `units`: that is the constructor of the variant)."""
    var lock: String
    """The lock file of `FOREIGN_LOCK`."""
    var record: String
    """The record `FOREIGN_LOCK` was to write."""

    def __init__(
        out self,
        kind: Int,
        path: String,
        owner: Owner,
        why: String,
        schema: UInt64,
        op: String,
        source: Optional[IoError],
        units_error: Optional[UnitControlError],
        lock: String,
        record: String,
    ):
        self.kind = kind
        self.path = path.copy()
        self.owner = owner.copy()
        self.why = why.copy()
        self.schema = schema
        self.op = op.copy()
        self.source = source.copy()
        self.units_error = units_error.copy()
        self.lock = lock.copy()
        self.record = record.copy()

    @staticmethod
    def path_conflict(path: String, owner: Owner) -> Self:
        """`path` is held by `owner`."""
        return Self(Self.PATH_CONFLICT, path, owner, String(), 0, String(), None, None, String(), String())

    @staticmethod
    def corrupt(path: String, why: String) -> Self:
        """`path` is not a placed-path record, for the reason `why`."""
        return Self(Self.CORRUPT, path, Owner.file(), why, 0, String(), None, None, String(), String())

    @staticmethod
    def newer_schema(path: String, schema: UInt64) -> Self:
        """`path` has the schema `schema`, which is newer than this daemon's."""
        return Self(Self.NEWER_SCHEMA, path, Owner.file(), String(), schema, String(), None, None, String(), String())

    @staticmethod
    def io(op: String, path: String, source: IoError) -> Self:
        """The error of the operation `op` on `path`."""
        return Self(
            Self.IO, path, Owner.file(), String(), 0, op, Optional[IoError](source.copy()), None, String(), String()
        )

    @staticmethod
    def locked(path: String, source: IoError) -> Self:
        """The lock `path` is held by another daemon, or cannot be taken."""
        return Self(
            Self.LOCKED, path, Owner.file(), String(), 0, String(), Optional[IoError](source.copy()), None, String(), String()
        )

    @staticmethod
    def units(error: UnitControlError) -> Self:
        """A call to the service manager failed (`#[from]`)."""
        return Self(
            Self.UNITS,
            String(),
            Owner.file(),
            String(),
            0,
            String(),
            None,
            Optional[UnitControlError](error.copy()),
            String(),
            String(),
        )

    @staticmethod
    def foreign_lock(lock: String, record: String) -> Self:
        """`lock` is not the lock of `record`."""
        return Self(Self.FOREIGN_LOCK, String(), Owner.file(), String(), 0, String(), None, None, lock, record)

    def class_(self) -> Class:
        """`Release` for `path_conflict`, `Environment` for a failure of the host."""
        if self.kind == Self.PATH_CONFLICT:
            return Class.RELEASE
        return Class.ENVIRONMENT

    def reason(self) -> String:
        """The reason token: `path_conflict`, `link_failed` or `daemon_reload_failed`."""
        if self.kind == Self.PATH_CONFLICT:
            return "path_conflict"
        if self.kind == Self.UNITS:
            return "daemon_reload_failed"
        return "link_failed"

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PATH_CONFLICT:
            writer.write(self.path, " is held by ", self.owner)
        elif self.kind == Self.CORRUPT:
            writer.write(self.path, " is not a placed-path record: ", self.why)
        elif self.kind == Self.NEWER_SCHEMA:
            writer.write(
                self.path,
                " has schema ",
                self.schema,
                "; this daemon reads schema ",
                SCHEMA_READ,
                " and leaves it as it is",
            )
        elif self.kind == Self.IO:
            writer.write("cannot ", self.op, " ", self.path, ": ", self.source.value())
        elif self.kind == Self.LOCKED:
            writer.write("another daemon holds ", self.path, ", or its lock cannot be taken: ", self.source.value())
        elif self.kind == Self.UNITS:
            writer.write(self.units_error.value())
        else:
            writer.write("the lock ", self.lock, " is not the lock of ", self.record)
