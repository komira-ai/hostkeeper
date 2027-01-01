# =============================================================================
# xcode_store.mojo -- the coordinator's private Xcode store: the directory of `--xcode-dir`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/xcode_store.rs (docs/design/maintenance-updates.md, sections 2.0 and 2.2). Each archive
# an operator pushes is kept exactly as Apple ships it, named by its SHA-256, and read only by the hosts of a group whose
# `xcode_keep` is at least 1. The directory holds, for each archive, `<sha256>.xip` (the bytes) and `<sha256>.json` (its `Record`:
# version, build, size, who uploaded it and when). An upload is written to `.upload-<sha256>-<token>-<n>` beside them (a name no
# listing reads; `<token>` is random bytes drawn when the store is opened, so two coordinators over one directory never make one
# name) and becomes an archive only once its SHA-256 is its name: the record is written first and the archive renamed into place
# after it, so a release is held (`archives`) only while both files exist. Every file is created at mode 0600; the directory is the
# operator's to make, and the store refuses to start without it. Opening the store removes the upload files whose last write is
# older than `STALE_UPLOAD` (`sweep`); a newer one may be another coordinator's upload in progress and stays.
#
# The store keeps the newest releases, as many as the largest `xcode_keep` of any group (at least one), plus each release a host
# reports installed, and removes the rest (`kept`). A version names one build on our hosts: a second build under a version the
# store holds is refused, and the refusal stands as the alert `xcode_version_taken` (`note_taken`, `taken`) until the held archive
# of that version is removed. That note is the coordinator's memory: a restart forgets it.
#
# Differences from the Rust:
#   * The store is generic over the file calls it makes (`StoreFs`, xcode_fs.mojo); `XcodeStore[RealFs]` is the one a program
#     opens, a test opens one over a fake that injects a failure or a race.
#   * The Rust store is shared by the requests of a multi-threaded server and guards its sets with mutexes; the port runs no two
#     calls at once (`mut self`). `reserve` and `changing` are pairs with `release` and `done_changing` that every early return
#     makes (the Rust guards end with the scope); `changing` answers False where the Rust would wait, since nothing here runs two
#     changes at a time.
#   * The Rust `impl XcodeHeld for XcodeStore` is `held_releases` (the trait is xcode_known.mojo's): `held` with its failure as a
#     `KnownError`.
#   * A record that is not JSON is refused with komira's text, not serde_json's, and a file that is not UTF-8 with `invalid unicode
#     code point`; the time of the store's start is seconds (`now`), the clock of its locks a `UnixClock`.
#   * `log` lines are not read by the tests (the logger has no capture here): what they say is in the returned names and errors.
#   * `sweep` is here and not in xcode_partial.mojo (the Rust's child module) because `open` calls it and the partial uploads'
#     calls need the store: xcode_partial.mojo's `lapse` calls it too.
#
# Not here (step H14's): the flag `--xcode-dir` that opens the store where a directory is given.
# =============================================================================

from crypto import Sha256, hex_lower, hex_lower_array_32, system_entropy
from log import ArgStr, Field, info, warn

from hostkeeper_coordinator_groups.text_bytes import is_utf8, text_of
from hostkeeper_coordinator_store._json import ObjectWriter, parse_document, req_string, req_u64, struct_object
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet, key_less
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_xcode.xcode_fs import FsEntry, FsError, StoreFile, StoreFs, join, write_whole
from hostkeeper_coordinator_xcode.xcode_known import KnownError, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeVersion
from hostkeeper_release.grammar import is_sha256

comptime PREFIX: StaticString = "/v1/xcode/"
"""The path under which the store's routes are: `PUT /v1/xcode/<sha256>` on the private listener and `GET /v1/xcode/<sha256>` on
the heartbeat listener."""

comptime DEFAULT_MAX_BYTES: UInt64 = 20 * 1024 * 1024 * 1024
"""The most bytes of one archive the store takes by default: 20 GiB."""

comptime ARCHIVE: StaticString = ".xip"
"""The ending of an archive's file."""

comptime RECORD: StaticString = ".json"
"""The ending of an archive's record."""

comptime UPLOAD: StaticString = ".upload-"
"""The start of the name of an upload in progress."""

comptime PARTIAL: StaticString = ".partial-"
"""The start of the names of a partial upload's files (xcode_partial.mojo)."""

comptime STALE_UPLOAD: UInt64 = 24 * 60 * 60
"""How many seconds old an upload file's last write must be for the `open` of `XcodeStore` and the daily sweep (`lapse`) to remove it, and a
partial upload's: far longer than any upload, so that a coordinator that starts never removes the upload another coordinator of the
same directory has in progress."""

comptime TOKEN_BYTES: Int = 8
"""The bytes of random the token of a store's upload names is made of."""

comptime MAX_RECORD_BYTES: Int = 4096
"""The most bytes of a record read: a record is about 200 bytes."""

comptime _NANOS: Int = 1_000_000_000


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def hex(bytes: List[UInt8]) -> String:
    """`bytes` as lowercase hex."""
    return hex_lower(Span(bytes))


struct Record(Copyable, Equatable, Movable, Writable):
    """What the store keeps of an archive beside its bytes: `<sha256>.json`."""

    var version: String
    """The Xcode version (`27.2`)."""
    var build: String
    """Apple's build (`27B52`)."""
    var size: UInt64
    """The archive's size in bytes."""
    var by: String
    """The operator token's name, or the user's, that uploaded it."""
    var at_unix: UInt64
    """When it was stored, in seconds since the epoch."""

    def __init__(out self, version: String, build: String, size: UInt64, by: String, at_unix: UInt64):
        self.version = version.copy()
        self.build = build.copy()
        self.size = size
        self.by = by.copy()
        self.at_unix = at_unix

    @staticmethod
    def from_bytes(bytes: List[UInt8]) raises FsError -> Self:
        """The record `bytes` hold, as serde reads the struct (a member it does not know is skipped). Raises an `FsError` of kind
        `INVALID_DATA` that says why not."""
        if not is_utf8(bytes):
            raise FsError.invalid_data("invalid unicode code point")
        try:
            var value = parse_document(text_of(bytes))
            var obj = struct_object(value, "struct Record", "version build size by at_unix", True)
            return Self(
                req_string(obj, "version", True),
                req_string(obj, "build", True),
                req_u64(obj, "size", True),
                req_string(obj, "by", True),
                req_u64(obj, "at_unix", True),
            )
        except e:
            raise FsError.invalid_data(String(e))

    def to_bytes(self) -> List[UInt8]:
        """The record as serde writes the struct: one line of JSON, the members in the order of the fields."""
        var w = ObjectWriter(False)
        w.put_string("version", self.version)
        w.put_string("build", self.build)
        w.put_u64("size", self.size)
        w.put_string("by", self.by)
        w.put_u64("at_unix", self.at_unix)
        return bytes_of(w^.build().serialize())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.build == other.build
            and self.size == other.size
            and self.by == other.by
            and self.at_unix == other.at_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Record(", self.version, " ", self.build, " ", self.size, " ", self.by, " ", self.at_unix, ")")


struct Archive(Copyable, Equatable, Movable, Writable):
    """An archive the store holds."""

    var sha256: String
    """Its SHA-256, as 64 lowercase hex characters: its name."""
    var id: XcodeId
    """The release it is."""
    var size: UInt64
    """Its size in bytes."""
    var by: String
    """Who uploaded it."""
    var at_unix: UInt64
    """When it was stored, in seconds since the epoch."""

    def __init__(out self, sha256: String, var id: XcodeId, size: UInt64, by: String, at_unix: UInt64):
        self.sha256 = sha256.copy()
        self.id = id^
        self.size = size
        self.by = by.copy()
        self.at_unix = at_unix

    def __eq__(self, other: Self) -> Bool:
        return (
            self.sha256 == other.sha256
            and self.id == other.id
            and self.size == other.size
            and self.by == other.by
            and self.at_unix == other.at_unix
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Archive(", self.sha256, " ", self.id, " ", self.size, " ", self.by, " ", self.at_unix, ")")


struct Taken(Copyable, Equatable, Movable, Writable):
    """A second build refused under a version the store holds: what the alert `xcode_version_taken` says."""

    var version: String
    """The version."""
    var held_build: String
    """The build the store holds of it."""
    var refused_build: String
    """The build that was refused."""

    def __init__(out self, version: String, held_build: String, refused_build: String):
        self.version = version.copy()
        self.held_build = held_build.copy()
        self.refused_build = refused_build.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.held_build == other.held_build
            and self.refused_build == other.refused_build
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Taken(", self.version, " ", self.held_build, " ", self.refused_build, ")")


struct StoreError(Copyable, Equatable, Movable, Writable):
    """Why the store could not be opened, read or written."""

    comptime NOT_A_DIRECTORY: UInt8 = 0
    """`--xcode-dir` is not a directory the coordinator can read."""
    comptime IO: UInt8 = 1
    """A file of the store could not be read, written or removed."""
    var kind: UInt8
    """`NOT_A_DIRECTORY` or `IO`."""
    var path: String
    """The directory or the file."""
    var source: FsError
    """What the system said."""

    def __init__(out self, kind: UInt8, path: String, var source: FsError):
        self.kind = kind
        self.path = path.copy()
        self.source = source^

    @staticmethod
    def io(path: String, var source: FsError) -> Self:
        """`source` at `path`."""
        return Self(Self.IO, path, source^)

    @staticmethod
    def not_a_directory(path: String, var source: FsError) -> Self:
        """`path` is not a directory that can be read, as `source` says."""
        return Self(Self.NOT_A_DIRECTORY, path, source^)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.path == other.path and self.source == other.source

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_DIRECTORY:
            writer.write(self.path, ": not a directory the coordinator can read: ", self.source)
        else:
            writer.write(self.path, ": ", self.source)


struct Held(Copyable, Equatable, Movable, Writable):
    """What an upload is refused for before its body is read, by what the store holds."""

    comptime FREE: UInt8 = 0
    """The store holds neither the release nor its version: the upload may go on."""
    comptime ALREADY: UInt8 = 1
    """The store holds the release, or an archive of these bytes."""
    comptime VERSION_TAKEN: UInt8 = 2
    """The store holds another build of the version: `build` is the build it holds."""
    var kind: UInt8
    """`FREE`, `ALREADY` or `VERSION_TAKEN`."""
    var build: String
    """The build the store holds, for `VERSION_TAKEN`; empty otherwise."""

    def __init__(out self, kind: UInt8, build: String):
        self.kind = kind
        self.build = build.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.build == other.build

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Held(", self.kind, " ", self.build, ")")


struct UploadFile(Movable):
    """A new file for an upload: its path and the file."""

    var path: String
    """Where it is."""
    var file: StoreFile
    """It, open for writing."""

    def __init__(out self, path: String, var file: StoreFile):
        self.path = path.copy()
        self.file = file^


struct Kept(Copyable, Movable):
    """What `kept` decides: the archives that stay and the ones that go, each newest first."""

    var stays: List[Archive]
    """The archives the store keeps."""
    var goes: List[Archive]
    """The archives the store removes."""

    def __init__(out self, var stays: List[Archive], var goes: List[Archive]):
        self.stays = stays^
        self.goes = goes^


def _newer_first(a: Archive, b: Archive) -> Bool:
    """Whether `a` is listed before `b`: the newer release first, two archives of one release by digest."""
    var order = b.id.compare(a.id)
    if order != 0:
        return order < 0
    return key_less(a.sha256, b.sha256)


def sorted_archives(var archives: List[Archive]) -> List[Archive]:
    """`archives` newest release first, two archives of one release by digest."""
    for i in range(1, len(archives)):
        var at = i
        while at > 0 and _newer_first(archives[at], archives[at - 1]):
            var held = archives[at].copy()
            archives[at] = archives[at - 1].copy()
            archives[at - 1] = held^
            at -= 1
    return archives^


def kept(archives: List[Archive], keep: UInt32, installed: List[XcodeId]) -> Kept:
    """Of `archives`, those the store keeps and those it removes: the `keep` newest releases (at least one), and each one of
    `installed`. Both lists are newest first. A release just pushed always stays only because an upload that this would remove at
    once (an older release than the kept ones, that no host has installed) is refused before its body is read."""
    var newest_first = sorted_archives(archives.copy())
    var limit = Int(keep)
    if limit < 1:
        limit = 1
    var stays = List[Archive]()
    var goes = List[Archive]()
    for rank in range(len(newest_first)):
        var stays_here = rank < limit
        for i in range(len(installed)):
            if installed[i] == newest_first[rank].id:
                stays_here = True
        if stays_here:
            stays.append(newest_first[rank].copy())
        else:
            goes.append(newest_first[rank].copy())
    return Kept(stays^, goes^)


def remove_quietly[F: StoreFs](mut fs: F, path: String):
    """Removes the file at `path`, if it is there; a failure is logged."""
    try:
        fs.remove(path)
    except e:
        if not e.is_not_found():
            warn["a file of the Xcode store could not be removed", "hostkeeper_coordinator_xcode.xcode_store"](
                Field("why", ArgStr(String(e))), Field("path", ArgStr(path))
            )


struct Digesting(Movable):
    """The SHA-256 of bytes fed in order, and how many there were."""

    var _digest: Sha256
    var _bytes: UInt64

    def __init__(out self):
        self._digest = Sha256()
        self._bytes = 0

    def feed(mut self, chunk: List[UInt8]):
        """Feeds `chunk`."""
        self._digest.update(Span(chunk))
        self._bytes += UInt64(len(chunk))

    def bytes(self) -> UInt64:
        """How many bytes were fed."""
        return self._bytes

    def finish(var self) -> String:
        """The SHA-256 of what was fed, as lowercase hex."""
        var out = Array[UInt8, 32](fill=0)
        self._digest.finalize_into(out)
        return hex_lower_array_32(out)


def _is_swept(name: String) -> Bool:
    return name.startswith(UPLOAD) or name.startswith(PARTIAL)


def _group_key(name: String) -> String:
    """The key the names of one partial upload share: its first `.partial-<sha256>` characters; a name that is none of those is
    its own key."""
    var head_len = PARTIAL.byte_length() + 64
    if name.startswith(PARTIAL) and len(name.as_bytes()) >= head_len:
        var head = String(name[byte=:head_len])
        if is_sha256(String(head[byte = PARTIAL.byte_length() :])):
            return head^
    return name.copy()


def sweep[F: StoreFs](mut fs: F, dir: String, entries: List[FsEntry], now: UInt64) raises StoreError -> List[String]:
    """Removes from the directory `dir`, whose names are `entries`, the upload files (`.upload-`) and the partial uploads
    (`.partial-`) last written more than `STALE_UPLOAD` seconds before `now`. The names of one partial upload (its file, its
    record, its lock) go together, by the last write of its file; a name of one that has no file goes by its own. Each removal is
    logged. The names removed, in name order. An error names the file that could not be removed."""
    var keys = List[String]()
    var names = List[String]()
    var written = List[Int]()
    for i in range(len(entries)):
        var name = entries[i].name
        if not _is_swept(name):
            continue
        var key = _group_key(name)
        # In order of (key, name): the order the Rust's nested maps are read in.
        var at = len(keys)
        while at > 0 and (
            key_less(key, keys[at - 1]) or (key == keys[at - 1] and key_less(name, names[at - 1]))
        ):
            at -= 1
        keys.insert(at, key^)
        names.insert(at, name^)
        written.insert(at, entries[i].mtime_ns)
    var now_ns = Int(now) * _NANOS
    var limit_ns = Int(STALE_UPLOAD) * _NANOS
    var removed = List[String]()
    for i in range(len(names)):
        var basis = written[i]
        for k in range(len(names)):
            if keys[k] == keys[i] and names[k] == keys[i]:
                basis = written[k]
        if now_ns >= basis and now_ns - basis > limit_ns:
            var path = join(dir, names[i])
            try:
                fs.remove(path)
            except e:
                raise StoreError.io(path, e^)
            info["a lapsed file of the Xcode store was removed", "hostkeeper_coordinator_xcode.xcode_store"](
                Field("name", ArgStr(names[i]))
            )
            removed.append(names[i].copy())
    return removed^


struct XcodeStore[F: StoreFs](Movable, XcodeHeld):
    """The store in the directory of `--xcode-dir`."""

    var fs: Self.F
    """The file calls it makes."""
    var dir: String
    """The directory."""
    var max_bytes: UInt64
    """The most bytes an archive may have (`--xcode-max-bytes`)."""
    var changing_held: Bool
    """Whether a check of what the store holds and the change after it is under way: an upload's commit, a removal."""
    var uploading: OrderedSet
    """The versions an upload of is in progress."""
    var taken_notes: OrderedMap[Taken]
    """The refusals of a second build, by version."""
    var token: String
    """The random token of this store's upload names, as hex."""
    var writers: OrderedSet
    """The SHA-256s of the partial uploads a request of this store is writing now."""
    var clock: UnixClock
    """Seconds since the epoch, which the lock of a partial upload is stamped and judged by."""
    var next_upload: UInt64
    """The number of the next upload's file."""

    def __init__(out self, var fs: Self.F, dir: String, max_bytes: UInt64, var token: String, var clock: UnixClock):
        self.fs = fs^
        self.dir = dir.copy()
        self.max_bytes = max_bytes
        self.changing_held = False
        self.uploading = OrderedSet()
        self.taken_notes = OrderedMap[Taken]()
        self.token = token^
        self.writers = OrderedSet()
        self.clock = clock^
        self.next_upload = 0

    @staticmethod
    def open(var fs: Self.F, dir: String, max_bytes: UInt64, now: UInt64) raises StoreError -> Self:
        """The store in `dir`, taking archives of at most `max_bytes`, over the wall clock. An upload file a stopped coordinator
        left half written (one last written more than `STALE_UPLOAD` seconds before `now`) is removed; a newer one is left, as it
        may be another coordinator's upload in progress. Raises `NOT_A_DIRECTORY` when `dir` is not a directory that can be read,
        `IO` when a left upload could not be examined or removed or no random bytes could be had for the token of the upload
        names."""
        var bytes = List[UInt8](length=TOKEN_BYTES, fill=UInt8(0))
        var drawn = Optional[List[UInt8]]()
        try:
            system_entropy(Span(bytes))
            drawn = Optional[List[UInt8]](bytes^)
        except:
            pass
        return Self.open_with(fs^, dir, max_bytes, now, UnixClock.system(), drawn^)

    @staticmethod
    def open_with(
        var fs: Self.F,
        dir: String,
        max_bytes: UInt64,
        now: UInt64,
        var clock: UnixClock,
        var random: Optional[List[UInt8]],
    ) raises StoreError -> Self:
        """`open`, over `clock`, with the token of the upload names made of `random` (none: no random bytes could be had)."""
        var entries: List[FsEntry]
        try:
            entries = fs.list_dir(dir)
        except e:
            raise StoreError.not_a_directory(dir, e^)
        _ = sweep(fs, dir, entries, now)
        if not random:
            raise StoreError.io(dir, FsError.other("no random bytes for the names of uploads"))
        return Self(fs^, dir, max_bytes, hex(random.value()), clock^)

    def with_clock(var self, var clock: UnixClock) -> Self:
        """The same store with `clock` as the clock of its locks."""
        self.clock = clock^
        return self^

    def archive_path(self, sha256: String) -> String:
        """The file of the archive `sha256`."""
        return join(self.dir, sha256 + ARCHIVE)

    def record_path(self, sha256: String) -> String:
        """The record of the archive `sha256`."""
        return join(self.dir, sha256 + RECORD)

    def archives(mut self) raises StoreError -> List[Archive]:
        """Each archive the store holds, newest release first. A record that cannot be read, or whose archive is missing, is left
        out and logged. Raises `IO` when the directory could not be listed."""
        var entries: List[FsEntry]
        try:
            entries = self.fs.list_dir(self.dir)
        except e:
            raise StoreError.io(self.dir, e^)
        var found = List[Archive]()
        for i in range(len(entries)):
            var name = entries[i].name
            if not name.endswith(RECORD):
                continue
            var sha256 = String(name[byte = : len(name.as_bytes()) - RECORD.byte_length()])
            if not is_sha256(sha256):
                continue
            try:
                var one = self.archive(sha256)
                if one:
                    found.append(one.take())
            except e:
                warn["an Xcode archive's record could not be read", "hostkeeper_coordinator_xcode.xcode_store"](
                    Field("why", ArgStr(String(e)))
                )
        return sorted_archives(found^)

    def archive(mut self, sha256: String) raises StoreError -> Optional[Archive]:
        """The archive `sha256`: none when the store does not hold it (no record, or no archive beside its record). Raises `IO`
        when its record could not be read or is not a record."""
        if not is_sha256(sha256):
            return Optional[Archive]()
        var path = self.record_path(sha256)
        var text: List[UInt8]
        try:
            text = self.fs.read_small(path, MAX_RECORD_BYTES)
        except e:
            if e.is_not_found():
                return Optional[Archive]()
            raise StoreError.io(path, e^)
        var record: Record
        try:
            record = Record.from_bytes(text)
        except e:
            raise StoreError.io(path, e^)
        var version: XcodeVersion
        try:
            version = XcodeVersion.parse(record.version)
        except e:
            raise StoreError.io(path, FsError.invalid_data(String(e)))
        var archive = self.archive_path(sha256)
        var there = False
        try:
            _ = self.fs.stat(archive)
            there = True
        except e:
            if not e.is_not_found():
                raise StoreError.io(archive, e^)
        if not there:
            return Optional[Archive]()
        return Optional[Archive](Archive(sha256, XcodeId(version^, record.build), record.size, record.by, record.at_unix))

    def holds(mut self, id: XcodeId, sha256: String) raises StoreError -> Held:
        """What the store holds of `id` and of the archive `sha256`. Raises `IO` when the store could not be read."""
        var archives = self.archives()
        for i in range(len(archives)):
            if archives[i].id == id or archives[i].sha256 == sha256:
                return Held(Held.ALREADY, String())
        for i in range(len(archives)):
            if archives[i].id.version.as_str() == id.version.as_str():
                return Held(Held.VERSION_TAKEN, archives[i].id.build)
        return Held(Held.FREE, String())

    def held(mut self) raises StoreError -> List[XcodeId]:
        """The release of each archive the store holds, newest first. Raises `IO` when the store could not be read."""
        var archives = self.archives()
        var ids = List[XcodeId]()
        for i in range(len(archives)):
            ids.append(archives[i].id.copy())
        return ids^

    def held_releases(mut self) raises KnownError -> List[XcodeId]:
        """`held`, as the `XcodeHeld` of the coordinator asks it: the releases of the archives the store holds, newest first.
        Raises `KnownError` (the store's own text) when the store could not be read."""
        try:
            return self.held()
        except e:
            raise KnownError(String(e))

    def note_taken(mut self, version: String, held_build: String, refused_build: String):
        """Notes that `refused_build` of `version` was refused because the store holds `held_build`."""
        _ = self.taken_notes.insert(version, Taken(version, held_build, refused_build))

    def taken(self) -> List[Taken]:
        """The refusals of a second build that stand: one per version, in version order (the bytes of the versions' texts)."""
        var out = List[Taken]()
        for i in range(len(self.taken_notes)):
            out.append(self.taken_notes.value_at(i))
        return out^

    def reserve(mut self, version: String) -> Bool:
        """Marks an upload of `version` in progress: False when one already is. The mark ends with `release`, which the caller
        makes on every way out of the upload."""
        return self.uploading.insert(version)

    def release(mut self, version: String):
        """Ends the mark `reserve` made."""
        _ = self.uploading.remove(version)

    def upload_file(mut self, sha256: String) raises StoreError -> UploadFile:
        """A new file for an upload of `sha256`, created at mode 0600: its path and the file. Raises `IO` when it could not be
        created."""
        var n = self.next_upload
        self.next_upload += 1
        var path = join(self.dir, String(UPLOAD) + sha256 + "-" + self.token + "-" + String(n))
        try:
            return UploadFile(path, self.fs.create_new(path))
        except e:
            raise StoreError.io(path, e^)

    def changing(mut self) -> Bool:
        """Takes the change lock: the check of what the store holds and the change after it run under it. False when it is
        taken. Ends with `done_changing`."""
        if self.changing_held:
            return False
        self.changing_held = True
        return True

    def done_changing(mut self):
        """Ends the change lock `changing` took."""
        self.changing_held = False

    def commit(mut self, upload: String, archive: Archive) raises StoreError:
        """Makes the upload at `upload` (whose SHA-256 has been checked to be `archive.sha256`) the archive: its record written,
        then its file renamed into place and the directory synced. The caller holds `changing`. On failure nothing of it is kept.
        Raises `IO`."""
        var record = Record(
            archive.id.version.as_str(), archive.id.build, archive.size, archive.by, archive.at_unix
        )
        var record_path = self.record_path(archive.sha256)
        var failure = Optional[StoreError]()
        try:
            write_whole(self.fs, record_path, record.to_bytes())
        except e:
            failure = Optional[StoreError](StoreError.io(record_path, FsError.other(String(e))))
        if not failure:
            var path = self.archive_path(archive.sha256)
            try:
                self.fs.rename(upload, path)
            except e:
                failure = Optional[StoreError](StoreError.io(path, e^))
        if not failure:
            try:
                self.fs.sync_dir(self.dir)
            except e:
                failure = Optional[StoreError](StoreError.io(self.dir, e^))
        if failure:
            remove_quietly(self.fs, record_path)
            remove_quietly(self.fs, record_path + ".new")
            remove_quietly(self.fs, self.archive_path(archive.sha256))
            raise failure.take()

    def remove(mut self, archive: Archive) raises StoreError:
        """Removes the archive `archive`: its file, then its record; the refusal of a second build of its version no longer
        stands. The caller holds `changing`. Raises `IO` when a file could not be removed."""
        var paths = List[String]()
        paths.append(self.archive_path(archive.sha256))
        paths.append(self.record_path(archive.sha256))
        for i in range(len(paths)):
            try:
                self.fs.remove(paths[i])
            except e:
                if not e.is_not_found():
                    raise StoreError.io(paths[i], e^)
        _ = self.taken_notes.remove(archive.id.version.as_str())
        try:
            self.fs.sync_dir(self.dir)
        except e:
            raise StoreError.io(self.dir, e^)
