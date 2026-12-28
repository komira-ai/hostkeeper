# =============================================================================
# errors.mojo -- the errors every call of the store can fail with.
# =============================================================================
#
# The port of the error enums of crates/hostkeeper-coordinator/src that a store call fails with, each with the text of
# its `#[error("...")]` word for word, so `String(error)` is what Rust's `to_string()` is. Here: `IoError`
# (`std::io::Error`), `RegistryError` (registry.rs), `DesiredError` and `StoreError` (desired.rs), `OpsError` (ops.rs),
# `VerdictsError` (verdict_file.rs) and `JtiError` (jti_file.rs). The rest are in files of their own, for the size of
# a file: errors_accounts.mojo (`AccountsError`, `TokenNameError`), errors_layout.mojo (`LayoutError`) and
# errors_backend.mojo (`BackendError`, which holds all six, and `ops_of_backend`).
#
# Each Rust enum is a struct here: a `kind` (the `comptime` constant of the variant, `StoreError`'s `IO`) and every field
# any variant has; a variant sets its own fields and leaves the others empty. The constructors are static methods
# named after the variant (`StoreError.io(path, source)`). An error holding another error (`OpsError` over
# `StoreError`, `BackendError` over all six) holds it as a field, set by the variant that holds it (`Io(#[from]
# StoreError)` is `OpsError.io(store_error)`).
#
# Rust's `std::io::Error` is `IoError`: its kind (the name of `std::io::ErrorKind`) and the text it displays. A
# `PathBuf` is a `String`. A `{x:?}` of a string is `debug_str`.
#
# Every variant of every enum is ported, also those only the files backend (not ported) can make, `NotSynced` among
# them: an enum is one type, and the store of another step may hold any of its values.
# =============================================================================

from hostkeeper_coordinator_store._debug import debug_str

comptime MAX_COUNT: UInt32 = 10_000
"""`desired::MAX_COUNT`: the most any count of the desired state may be (`DesiredError.COUNT` says it)."""

comptime OPS_SCHEMA: UInt32 = 1
"""`ops::SCHEMA`: the schema of the ops file this build reads (`OpsError.NEWER` says it)."""


# =============================================================================
# std::io::Error.
# =============================================================================


struct IoError(Copyable, Equatable, Movable, Writable):
    """Rust's `std::io::Error`: the name of its `ErrorKind` and the text it displays (`io::Error::other(text)` displays
    `text`; an error of the operating system displays `No such file or directory (os error 2)`)."""

    comptime OTHER: StaticString = "Other"
    """`ErrorKind::Other`: `io::Error::other(text)`."""
    comptime ALREADY_EXISTS: StaticString = "AlreadyExists"
    """`ErrorKind::AlreadyExists`: what `record` of the spent ids answers for a token id that is spent."""
    comptime NOT_FOUND: StaticString = "NotFound"
    """`ErrorKind::NotFound`."""
    comptime PERMISSION_DENIED: StaticString = "PermissionDenied"
    """`ErrorKind::PermissionDenied`."""

    var kind: String
    """The name of the `ErrorKind`, as its `Debug` writes it."""
    var message: String
    """What `Display` writes."""

    def __init__(out self, var kind: String, var message: String):
        self.kind = kind^
        self.message = message^

    @staticmethod
    def other(message: String) -> Self:
        """`io::Error::other(message)`."""
        return Self(String(Self.OTHER), message.copy())

    @staticmethod
    def already_exists(message: String) -> Self:
        """`io::Error::new(io::ErrorKind::AlreadyExists, message)`."""
        return Self(String(Self.ALREADY_EXISTS), message.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


# =============================================================================
# RegistryError and DesiredError.
# =============================================================================


struct RegistryError(Copyable, Equatable, Movable, Writable):
    """Why a registry as read is refused (`registry::RegistryError`): `MALFORMED` (not an object of versions to digests)
    or `VERSION` (a key is not a version)."""

    comptime MALFORMED: UInt8 = 0
    comptime VERSION: UInt8 = 1

    var kind: UInt8
    var detail: String
    """For `MALFORMED` serde's text, for `VERSION` the key."""

    def __init__(out self, kind: UInt8, var detail: String):
        self.kind = kind
        self.detail = detail^

    @staticmethod
    def malformed(why: String) -> Self:
        """Not an object of versions to digests: `digests: <why>`."""
        return Self(Self.MALFORMED, why.copy())

    @staticmethod
    def version(key: String) -> Self:
        """A key is not a version: `digests: <key:?> is not a version`."""
        return Self(Self.VERSION, key.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MALFORMED:
            writer.write("digests: ", self.detail)
        else:
            writer.write("digests: ", debug_str(self.detail), " is not a version")


struct DesiredError(Copyable, Equatable, Movable, Writable):
    """Why a desired state is refused (`desired::DesiredError`)."""

    comptime MALFORMED: UInt8 = 0
    """Not JSON of the shape (a missing field, an unknown one, a version the rule refuses): `text` is why."""
    comptime COUNT: UInt8 = 1
    """A count is over `MAX_COUNT`."""
    comptime UNKNOWN_SERVICE: UInt8 = 2
    """The `service` is not one the coordinator manages."""
    comptime NO_LEGACY_SERVICE: UInt8 = 3
    """The file holds one desired state, the legacy service's, and no legacy service is set."""
    comptime REGISTRY: UInt8 = 4
    """The registry of digests of a service is refused: `registry` is why."""
    comptime INDEX_INVALID: UInt8 = 5
    """A release index that cannot be taken as the version's: `text` is why (a fixed reason text)."""
    comptime INDEX_DIGEST_MISMATCH: UInt8 = 6
    """The text of a release index does not have the SHA-256 the set named."""
    comptime GENERATION_CONFLICT: UInt8 = 7
    """The set names `if_generation` and it is not the service's generation now: `asked` and `now`."""
    comptime UNRECORDED: UInt8 = 8
    """The set names `if_generation` or a write id, and the store keeps neither."""

    var kind: UInt8
    var text: String
    var registry: RegistryError
    var asked: UInt64
    var now: UInt64

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.text = String()
        self.registry = RegistryError(RegistryError.MALFORMED, String())
        self.asked = 0
        self.now = 0

    @staticmethod
    def malformed(why: String) -> Self:
        """`the desired state is malformed: <why>`."""
        var e = Self(Self.MALFORMED)
        e.text = why.copy()
        return e^

    @staticmethod
    def count() -> Self:
        """`a count is over 10000`."""
        return Self(Self.COUNT)

    @staticmethod
    def unknown_service() -> Self:
        """`no such service`."""
        return Self(Self.UNKNOWN_SERVICE)

    @staticmethod
    def no_legacy_service() -> Self:
        """`the file holds one desired state and no legacy service is set`."""
        return Self(Self.NO_LEGACY_SERVICE)

    @staticmethod
    def of_registry(why: RegistryError) -> Self:
        """The registry's own text (`Registry(#[from] RegistryError)` is transparent)."""
        var e = Self(Self.REGISTRY)
        e.registry = why.copy()
        return e^

    @staticmethod
    def index_invalid(why: String) -> Self:
        """`index_invalid: <why>`."""
        var e = Self(Self.INDEX_INVALID)
        e.text = why.copy()
        return e^

    @staticmethod
    def index_digest_mismatch() -> Self:
        """`index_digest_mismatch: the release index does not have the digest named`."""
        return Self(Self.INDEX_DIGEST_MISMATCH)

    @staticmethod
    def generation_conflict(asked: UInt64, now: UInt64) -> Self:
        """`generation_conflict: the service's generation is <now>, not <asked>`."""
        var e = Self(Self.GENERATION_CONFLICT)
        e.asked = asked
        e.now = now
        return e^

    @staticmethod
    def unrecorded() -> Self:
        """`the desired-state store keeps no generation or write id`."""
        return Self(Self.UNRECORDED)

    def reason(self) -> Optional[String]:
        """The closed reason token of a refusal of the release index (`index_invalid`, `index_digest_mismatch`), none for
        every other error."""
        if self.kind == Self.INDEX_INVALID:
            return Optional[String](String("index_invalid"))
        if self.kind == Self.INDEX_DIGEST_MISMATCH:
            return Optional[String](String("index_digest_mismatch"))
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.registry == other.registry
            and self.asked == other.asked
            and self.now == other.now
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.MALFORMED:
            writer.write("the desired state is malformed: ", self.text)
        elif self.kind == Self.COUNT:
            writer.write("a count is over ", MAX_COUNT)
        elif self.kind == Self.UNKNOWN_SERVICE:
            writer.write("no such service")
        elif self.kind == Self.NO_LEGACY_SERVICE:
            writer.write("the file holds one desired state and no legacy service is set")
        elif self.kind == Self.REGISTRY:
            writer.write(self.registry)
        elif self.kind == Self.INDEX_INVALID:
            writer.write("index_invalid: ", self.text)
        elif self.kind == Self.INDEX_DIGEST_MISMATCH:
            writer.write("index_digest_mismatch: the release index does not have the digest named")
        elif self.kind == Self.GENERATION_CONFLICT:
            writer.write("generation_conflict: the service's generation is ", self.now, ", not ", self.asked)
        else:
            writer.write("the desired-state store keeps no generation or write id")


# =============================================================================
# StoreError.
# =============================================================================


struct StoreError(Copyable, Equatable, Movable, Writable):
    """Why the state could not be read or written (`desired::StoreError`)."""

    comptime IO: UInt8 = 0
    """A file or database operation failed: `<path>: <source>`."""
    comptime NOT_SYNCED: UInt8 = 1
    """The new file is in place, but the directory holding it could not be synced: `<path>: written, but the directory
    was not synced: <source>`."""
    comptime INVALID: UInt8 = 2
    """The file or the rows hold no desired state this build accepts: `<path>: <invalid>`."""

    var kind: UInt8
    var path: String
    var source: IoError
    var invalid: DesiredError

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.path = String()
        self.source = IoError(String(IoError.OTHER), String())
        self.invalid = DesiredError(DesiredError.MALFORMED)

    @staticmethod
    def io(path: String, source: IoError) -> Self:
        """An operation on `path` failed: `<path>: <source>`."""
        var e = Self(Self.IO)
        e.path = path.copy()
        e.source = source.copy()
        return e^

    @staticmethod
    def not_synced(path: String, source: IoError) -> Self:
        """The directory `path` could not be synced after the file was written."""
        var e = Self(Self.NOT_SYNCED)
        e.path = path.copy()
        e.source = source.copy()
        return e^

    @staticmethod
    def invalid_state(path: String, source: DesiredError) -> Self:
        """The state at `path` is refused for `source`: `<path>: <source>`."""
        var e = Self(Self.INVALID)
        e.path = path.copy()
        e.invalid = source.copy()
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.source == other.source
            and self.invalid == other.invalid
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.path, ": ", self.source)
        elif self.kind == Self.NOT_SYNCED:
            writer.write(self.path, ": written, but the directory was not synced: ", self.source)
        else:
            writer.write(self.path, ": ", self.invalid)


# =============================================================================
# OpsError.
# =============================================================================


struct OpsError(Copyable, Equatable, Movable, Writable):
    """Why the operations state could not be read or written (`ops::OpsError`)."""

    comptime IO: UInt8 = 0
    """A store operation failed: `store` is the error, written as it writes itself."""
    comptime INVALID: UInt8 = 1
    """The state is not one this build accepts: `<path>: <why>`."""
    comptime AUDIT_UNAVAILABLE: UInt8 = 2
    """The audit line of a change could not be appended, so the change is not made: `source` is why."""
    comptime DESIRED_CHANGED: UInt8 = 3
    """A change staged with the desired state was staged on a copy older than the rows its edit read."""
    comptime NEWER: UInt8 = 4
    """The state was written by a newer build: `found` is its schema."""

    var kind: UInt8
    var store: StoreError
    var path: String
    var why: String
    var source: IoError
    var found: UInt64

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.store = StoreError(StoreError.IO)
        self.path = String()
        self.why = String()
        self.source = IoError(String(IoError.OTHER), String())
        self.found = 0

    @staticmethod
    def io(store: StoreError) -> Self:
        """`Io(#[from] StoreError)`: transparent."""
        var e = Self(Self.IO)
        e.store = store.copy()
        return e^

    @staticmethod
    def invalid(path: String, why: String) -> Self:
        """`<path>: <why>`."""
        var e = Self(Self.INVALID)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    @staticmethod
    def audit_unavailable(source: IoError) -> Self:
        """`the audit file could not be appended to, so the change is not made: <source>`."""
        var e = Self(Self.AUDIT_UNAVAILABLE)
        e.source = source.copy()
        return e^

    @staticmethod
    def desired_changed() -> Self:
        """The desired state changed in the store after the change was staged on it."""
        return Self(Self.DESIRED_CHANGED)

    @staticmethod
    def newer(path: String, found: UInt64) -> Self:
        """`<path>: schema <found> is newer than the 1 this build reads; ...`."""
        var e = Self(Self.NEWER)
        e.path = path.copy()
        e.found = found
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store == other.store
            and self.path == other.path
            and self.why == other.why
            and self.source == other.source
            and self.found == other.found
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.store)
        elif self.kind == Self.INVALID:
            writer.write(self.path, ": ", self.why)
        elif self.kind == Self.AUDIT_UNAVAILABLE:
            writer.write("the audit file could not be appended to, so the change is not made: ", self.source)
        elif self.kind == Self.DESIRED_CHANGED:
            writer.write(
                "the desired state changed in the store after this change was staged on it: nothing changed, and the"
                " change is to be decided again on the state as stored"
            )
        else:
            writer.write(
                self.path,
                ": schema ",
                self.found,
                " is newer than the ",
                OPS_SCHEMA,
                " this build reads; starting would ignore what it holds (a halt, an exclusion), so move it aside to"
                " start without it",
            )


# =============================================================================
# VerdictsError.
# =============================================================================


struct VerdictsError(Copyable, Equatable, Movable, Writable):
    """Why the verdicts were refused, or not written (`verdict_file::VerdictsError`)."""

    comptime IO: UInt8 = 0
    """A store operation failed: `store`, transparent."""
    comptime INVALID: UInt8 = 1
    """A value this build cannot read: `<path>: <why>; the coordinator does not guess which verdicts it acknowledged, so
    fix or remove the file to start`."""

    var kind: UInt8
    var store: StoreError
    var path: String
    var why: String

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.store = StoreError(StoreError.IO)
        self.path = String()
        self.why = String()

    @staticmethod
    def io(store: StoreError) -> Self:
        """`Io(#[from] StoreError)`: transparent."""
        var e = Self(Self.IO)
        e.store = store.copy()
        return e^

    @staticmethod
    def invalid(path: String, why: String) -> Self:
        """A value of `path` this build cannot read, for `why`."""
        var e = Self(Self.INVALID)
        e.path = path.copy()
        e.why = why.copy()
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store == other.store
            and self.path == other.path
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.store)
        else:
            writer.write(
                self.path,
                ": ",
                self.why,
                "; the coordinator does not guess which verdicts it acknowledged, so fix or remove the file to start",
            )


# =============================================================================
# JtiError.
# =============================================================================


struct JtiError(Copyable, Equatable, Movable, Writable):
    """Why the file of spent ids was refused at start (`jti_file::JtiError`)."""

    comptime IO: UInt8 = 0
    """The file could not be read or rewritten: `<path>: <source>`."""
    comptime MALFORMED: UInt8 = 1
    """A line is not an id and a whole number: `line` counts from 1."""

    var kind: UInt8
    var path: String
    var source: IoError
    var line: UInt64

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.path = String()
        self.source = IoError(String(IoError.OTHER), String())
        self.line = 0

    @staticmethod
    def io(path: String, source: IoError) -> Self:
        """`<path>: <source>`."""
        var e = Self(Self.IO)
        e.path = path.copy()
        e.source = source.copy()
        return e^

    @staticmethod
    def malformed(path: String, line: UInt64) -> Self:
        """`<path>: line <line> is not `<jti> <until>`; ...`."""
        var e = Self(Self.MALFORMED)
        e.path = path.copy()
        e.line = line
        return e^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.source == other.source
            and self.line == other.line
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.path, ": ", self.source)
        else:
            writer.write(
                self.path,
                ": line ",
                self.line,
                " is not `<jti> <until>`; the coordinator does not guess which tokens were spent, so fix or remove the"
                " line to start",
            )
