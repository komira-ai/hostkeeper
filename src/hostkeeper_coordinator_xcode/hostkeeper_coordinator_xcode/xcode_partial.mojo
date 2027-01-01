# =============================================================================
# xcode_partial.mojo -- the partial uploads of the Xcode store, and the lock of each.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/xcode_partial.rs (docs/design/xcode-one-action.md, section 3), the child of the store:
# the bytes of an archive received so far, kept so that an upload that was cut off continues from its last byte. A partial upload
# of the archive `<sha256>` is three names in the store's directory, each made at mode 0600:
#
#   - `.partial-<sha256>`: the bytes received, appended and synced by each request that sends a part;
#   - `.partial-<sha256>.json`: what the first request said it was (`UploadRecord`: version, build, size and the operator who
#     started it). A request whose size, version or build differ does not continue it;
#   - `.partial-<sha256>.lock`: held by the one request writing it (`lock_upload`).
#
# The lock file is made exclusively, so of two writers (two requests of one coordinator, or two coordinators over one directory)
# one makes it and the other is refused: its text is written to a file of its own, `.partial-<sha256>.lock.<writer>`, made with
# `O_CREAT|O_EXCL`, which is then linked to the lock's name (`link(2)` fails when the name is taken, and the name never exists
# without its text). It holds its writer's name and the second, by the store's clock, of its last refresh (`refresh`, once for each
# second in which a block is written). A lock not refreshed for `LOCK_STALE` seconds, or whose text is not a lock's, is stale: the
# next writer removes it and makes its own. Of two writers that both found one stale only the one that moves that very text out of
# the lock's name takes it: a writer that finds the name holds a text it did not judge puts it back and is refused, so a lock made
# since is never removed. A writer whose lock was taken as stale finds so at its next refresh and stops; what it wrote before
# cannot be stored wrong, since the whole file's SHA-256 is checked before the archive is.
#
# The refresh writes the lock's text over the text already in the file, at offset 0, without truncating or appending: the file is
# opened for writing alone (`RealFs.write_at_start`, xcode_fs.mojo: komira `libc`'s `openat` with neither `TRUNCATE` nor `APPEND`,
# whose descriptor starts at 0) and written once, `WIDTH` digits under a name both of a fixed length, so the new text has the
# length of the old and a reader never reads a torn one. That is what the Rust's `write_all_at(.., 0)` does.
#
# An upload whose last write is older than `STALE_UPLOAD` is removed, with its record and its lock, by `lapse`: the sweep of the
# store's start and of the daily job `xcode-feed` (`sweep`, xcode_store.mojo). The same sweep removes `.upload-` files that old,
# which a request that is not a part leaves when the coordinator stops in the middle of it.
#
# Differences from the Rust:
#   * The Rust `impl XcodeStore` block of this child module is free functions over `XcodeStore[F]` (`upload`, `uploads`,
#     `begin_upload`, `append_upload`, `upload_file_of`, `remove_upload`, `is_writing`, `lock_upload`, `lapse`).
#   * `UploadLock` holds no reference to the store, so it ends with `release` (the Rust `Drop`: removes only a lock that is its
#     own, and ends the store's mark that the upload is being written) which every way out of an upload makes; `lock_upload` makes
#     it itself when it fails. `refresh` takes the store.
#   * The store's clock is a `UnixClock` (`XcodeStore.with_clock`); the tests move it, no test sleeps.
#   * Two requests of one coordinator do not run at once here (`mut self`); the race of two stores over one directory is what the
#     tests make between the two calls of one lock's making, with a fake of the file calls (testing_store.mojo's `FaultyFs`).
#
# Not here (step H11's): the route that calls these with a request's body.
# =============================================================================

from log import ArgStr, Field, info, warn

from hostkeeper_coordinator_store._json import ObjectWriter, parse_document, req_string, req_u64, struct_object
from hostkeeper_coordinator_store.ordered import key_less
from hostkeeper_coordinator_groups.text_bytes import is_utf8, text_of
from hostkeeper_coordinator_xcode.xcode_fs import FsEntry, FsError, StoreFile, StoreFs, join, write_whole
from hostkeeper_coordinator_xcode.xcode_store import (
    MAX_RECORD_BYTES,
    PARTIAL,
    StoreError,
    XcodeStore,
    bytes_of,
    remove_quietly,
    sweep,
)
from hostkeeper_release.grammar import is_sha256

comptime RECORD_END: StaticString = ".json"
"""The ending of a partial upload's record."""

comptime LOCK_END: StaticString = ".lock"
"""The ending of a partial upload's lock."""

comptime LOCK_STALE: UInt64 = 30
"""How many seconds a lock may go without a refresh before it is stale: three times the listener's `CLIENT_PATIENCE`, past which a
stalled body is already cut off."""

comptime WIDTH: Int = 20
"""The width of a number in a lock's text, so that a refresh is one write of the same length."""

comptime _NANOS: Int = 1_000_000_000


struct UploadRecord(Copyable, Equatable, Movable, Writable):
    """What `.partial-<sha256>.json` holds."""

    var version: String
    """The Xcode version the upload names."""
    var build: String
    """The build the upload names."""
    var size: UInt64
    """The archive's whole size in bytes."""
    var by: String
    """The operator token's name, or the user's, whose request started it."""

    def __init__(out self, version: String, build: String, size: UInt64, by: String):
        self.version = version.copy()
        self.build = build.copy()
        self.size = size
        self.by = by.copy()

    @staticmethod
    def from_bytes(bytes: List[UInt8]) raises FsError -> Self:
        """The record `bytes` hold, as serde reads the struct. Raises an `FsError` of kind `INVALID_DATA` that says why not."""
        if not is_utf8(bytes):
            raise FsError.invalid_data("invalid unicode code point")
        try:
            var value = parse_document(text_of(bytes))
            var obj = struct_object(value, "struct UploadRecord", "version build size by", True)
            return Self(
                req_string(obj, "version", True),
                req_string(obj, "build", True),
                req_u64(obj, "size", True),
                req_string(obj, "by", True),
            )
        except e:
            raise FsError.invalid_data(String(e))

    def to_bytes(self) -> List[UInt8]:
        """The record as `serde_json::json!` writes it: one line of JSON, the members in the order of their names."""
        var w = ObjectWriter(True)
        w.put_string("version", self.version)
        w.put_string("build", self.build)
        w.put_u64("size", self.size)
        w.put_string("by", self.by)
        return bytes_of(w^.build().serialize())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.build == other.build
            and self.size == other.size
            and self.by == other.by
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("UploadRecord(", self.version, " ", self.build, " ", self.size, " ", self.by, ")")


struct Upload(Copyable, Equatable, Movable, Writable):
    """A partial upload the store keeps."""

    var sha256: String
    """The SHA-256 the whole archive must have."""
    var record: UploadRecord
    """What the first request said."""
    var received: UInt64
    """The bytes received so far."""
    var last_write_unix: UInt64
    """The last write to it, in seconds since the epoch."""

    def __init__(out self, sha256: String, var record: UploadRecord, received: UInt64, last_write_unix: UInt64):
        self.sha256 = sha256.copy()
        self.record = record^
        self.received = received
        self.last_write_unix = last_write_unix

    def __eq__(self, other: Self) -> Bool:
        return (
            self.sha256 == other.sha256
            and self.record == other.record
            and self.received == other.received
            and self.last_write_unix == other.last_write_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Upload(", self.sha256, " ", self.record, " ", self.received, " ", self.last_write_unix, ")")


struct LockError(Copyable, Equatable, Movable, Writable):
    """Why a partial upload could not be locked or kept locked."""

    comptime HELD: UInt8 = 0
    """Another writer holds the lock, and it is not stale; or the lock this writer made is gone or is another's now."""
    comptime STORE: UInt8 = 1
    """A file of the store could not be read, written or removed: `store` says which."""
    var kind: UInt8
    """`HELD` or `STORE`."""
    var store: Optional[StoreError]
    """The failure of the disk, for `STORE`."""

    def __init__(out self, kind: UInt8, var store: Optional[StoreError]):
        self.kind = kind
        self.store = store^

    @staticmethod
    def held() -> Self:
        """Another writer holds it."""
        return Self(Self.HELD, Optional[StoreError]())

    @staticmethod
    def of_store(var failure: StoreError) -> Self:
        """The disk failed."""
        return Self(Self.STORE, Optional[StoreError](failure^))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.STORE:
            return self.store.value() == other.store.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.STORE:
            writer.write(self.store.value())
        else:
            writer.write("another writer holds the partial upload")


struct LockText(Copyable, Movable):
    """A lock's text read: the writer's name and the second of its last refresh."""

    var owner: String
    """The writer's name."""
    var written: UInt64
    """The second of the last refresh."""

    def __init__(out self, owner: String, written: UInt64):
        self.owner = owner.copy()
        self.written = written


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text.parse::<u64>()`: digits, with a `+` before them allowed, and no more than a `u64` holds."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return Optional[UInt64]()
    var value = UInt64(0)
    var max = UInt64(0xFFFFFFFFFFFFFFFF)
    while at < len(bytes):
        var b = Int(bytes[at])
        if b < ord("0") or b > ord("9"):
            return Optional[UInt64]()
        var digit = UInt64(b - ord("0"))
        if value > (max - digit) // 10:
            return Optional[UInt64]()
        value = value * 10 + digit
        at += 1
    return Optional[UInt64](value)


def parse_lock(text: List[UInt8]) -> Optional[LockText]:
    """`text` as a lock's: the writer's name and the second of its last refresh; none when it is not a lock's (not text, no
    space, no name, or a second that is no number)."""
    if not is_utf8(text):
        return Optional[LockText]()
    var line = text_of(text)
    var end = len(line.as_bytes())
    var bytes = line.as_bytes()
    while end > 0 and (
        bytes[end - 1] == UInt8(ord(" "))
        or bytes[end - 1] == UInt8(ord("\n"))
        or bytes[end - 1] == UInt8(ord("\r"))
        or bytes[end - 1] == UInt8(ord("\t"))
    ):
        end -= 1
    var trimmed = String(line[byte=:end])
    var space = trimmed.find(" ")
    if not space:
        return Optional[LockText]()
    var at = space.value()
    if at == 0:
        return Optional[LockText]()
    var written = _parse_u64(String(trimmed[byte = at + 1 :]))
    if not written:
        return Optional[LockText]()
    return Optional[LockText](LockText(String(trimmed[byte=:at]), written.value()))


def zero_padded(number: UInt64, width: Int) -> String:
    """`number` in decimal, padded on the left with zeros to `width` digits."""
    var digits = String(number)
    var out = String()
    for _ in range(width - len(digits.as_bytes())):
        out += "0"
    return out + digits


def lock_text(owner: String, now: UInt64) -> String:
    """The text of a lock of `owner` last refreshed at `now`."""
    return owner + " " + zero_padded(now, WIDTH) + "\n"


def _unix_of(mtime_ns: Int) -> UInt64:
    """`mtime_ns` in seconds since the epoch; 0 for a time before it."""
    if mtime_ns < 0:
        return 0
    return UInt64(mtime_ns // _NANOS)


def upload_path[F: StoreFs](store: XcodeStore[F], sha256: String) -> String:
    """The file of the partial upload `sha256`."""
    return join(store.dir, String(PARTIAL) + sha256)


def upload_record_path[F: StoreFs](store: XcodeStore[F], sha256: String) -> String:
    """The record of the partial upload `sha256`."""
    return join(store.dir, String(PARTIAL) + sha256 + RECORD_END)


def lock_path[F: StoreFs](store: XcodeStore[F], sha256: String) -> String:
    """The lock of the partial upload `sha256`."""
    return join(store.dir, String(PARTIAL) + sha256 + LOCK_END)


def upload_file_of[F: StoreFs](store: XcodeStore[F], sha256: String) -> String:
    """The path of the file of the partial upload `sha256`, to read it whole or to rename it into place (`XcodeStore.commit`)."""
    return upload_path(store, sha256)


def upload[F: StoreFs](mut store: XcodeStore[F], sha256: String) raises StoreError -> Optional[Upload]:
    """The partial upload of `sha256`: none when there is no record of one. A record without its file is an upload of no bytes.
    Raises `IO` when the record or the file could not be read, or is not a record."""
    if not is_sha256(sha256):
        return Optional[Upload]()
    var path = upload_record_path(store, sha256)
    var text: List[UInt8]
    try:
        text = store.fs.read_small(path, MAX_RECORD_BYTES)
    except e:
        if e.is_not_found():
            return Optional[Upload]()
        raise StoreError.io(path, e^)
    var record: UploadRecord
    try:
        record = UploadRecord.from_bytes(text)
    except e:
        raise StoreError.io(path, e^)
    var data = upload_path(store, sha256)
    var received = UInt64(0)
    var written = 0
    var has_file = True
    try:
        var meta = store.fs.stat(data)
        received = meta.size
        written = meta.mtime_ns
    except e:
        if not e.is_not_found():
            raise StoreError.io(data, e^)
        has_file = False
    if not has_file:
        try:
            written = store.fs.stat(path).mtime_ns
        except e:
            raise StoreError.io(data, e^)
    return Optional[Upload](Upload(sha256, record^, received, _unix_of(written)))


def uploads[F: StoreFs](mut store: XcodeStore[F]) raises StoreError -> List[Upload]:
    """Each partial upload, the one written longest ago first (a tie by SHA-256). A record that cannot be read is left out and
    logged. Raises `IO` when the directory could not be listed."""
    var entries: List[FsEntry]
    try:
        entries = store.fs.list_dir(store.dir)
    except e:
        raise StoreError.io(store.dir, e^)
    var found = List[Upload]()
    for i in range(len(entries)):
        var name = entries[i].name
        if not name.startswith(PARTIAL) or not name.endswith(RECORD_END):
            continue
        var head = PARTIAL.byte_length()
        var tail = len(name.as_bytes()) - RECORD_END.byte_length()
        var sha256 = String(name[byte=head:tail])
        if not is_sha256(sha256):
            continue
        try:
            var one = upload(store, sha256)
            if one:
                found.append(one.take())
        except e:
            warn["a partial Xcode upload's record could not be read", "hostkeeper_coordinator_xcode.xcode_partial"](
                Field("why", ArgStr(String(e)))
            )
    for i in range(1, len(found)):
        var at = i
        while at > 0 and _written_before(found[at], found[at - 1]):
            var held = found[at].copy()
            found[at] = found[at - 1].copy()
            found[at - 1] = held^
            at -= 1
    return found^


def _written_before(a: Upload, b: Upload) -> Bool:
    if a.last_write_unix != b.last_write_unix:
        return a.last_write_unix < b.last_write_unix
    return key_less(a.sha256, b.sha256)


def begin_upload[F: StoreFs](mut store: XcodeStore[F], sha256: String, record: UploadRecord) raises StoreError:
    """Starts the partial upload of `sha256`: its record written (an earlier file without a record is removed, so that it holds
    no bytes). The caller holds the upload's lock. Raises `IO`."""
    remove_quietly(store.fs, upload_path(store, sha256))
    var path = upload_record_path(store, sha256)
    try:
        write_whole(store.fs, path, record.to_bytes())
    except e:
        raise StoreError.io(path, FsError.other(String(e)))


def append_upload[F: StoreFs](mut store: XcodeStore[F], sha256: String) raises StoreError -> StoreFile:
    """The file of the partial upload `sha256`, opened to append (made, mode 0600, when it is not there). The caller holds the
    upload's lock. Raises `IO`."""
    var path = upload_path(store, sha256)
    try:
        return store.fs.open_append(path)
    except e:
        raise StoreError.io(path, e^)


def remove_upload[F: StoreFs](mut store: XcodeStore[F], sha256: String) raises StoreError:
    """Removes the partial upload `sha256`: its file and its record, not its lock. The caller holds the upload's lock. Raises
    `IO` when a file could not be removed."""
    var paths = List[String]()
    paths.append(upload_path(store, sha256))
    paths.append(upload_record_path(store, sha256))
    for i in range(len(paths)):
        try:
            store.fs.remove(paths[i])
        except e:
            if not e.is_not_found():
                raise StoreError.io(paths[i], e^)
    try:
        store.fs.sync_dir(store.dir)
    except e:
        raise StoreError.io(store.dir, e^)


def is_writing[F: StoreFs](store: XcodeStore[F], sha256: String) -> Bool:
    """Whether this store has a request writing the partial upload `sha256` now."""
    return store.writers.contains(sha256)


def lapse[F: StoreFs](mut store: XcodeStore[F], now: UInt64) raises StoreError -> List[String]:
    """Removes what the sweep removes (`sweep`) of the directory, as of `now`: each upload file and each partial upload last
    written more than its allowance before. Each removal is logged. The names removed. Raises `IO` when the directory could not
    be listed, or a file could not be examined or removed."""
    var entries: List[FsEntry]
    try:
        entries = store.fs.list_dir(store.dir)
    except e:
        raise StoreError.io(store.dir, e^)
    return sweep(store.fs, store.dir, entries, now)


struct UploadLock(Movable):
    """The lock of a partial upload, held by one request (`lock_upload`). It ends with `release`."""

    var sha256: String
    """The upload it locks."""
    var owner: String
    """The name this writer's lock holds: the store's token and the number of the lock."""
    var refreshed: Optional[UInt64]
    """The second of the last refresh; none before the first."""

    def __init__(out self, sha256: String, owner: String):
        self.sha256 = sha256.copy()
        self.owner = owner.copy()
        self.refreshed = Optional[UInt64]()

    def make[F: StoreFs](self, mut store: XcodeStore[F]) raises LockError:
        """Makes the lock file, or finds who has it: a lock that is fresh is `HELD`, one that is stale or not a lock's is removed
        and made again (`displace`). The text is written to a file of its own (made with `O_CREAT|O_EXCL`) that is then linked to
        the lock's name, which fails if the name is taken, so that no other writer ever reads a lock that is made and not yet
        written."""
        var path = lock_path(store, self.sha256)
        var temp = path + "." + self.owner
        var text = lock_text(self.owner, store.clock.now())
        try:
            var file = store.fs.create_new(temp)
            file.write_all(bytes_of(text))
            file.sync()
        except e:
            raise LockError.of_store(StoreError.io(temp, e^))
        try:
            self.link(store, temp, path)
        except e:
            remove_quietly(store.fs, temp)
            raise e^
        remove_quietly(store.fs, temp)

    def link[F: StoreFs](self, mut store: XcodeStore[F], temp: String, path: String) raises LockError:
        """Links the lock's text at `temp` to the lock's name `path`, taking over a stale lock there."""
        while True:
            var linked = False
            try:
                linked = store.fs.link_new(temp, path)
            except e:
                raise LockError.of_store(StoreError.io(path, e^))
            if linked:
                return
            var held = List[UInt8]()
            var gone = False
            try:
                held = store.fs.read_small(path, MAX_RECORD_BYTES)
            except e:
                if not e.is_not_found():
                    raise LockError.of_store(StoreError.io(path, e^))
                # Removed since: make it.
                gone = True
            if gone:
                continue
            var fresh = False
            var read = parse_lock(held)
            if read:
                var now = store.clock.now()
                var written = read.value().written
                var age = UInt64(0)
                if now > written:
                    age = now - written
                fresh = age < LOCK_STALE
            if fresh:
                raise LockError.held()
            self.displace(store, path, held)

    def displace[F: StoreFs](self, mut store: XcodeStore[F], path: String, held: List[UInt8]) raises LockError:
        """Removes the stale lock `path`, whose text `held` was read, and nothing else: the lock is moved out of its name and
        read again, and when it is not the text that was judged stale (a writer replaced it since) it is put back and this writer
        is `HELD`. A name taken meanwhile is another writer's lock, and the writer put back finds so at its next refresh."""
        var grave = path + "." + self.owner + ".stale"
        try:
            store.fs.rename(path, grave)
        except e:
            if e.is_not_found():
                # Removed since: make it.
                return
            raise LockError.of_store(StoreError.io(path, e^))
        var same = False
        try:
            same = store.fs.read_small(grave, MAX_RECORD_BYTES) == held
        except:
            pass
        if same:
            remove_quietly(store.fs, grave)
            info["a stale lock of a partial Xcode upload was taken over", "hostkeeper_coordinator_xcode.xcode_partial"](
                Field("sha256", ArgStr(self.sha256))
            )
            return
        try:
            _ = store.fs.link_new(grave, path)
        except:
            pass
        remove_quietly(store.fs, grave)
        raise LockError.held()

    def refresh[F: StoreFs](mut self, mut store: XcodeStore[F]) raises LockError:
        """Writes the second of now into the lock, once for each second: the writer is alive. It is `HELD` when the lock is gone
        or is another's now, which is what a writer that took it over as stale leaves."""
        var now = store.clock.now()
        if self.refreshed and self.refreshed.value() == now:
            return
        var path = lock_path(store, self.sha256)
        var held: List[UInt8]
        try:
            held = store.fs.read_small(path, MAX_RECORD_BYTES)
        except e:
            if e.is_not_found():
                raise LockError.held()
            raise LockError.of_store(StoreError.io(path, e^))
        var read = parse_lock(held)
        if not read or read.value().owner != self.owner:
            raise LockError.held()
        try:
            store.fs.write_at_start(path, bytes_of(lock_text(self.owner, now)))
        except e:
            raise LockError.of_store(StoreError.io(path, e^))
        self.refreshed = Optional[UInt64](now)

    def release[F: StoreFs](var self, mut store: XcodeStore[F]):
        """Ends the lock (the Rust `Drop`): removes the lock file only when it is this writer's own, and ends the store's mark that
        the upload is being written."""
        var path = lock_path(store, self.sha256)
        var ours = False
        try:
            var read = parse_lock(store.fs.read_small(path, MAX_RECORD_BYTES))
            ours = Bool(read) and read.value().owner == self.owner
        except:
            pass
        if ours:
            remove_quietly(store.fs, path)
        _ = store.writers.remove(self.sha256)


def lock_upload[F: StoreFs](mut store: XcodeStore[F], sha256: String) raises LockError -> UploadLock:
    """Takes the lock of the partial upload `sha256`. It ends with `UploadLock.release`. Raises `HELD` when another writer, of
    this store or of another over the same directory, holds it and has refreshed it within `LOCK_STALE` seconds; `STORE` when a
    file could not be read, written or removed."""
    if not store.writers.insert(sha256):
        raise LockError.held()
    var owner = store.token + "-" + zero_padded(store.next_upload, WIDTH)
    store.next_upload += 1
    var taken = UploadLock(sha256, owner)
    # On a failure `taken` is released, which removes only a lock that is its own.
    try:
        taken.make(store)
    except e:
        taken^.release(store)
        raise e^
    return taken^
