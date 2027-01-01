# =============================================================================
# xcode_put_range.mojo -- the upload that resumes: the query of what the store holds, and a part of an upload.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/xcode_put_range.rs (docs/design/xcode-one-action.md, section 3): `GET /v1/xcode/<sha256>/upload`
# says how much of an archive the store holds, and `PUT /v1/xcode/<sha256>?version=..&build=..` with `Content-Range: bytes
# <first>-<last>/<size>` sends one part of it. A `PUT` without `Content-Range` is not this module's: it is the one request of
# xcode_put.mojo.
#
# **The query.** The operator's bearer, a request with no client certificate, and a path of a SHA-256 and `/upload` (the checks of the
# `PUT`, in the same order: 403 `forbidden`, 401 `unauthorized`, 400 `bad_request`) are answered 200 with
# `{"received":<bytes>,"size":<bytes>,"state":"held"|"partial"|"none"}`. `held`: the store holds an archive of these bytes. `partial`:
# it keeps a partial upload of them (`received` the bytes held, `size` the size the upload was started with). `none`: neither (both
# 0). A store that cannot be read is 500 `store_failed`.
#
# **The part.** Every check of the `PUT` runs first, with these differences: the `Content-Range` is read with the path and the query
# (anything but `bytes <first>-<last>/<size>` with decimal numbers, `first <= last < size`, once, is 400 `bad_request`); `<size>` is
# the size `too_large` judges; `Content-Length` must be `<last> - <first> + 1`. Then, under the lock of the partial upload (another
# writer's is 409 `partial_locked`, and so is a second request of this coordinator for the same SHA-256 while the first runs):
#
# 1. a partial upload of another size, version or build than the request's is 409 `partial_differs`;
# 2. `<first>` must be the bytes the partial upload holds (0 when there is none), else 409 `offset_mismatch` with the bytes held; a
#    partial upload is made only when this holds;
# 3. the body is appended and synced, the lock refreshed with each block. A body that ends short, fails, or has more bytes than the
#    range is 400 `bad_request`, and the bytes it did write stay, synced;
# 4. while bytes are still due, 202 `{"received":<bytes held>}`;
# 5. when the last byte is in, the whole file is read once and hashed, the lock refreshed before each block. A SHA-256 other than the
#    path's is 400 `digest_mismatch` and the partial upload is removed. Then the commit is the one of the whole upload, and 201, and
#    the partial upload is removed. A commit that is refused or fails, or a file that cannot be read, leaves the partial upload;
# 6. a partial upload that holds all `<size>` bytes takes no body: whatever part of it a request names, step 2 is not asked and the
#    file is hashed and committed as in 5.
#
# Differences from the Rust:
# - the lock ends (`UploadLock.release`) on every way out of `part`, where the Rust drops it;
# - the headers are komira's one value of a name: several `Content-Range` lines reach the handler joined by `, `, which is no range,
#   so they are 400 `bad_request` as the Rust's two headers are; a value that is not text cannot reach a `String`;
# - the file is hashed in blocks of 1 MiB read with `StoreFs.read_block`.
#
# Not here (step H11's): the route's making of the `Caller`, the body and the patience.
# =============================================================================

from http_core.codec.types import HttpRequest, HttpResponse
from log import ArgStr, Field, warn

from hostkeeper_coordinator_fleet.caller import Caller, Operator
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_xcode.upload_body import UploadBody
from hostkeeper_coordinator_xcode.xcode_fs import ByteSink, StoreFile, StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_partial import (
    Upload,
    LockError,
    UploadLock,
    UploadRecord,
    append_upload,
    begin_upload,
    lock_upload,
    remove_upload,
    upload,
    upload_file_of,
)
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive, Digesting, PREFIX, XcodeStore
from hostkeeper_coordinator_xcode.xcode_upload import (
    BAD_REQUEST,
    DIGEST_MISMATCH,
    Done,
    FORBIDDEN,
    NOT_FOUND,
    PARTIAL_DIFFERS,
    PARTIAL_LOCKED,
    Stop,
    Wanted,
    commit,
    digits,
    json_reply,
    operator_of,
    refusal_reply,
    store_failed,
    stop_reply,
)
from hostkeeper_coordinator_xcode.xcode_version import XcodeId
from hostkeeper_release.grammar import is_sha256

comptime _MODULE = "hostkeeper_coordinator_xcode.xcode_put_range"

comptime UPLOAD_PATH: StaticString = "/upload"
"""The end of the path of the query of what the store holds of an archive."""

comptime BLOCK_BYTES: Int = 1 << 20
"""The bytes of the file read at a time to hash it."""


struct Range(Copyable, Equatable, Movable, Writable):
    """The bytes of a part the request names, and the archive's whole size."""

    var first: UInt64
    """The first byte of the part, counted from 0."""
    var last: UInt64
    """The last byte of the part."""
    var size: UInt64
    """The archive's size."""

    def __init__(out self, first: UInt64, last: UInt64, size: UInt64):
        self.first = first
        self.last = last
        self.size = size

    def len(self) -> UInt64:
        """How many bytes the part has."""
        return self.last - self.first + 1

    def __eq__(self, other: Self) -> Bool:
        return self.first == other.first and self.last == other.last and self.size == other.size

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("bytes ", self.first, "-", self.last, "/", self.size)


def parse(text: String) -> Optional[Range]:
    """`bytes <first>-<last>/<size>` as a range: `first <= last < size`, all decimal numbers."""
    if not text.startswith("bytes "):
        return Optional[Range]()
    var rest = String(text[byte=6:])
    var slash = rest.find("/")
    if not slash:
        return Optional[Range]()
    var span = String(rest[byte = : slash.value()])
    var size = digits(String(rest[byte = slash.value() + 1 :]))
    var dash = span.find("-")
    if not dash:
        return Optional[Range]()
    var first = digits(String(span[byte = : dash.value()]))
    var last = digits(String(span[byte = dash.value() + 1 :]))
    if not first or not last or not size:
        return Optional[Range]()
    if first.value() <= last.value() and last.value() < size.value():
        return Optional[Range](Range(first.value(), last.value(), size.value()))
    return Optional[Range]()


def content_range(req: HttpRequest) raises Stop -> Optional[Range]:
    """The part the `Content-Range` of `req` names: none when it has none. 400 `bad_request`: it is not a range of the form above."""
    var value = req.headers.get(String("content-range"))
    if not value:
        return Optional[Range]()
    var range = parse(value.value())
    if not range:
        raise Stop.refused(BAD_REQUEST)
    return range^


def locked(why: LockError) -> Stop:
    """The refusal that answers a lock that could not be had or kept."""
    if why.kind == LockError.HELD:
        return Stop.refused(PARTIAL_LOCKED)
    return store_failed(why)


def receive_part[
    B: UploadBody, S: ByteSink, F: StoreFs
](mut body: B, mut out: S, mut lock: UploadLock, mut store: XcodeStore[F], expected: UInt64) raises Stop -> UInt64:
    """`body` appended to `out` as it arrives, the lock refreshed before each block is written: how many bytes were written, which
    is the count that was asked for or the refusal that stopped it. A body that fails or stalls is 400 `bad_request`; more than
    `expected` bytes is 400 `bad_request` at the block that passes it, which is not written."""
    var written = UInt64(0)
    while True:
        var frame: Optional[List[UInt8]]
        try:
            frame = body.next()
        except _:
            raise Stop.refused(BAD_REQUEST)
        if not frame:
            break
        var chunk = frame.take()
        written += UInt64(len(chunk))
        if written > expected:
            raise Stop.refused(BAD_REQUEST)
        try:
            lock.refresh(store)
        except e:
            raise locked(e)
        try:
            out.write_all(chunk)
        except why:
            raise store_failed(why)
    return written


def hash_file[F: StoreFs](mut store: XcodeStore[F], path: String, mut lock: UploadLock) raises Stop -> Digesting:
    """The SHA-256 and size of the file at `path`, read once, the lock refreshed before each block is read: a file of 11 GB takes
    longer to read than a lock is fresh for."""
    var digest = Digesting()
    var offset = UInt64(0)
    while True:
        try:
            lock.refresh(store)
        except e:
            raise locked(e)
        var block: List[UInt8]
        try:
            block = store.fs.read_block(path, offset, BLOCK_BYTES)
        except why:
            raise store_failed(why)
        if len(block) == 0:
            return digest^
        digest.feed(block)
        offset += UInt64(len(block))


def forget[F: StoreFs](mut store: XcodeStore[F], sha256: String):
    """Removes the partial upload of `sha256`: its bytes are stored, or are not the archive's."""
    try:
        remove_upload(store, sha256)
    except why:
        warn["a completed partial Xcode upload could not be removed", _MODULE](
            Field("why", ArgStr(String(why))), Field("sha256", ArgStr(sha256.copy()))
        )


def _part_locked[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, Body: UploadBody
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    installed: List[XcodeId],
    operator: Operator,
    wanted: Wanted,
    range: Range,
    mut body: Body,
    mut lock: UploadLock,
) raises Stop -> Done:
    """`part` under the lock of the partial upload."""
    var sha256 = wanted.sha256.copy()
    var record = UploadRecord(wanted.id.version.as_str(), wanted.id.build, range.size, operator.name())
    var held: Optional[Upload]
    try:
        held = upload(xcode.store.value(), sha256)
    except why:
        raise store_failed(why)
    if held:
        if (
            held.value().record.size != record.size
            or held.value().record.version != record.version
            or held.value().record.build != record.build
        ):
            raise Stop.refused(PARTIAL_DIFFERS)
    var received = UInt64(0)
    if held:
        received = held.value().received
    # A partial that holds every byte (a request cut off after the last block, or a commit that failed) takes no more: whatever
    # part is sent, it is hashed and committed as it is.
    if received < range.size:
        if range.first != received:
            raise Stop.offset(received)
        if not held:
            try:
                begin_upload(xcode.store.value(), sha256, record)
            except why:
                raise store_failed(why)
        var out: StoreFile
        try:
            out = append_upload(xcode.store.value(), sha256)
        except why:
            raise store_failed(why)
        var written = UInt64(0)
        var failure = Optional[Stop]()
        try:
            written = receive_part(body, out, lock, xcode.store.value(), range.len())
        except e:
            failure = Optional[Stop](e^)
        # What was written stays, whatever ended the request.
        var synced = Optional[Stop]()
        try:
            out.sync()
        except why:
            synced = Optional[Stop](store_failed(why))
        if failure:
            raise failure.take()
        if synced:
            raise synced.take()
        if written != range.len():
            raise Stop.refused(BAD_REQUEST)
        received += written
        if received < range.size:
            return Done.due(received)
    var path = upload_file_of(xcode.store.value(), sha256)
    # A failure to read the file or to keep the lock leaves the bytes where they are.
    var digest = hash_file(xcode.store.value(), path, lock)
    var size = digest.bytes()
    if digest^.finish() != sha256:
        forget(xcode.store.value(), sha256)
        raise Stop.refused(DIGEST_MISMATCH)
    # A refused or failed commit leaves the bytes, which hash as the archive: the next request commits them without being sent
    # again.
    var stored = commit(core, xcode, installed, operator, wanted, size, path)
    forget(xcode.store.value(), sha256)
    return Done.stored(stored^)


def part[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, Body: UploadBody
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    installed: List[XcodeId],
    operator: Operator,
    wanted: Wanted,
    range: Range,
    mut body: Body,
) raises Stop -> Done:
    """Takes the part `range` of the archive `wanted` from `body`, or says why not. The checks of the `PUT` have passed."""
    var lock: UploadLock
    try:
        lock = lock_upload(xcode.store.value(), wanted.sha256)
    except e:
        raise locked(e)
    var done = Optional[Done]()
    var failure = Optional[Stop]()
    try:
        done = Optional[Done](_part_locked(core, xcode, installed, operator, wanted, range, body, lock))
    except e:
        failure = Optional[Stop](e^)
    lock^.release(xcode.store.value())
    if failure:
        raise failure.take()
    return done.take()


def _asked[
    K: KnownReleases, H: XcodeHeld, F: StoreFs
](mut xcode: Xcode[K, H, F], caller: Caller, client_cert: Bool, req: HttpRequest) raises Stop -> Tuple[String, UInt64, UInt64]:
    """What the store holds of the archive the request names: `held`, `partial` or `none`, the bytes received and the size."""
    if client_cert:
        raise Stop.refused(FORBIDDEN)
    _ = operator_of(caller)
    var sha256 = String()
    var whole = req.path.byte_length()
    if req.path.startswith(PREFIX) and req.path.endswith(UPLOAD_PATH) and whole >= PREFIX.byte_length() + UPLOAD_PATH.byte_length():
        sha256 = String(req.path[byte = PREFIX.byte_length() : whole - UPLOAD_PATH.byte_length()])
    if not is_sha256(sha256):
        raise Stop.refused(BAD_REQUEST)
    var archive: Optional[Archive]
    try:
        archive = xcode.store.value().archive(sha256)
    except why:
        raise store_failed(why)
    if archive:
        return (String("held"), archive.value().size, archive.value().size)
    var found: Optional[Upload]
    try:
        found = upload(xcode.store.value(), sha256)
    except why:
        raise store_failed(why)
    if found:
        return (String("partial"), found.value().received, found.value().record.size)
    return (String("none"), UInt64(0), UInt64(0))


def xcode_upload_query[
    K: KnownReleases, H: XcodeHeld, F: StoreFs
](mut xcode: Xcode[K, H, F], caller: Caller, client_cert: Bool, req: HttpRequest) -> HttpResponse:
    """The answer to the request `req` for `GET /v1/xcode/<sha256>/upload` of the store: 200 with the state, the bytes received and
    the size, or the refusal of the checks above."""
    if not xcode.store:
        return refusal_reply(NOT_FOUND)
    try:
        var asked = _asked(xcode, caller, client_cert, req)
        return json_reply(
            200, String('{"received":', asked[1], ',"size":', asked[2], ',"state":"', asked[0], '"}')
        )
    except stop:
        return stop_reply(stop)
