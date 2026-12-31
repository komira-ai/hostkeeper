# =============================================================================
# store_types.mojo -- what the pki directory's port is made of: its errors, its
# lock, the generation it reads, the port itself, the points where a test makes
# it fail, and the names of its files.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/store.rs up to `PkiDir` (lines 1 to
# 232, and the three name helpers at its end). `PkiDir`, the store on disk, is
# store.mojo; its layout is described there.
#
# Where the port differs from the Rust: a Rust enum with data is a struct with a
# `kind` and the fields its kinds use; `StoreLock` holds an open lock file (the
# flock is released when it is dropped), or nothing for a store that has no lock
# of its own; the fault gate of the tests is a handle (`FaultGate`) whose copies
# share the crossings it records, where Rust passes an `Arc` closure; the Debug
# text of `Stored` is its `write_to`.
# =============================================================================

from std.memory import ArcPointer

from libc.owned_fd import OwnedFd
from sync import SpinMutex

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._sys import IoError, join

comptime SCHEMA = UInt64(1)
"""The layout this release writes and reads."""

comptime LOCK = ".lock"
comptime SCHEMA_FILE = "SCHEMA"
comptime PENDING = "pending"
comptime KEY = "key"
comptime CERT = "cert.pem"
comptime CA = "ca.pem"
comptime COMPLETE = "COMPLETE"
comptime CURRENT = "current"
comptime CURRENT_TMP = "current.tmp"
comptime RENEW = "RENEW"


struct StoreError(Copyable, Equatable, Movable, Writable):
    """Why the pki directory could not be used."""

    comptime IO: Int = 0
    """An I/O error: `cannot use the pki directory: {cause}`."""
    comptime LOCKED: Int = 1
    """Another enroller holds the lock."""
    comptime NEWER_SCHEMA: Int = 2
    """The directory's schema is newer than this release reads."""
    comptime BAD_SCHEMA: Int = 3
    """`SCHEMA` does not hold a schema number."""
    comptime BAD_LINK: Int = 4
    """`current` points to something that is not a generation."""
    comptime NOT_PRIVATE: Int = 5
    """A directory or key is not the daemon's own."""
    comptime INCOMPLETE: Int = 6
    """A generation has no `COMPLETE` marker."""
    comptime GENERATIONS_EXHAUSTED: Int = 7
    """Every generation number is used."""
    var kind: Int
    """One of the constants."""
    var cause: IoError
    """The error of `IO` and `LOCKED`."""
    var number: UInt64
    """The schema of `NEWER_SCHEMA`, the generation of `INCOMPLETE`."""
    var text: String
    """The raw `SCHEMA` text of `BAD_SCHEMA`, the link target of `BAD_LINK`, the path of `NOT_PRIVATE`."""

    def __init__(out self, kind: Int, cause: IoError, number: UInt64, text: String):
        self.kind = kind
        self.cause = cause.copy()
        self.number = number
        self.text = text.copy()

    @staticmethod
    def from_io(cause: IoError) -> Self:
        """An I/O error, converted as `#[from]` does."""
        return Self(Self.IO, cause, 0, String())

    @staticmethod
    def io(cause: IoError) -> Self:
        """An I/O error (the same as `from_io`)."""
        return Self(Self.IO, cause, 0, String())

    @staticmethod
    def locked(cause: IoError) -> Self:
        """Another enroller holds the lock, said by `cause`."""
        return Self(Self.LOCKED, cause, 0, String())

    @staticmethod
    def newer_schema(found: UInt64) -> Self:
        """The directory has the schema `found`, newer than `SCHEMA`."""
        return Self(Self.NEWER_SCHEMA, IoError.other(String()), found, String())

    @staticmethod
    def bad_schema(text: String) -> Self:
        """`SCHEMA` holds `text`, which is not a schema number."""
        return Self(Self.BAD_SCHEMA, IoError.other(String()), 0, text)

    @staticmethod
    def bad_link(target: String) -> Self:
        """`current` points to `target`, which is not a generation."""
        return Self(Self.BAD_LINK, IoError.other(String()), 0, target)

    @staticmethod
    def not_private(path: String) -> Self:
        """`path` is not the daemon's own."""
        return Self(Self.NOT_PRIVATE, IoError.other(String()), 0, path)

    @staticmethod
    def incomplete(number: UInt64) -> Self:
        """Generation `number` has no `COMPLETE` marker."""
        return Self(Self.INCOMPLETE, IoError.other(String()), number, String())

    @staticmethod
    def generations_exhausted() -> Self:
        """Every generation number is used."""
        return Self(Self.GENERATIONS_EXHAUSTED, IoError.other(String()), 0, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write("cannot use the pki directory: ", self.cause)
        elif self.kind == Self.LOCKED:
            writer.write("the pki directory is locked by another enroller: ", self.cause)
        elif self.kind == Self.NEWER_SCHEMA:
            writer.write(
                "the pki directory has schema ",
                self.number,
                ", newer than schema ",
                SCHEMA,
                " this release reads; it is left as it is",
            )
        elif self.kind == Self.BAD_SCHEMA:
            writer.write("the pki directory's SCHEMA file does not hold a schema number: ", debug_str(self.text))
        elif self.kind == Self.BAD_LINK:
            writer.write(
                "the pki directory's current link points to ",
                debug_str(self.text),
                ", which is not a generation",
            )
        elif self.kind == Self.NOT_PRIVATE:
            writer.write(
                debug_str(self.text),
                " is not the daemon's own: a directory or key must be owned by it, not a link, and closed to group and"
                " others",
            )
        elif self.kind == Self.INCOMPLETE:
            writer.write("generation ", self.number, " of the pki directory has no COMPLETE marker")
        else:
            writer.write("the pki directory has used every generation number")


struct StoreLock(Movable, Writable):
    """The store lock. The pki directory is the holder's until it is dropped: the open lock file holds the flock, and
    closing it releases it."""

    var fd: Optional[OwnedFd]
    """The open lock file; none for a store that holds no file."""

    def __init__(out self, var fd: Optional[OwnedFd]):
        self.fd = fd^

    @staticmethod
    def holding(var fd: OwnedFd) -> Self:
        """A lock held for as long as `fd` lives: the open lock file of `PkiDir`."""
        return Self(Optional[OwnedFd](fd^))

    @staticmethod
    def nothing() -> Self:
        """A lock that holds nothing, for a store that is not a file."""
        return Self(Optional[OwnedFd]())

    def write_to(self, mut writer: Some[Writer]):
        writer.write("StoreLock")


struct KeyFrom(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Where the key of a new generation comes from."""

    comptime PENDING: Int = 0
    """The pending key: the first certificate of a host."""
    comptime GENERATION: Int = 1
    """The key of generation `number`: a renewal, or a return through `renewal_of`."""
    var kind: Int
    var number: UInt64

    def __init__(out self, kind: Int, number: UInt64):
        self.kind = kind
        self.number = number

    @staticmethod
    def pending() -> Self:
        return Self(Self.PENDING, 0)

    @staticmethod
    def generation(number: UInt64) -> Self:
        return Self(Self.GENERATION, number)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.number == other.number

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Stored(Copyable, Equatable, Movable, Writable):
    """A complete generation, as read from the directory. Its text leaves the key out."""

    var number: UInt64
    var dir: String
    var cert_pem: String
    var ca_pem: String
    var key_der: List[UInt8]

    def __init__(out self, number: UInt64, dir: String, cert_pem: String, ca_pem: String, var key_der: List[UInt8]):
        self.number = number
        self.dir = dir.copy()
        self.cert_pem = cert_pem.copy()
        self.ca_pem = ca_pem.copy()
        self.key_der = key_der^

    def cert_path(self) -> String:
        return join(self.dir, CERT)

    def ca_path(self) -> String:
        return join(self.dir, CA)

    def key_path(self) -> String:
        return join(self.dir, KEY)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.number == other.number
            and self.dir == other.dir
            and self.cert_pem == other.cert_pem
            and self.ca_pem == other.ca_pem
            and self.key_der == other.key_der
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Stored { number: ", self.number, ", dir: ", debug_str(self.dir), ', key_der: "<redacted>", .. }')


trait Store(Deinitable, Movable):
    """The port to the pki directory. Only the holder of the `StoreLock` that `open` returned calls the other methods."""

    def open(self) raises StoreError -> StoreLock:
        """Refuses a newer schema, takes the store lock (refused, not waited for, when another holder has it) and finishes
        or discards what a crash left."""
        ...

    def pending_key(self) raises StoreError -> Optional[List[UInt8]]:
        """The pending key, when there is one, made durable before it is returned: a key whose earlier write failed after
        its rename is fsynced here, so it is never posted before it is on disk."""
        ...

    def write_pending_key(self, pkcs8_der: Span[UInt8, _]) raises StoreError:
        """Writes the pending key, durably, mode 0600. Nothing is posted before this returns."""
        ...

    def current(self) raises StoreError -> Optional[Stored]:
        """The generation `current` points to."""
        ...

    def write_generation(self, cert_pem: String, ca_pem: String, key: KeyFrom) raises StoreError -> Stored:
        """Writes generation `n + 1`, marks it complete and points `current` at it. An error after the switch of `current`
        started may leave the generation published: the caller reads `current` to know."""
        ...

    def prune(self, used: UInt64) raises StoreError:
        """Removes the generations older than generation `used`, when `used` is still current; a confirmation for a
        generation that is no longer current removes nothing."""
        ...

    def renewal_asked(self) raises StoreError -> Bool:
        """Whether root asked for a renewal now (`PkiDir.ask_renewal`): `RENEW` is a regular file."""
        ...

    def clear_renewal(self) raises StoreError:
        """Removes the ask, when there is one: once a generation is stored, or a renewal refused."""
        ...


struct Fault(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A point in the writes of `PkiDir` where a `FaultGate` can make it fail, as a failed fsync or a crash would."""

    comptime PENDING_KEY_RENAMED: Int = 0
    """The pending key was renamed into place; its directory is not fsynced."""
    comptime PENDING_KEY_REUSED: Int = 1
    """A reused pending key is about to be fsynced."""
    comptime GENERATION_FILES: Int = 2
    """The files and key of a new generation are written; `COMPLETE` is not."""
    comptime CURRENT_RENAMED: Int = 3
    """`current` was renamed to the new generation; the root directory is not fsynced."""
    comptime PUBLISHED: Int = 4
    """`current` is durable; the pending key is not removed."""
    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def name(self) -> String:
        """The name Rust's Debug writes for the point: `PendingKeyRenamed`, `PendingKeyReused`, `GenerationFiles`,
        `CurrentRenamed` or `Published`."""
        if self.kind == Self.PENDING_KEY_RENAMED:
            return "PendingKeyRenamed"
        if self.kind == Self.PENDING_KEY_REUSED:
            return "PendingKeyReused"
        if self.kind == Self.GENERATION_FILES:
            return "GenerationFiles"
        if self.kind == Self.CURRENT_RENAMED:
            return "CurrentRenamed"
        return "Published"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct _GateState(Movable):
    var lock: SpinMutex
    var point: Fault
    var left: Int
    var seen: List[String]

    def __init__(out self, point: Fault, times: Int):
        self.lock = SpinMutex()
        self.point = point
        self.left = times
        self.seen = List[String]()


struct FaultGate(Copyable, Movable):
    """Answers `True` at the points where `PkiDir` is to fail, and records every crossing, in order. A handle: its copies
    share the crossings and the failures left. `record` lets the test add what else it saw (the coordinator's `Enroll`)."""

    var _state: ArcPointer[_GateState]

    def __init__(out self, point: Fault, times: Int):
        self._state = ArcPointer[_GateState](_GateState(point, times))

    @staticmethod
    def fail_at(point: Fault, times: Int) -> Self:
        """A gate that fails at `point` the first `times` times it is crossed. With 0 it fails nowhere and still records."""
        return Self(point, times)

    def crossed(self, fault: Fault) -> Bool:
        """Records the crossing of `fault` and answers whether it fails now."""
        self._state[].lock.lock()
        self._state[].seen.append(fault.name())
        var fail = fault == self._state[].point and self._state[].left > 0
        if fail:
            self._state[].left -= 1
        self._state[].lock.unlock()
        return fail

    def seen(self) -> List[String]:
        """Every crossing and every `record`ed text, in order."""
        self._state[].lock.lock()
        var out = self._state[].seen.copy()
        self._state[].lock.unlock()
        return out^

    def record(self, text: String):
        """Adds `text` to what was seen."""
        self._state[].lock.lock()
        self._state[].seen.append(text.copy())
        self._state[].lock.unlock()


@fieldwise_init
struct CurrentPaths(Copyable, Equatable, Movable):
    """The paths of the generation `current` points to, through the link: what the transport presents."""

    var cert: String
    var ca: String
    var key: String

    def __eq__(self, other: Self) -> Bool:
        return self.cert == other.cert and self.ca == other.ca and self.key == other.key

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def generation_name(number: UInt64) -> String:
    """The name of generation `number`: `gen-<n>`."""
    return "gen-" + String(number)


def generation_number(name: String) -> Optional[UInt64]:
    """The `n` of a directory named exactly `gen-<n>` (no sign, no leading zero, a number a u64 holds)."""
    if not name.startswith("gen-"):
        return Optional[UInt64]()
    var digits = name.as_bytes()
    var start = 4
    var count = len(digits) - start
    if count < 1 or count > 20:
        return Optional[UInt64]()
    if count > 1 and digits[start] == UInt8(ord("0")):
        return Optional[UInt64]()
    var value = UInt64(0)
    for i in range(start, len(digits)):
        var c = digits[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return Optional[UInt64]()
        var d = UInt64(c - UInt8(ord("0")))
        # value * 10 + d must fit a u64.
        if value > (UInt64.max - d) // 10:
            return Optional[UInt64]()
        value = value * 10 + d
    return Optional[UInt64](value)


def tmp_name(name: String) -> String:
    """The name of the temporary file a durable write of `name` goes through: `<name>.tmp`."""
    return name + ".tmp"
