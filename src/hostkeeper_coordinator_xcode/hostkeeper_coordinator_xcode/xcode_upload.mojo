# =============================================================================
# xcode_upload.mojo -- what the whole upload and the upload that resumes share: the refusals, what a request names, the checks of
# what the store holds, the copy of a body into a file, and the commit.
# =============================================================================
#
# Ports the items of crates/hostkeeper-coordinator/src/xcode_put.rs that its child module xcode_put_range.rs also uses: the `Refusal`
# consts, `Stop`, `Done`, `Wanted` and `wanted`, `declared`, `store_failed`, `listed`, `unheld`, `stays`, `receive` and `commit`
# (docs/design/xcode-one-action.md, and docs/design/maintenance-updates.md, section 2.2). The answers are the JSON of
# `{"error":"<code>"}`; the checks, in the order the Rust makes them, are xcode_put.mojo's.
#
# Differences from the Rust:
# - a refusal is raised as a `Stop` (a refusal, or 409 `offset_mismatch` with the bytes held) where the Rust returns `Err`;
# - the coordinator is its parts: the `Core`, the `Xcode` (the list, the store) and the Xcode ids hosts report installed (`installed`,
#   which the maintenance package computes), so `stays` and `commit` take them as arguments;
# - the guards of the Rust (`Reserved`, `Partial`, `UploadLock`) end on every way out of the caller, which is where they are ended
#   here (`xcode_put.mojo`, `xcode_put_range.mojo`);
# - `receive` writes each frame to the file as it arrives and the caller syncs it: a `StoreFile` has no buffer to flush, so the Rust's
#   `flush` failing has no counterpart;
# - the body is an `UploadBody`, and the patience of each frame is the transport's.
#
# Not here (step H11's): the bearer's lookup (`Coordinator::operator`), `ConnectionWaits`.
# =============================================================================

from http_core.codec.types import HttpRequest, HttpResponse
from log import ArgStr, Field, error, warn

from hostkeeper_coordinator_fleet.caller import Caller, Operator
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import XCODE_PUT
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_xcode.upload_body import UploadBody
from hostkeeper_coordinator_xcode.xcode_fs import ByteSink, StoreFs
from hostkeeper_coordinator_xcode.xcode_keep import prune_xcode_store, xcode_keep_largest
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive, Digesting, Held, PREFIX, XcodeStore, kept
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease, XcodeVersion
from hostkeeper_release.grammar import is_sha256

comptime _MODULE = "hostkeeper_coordinator_xcode.xcode_upload"

comptime MAX_BUILD_BYTES: Int = 32
"""The most bytes of a build the request may name: as the list of releases takes."""


@fieldwise_init
struct Refusal(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A refusal: the status and the code of the JSON error."""

    var status: Int
    """The HTTP status."""
    var code: StaticString
    """The code `{"error":"<code>"}` says."""

    def __eq__(self, other: Self) -> Bool:
        return self.status == other.status and self.code == other.code

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.status, " ", self.code)


comptime NOT_PUT = Refusal(405, "method_not_allowed")
"""Any method but `PUT`."""
comptime FORBIDDEN = Refusal(403, "forbidden")
"""A client certificate came."""
comptime UNAUTHORIZED = Refusal(401, "unauthorized")
"""No operator's token."""
comptime BAD_REQUEST = Refusal(400, "bad_request")
"""The request, or its body, is not what the route takes."""
comptime TOO_LARGE = Refusal(413, "too_large")
"""More bytes than the store's cap."""
comptime NOT_LISTED = Refusal(409, "not_listed")
"""The release is not one the list holds."""
comptime ALREADY_HELD = Refusal(409, "already_held")
"""The store holds the release, or these bytes."""
comptime VERSION_TAKEN = Refusal(409, "xcode_version_taken")
"""The store holds another build of the version."""
comptime NOT_KEPT = Refusal(409, "not_kept")
"""The store would remove the archive at once."""
comptime IN_PROGRESS = Refusal(409, "upload_in_progress")
"""Another upload of the version is in progress."""
comptime PARTIAL_LOCKED = Refusal(409, "partial_locked")
"""Another writer holds the partial upload's lock."""
comptime PARTIAL_DIFFERS = Refusal(409, "partial_differs")
"""The partial upload is of another size, version or build."""
comptime DIGEST_MISMATCH = Refusal(400, "digest_mismatch")
"""The bytes are not the path's SHA-256."""
comptime AUDIT_UNAVAILABLE = Refusal(503, "audit_unavailable")
"""The upload could not be audited."""
comptime STORE_FAILED = Refusal(500, "store_failed")
"""The store, or the list, could not be read or written."""
comptime NOT_FOUND = Refusal(404, "not_found")
"""A coordinator with no Xcode store has no such route."""


struct Stop(Copyable, Movable, Writable):
    """What ends a request that was not stored: a refusal, or the answer of a part that began at another byte than the partial
    upload holds."""

    comptime REFUSED: UInt8 = 0
    """The status and code of the JSON error."""
    comptime OFFSET_MISMATCH: UInt8 = 1
    """409 `offset_mismatch` with the bytes the store holds."""
    var kind: UInt8
    """`REFUSED` or `OFFSET_MISMATCH`."""
    var refusal: Refusal
    """For `REFUSED`."""
    var received: UInt64
    """For `OFFSET_MISMATCH`: the bytes the partial upload holds."""

    def __init__(out self, kind: UInt8, refusal: Refusal, received: UInt64):
        self.kind = kind
        self.refusal = refusal
        self.received = received

    @staticmethod
    def refused(refusal: Refusal) -> Self:
        """The request is refused `refusal`."""
        return Self(Self.REFUSED, refusal, 0)

    @staticmethod
    def offset(received: UInt64) -> Self:
        """The part began at another byte than the `received` the partial upload holds."""
        return Self(Self.OFFSET_MISMATCH, BAD_REQUEST, received)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.OFFSET_MISMATCH:
            writer.write("409 offset_mismatch, received ", self.received)
        else:
            writer.write(self.refusal)


struct Done(Movable):
    """What a request that was accepted did."""

    comptime STORED: UInt8 = 0
    """The archive was committed: 201."""
    comptime DUE: UInt8 = 1
    """A part was kept and bytes are still due: 202 with the bytes held."""
    var kind: UInt8
    """`STORED` or `DUE`."""
    var archive: Optional[Archive]
    """For `STORED`: the archive."""
    var received: UInt64
    """For `DUE`: the bytes held."""

    def __init__(out self, kind: UInt8, var archive: Optional[Archive], received: UInt64):
        self.kind = kind
        self.archive = archive^
        self.received = received

    @staticmethod
    def stored(var archive: Archive) -> Self:
        """The archive `archive` was committed."""
        return Self(Self.STORED, Optional[Archive](archive^), 0)

    @staticmethod
    def due(received: UInt64) -> Self:
        """A part was kept, and `received` bytes are held."""
        return Self(Self.DUE, Optional[Archive](), received)


struct Wanted(Copyable, Movable):
    """What the path and the query of a request name."""

    var sha256: String
    """The archive's SHA-256, as the path names it."""
    var id: XcodeId
    """The release the archive is."""

    def __init__(out self, sha256: String, var id: XcodeId):
        self.sha256 = sha256.copy()
        self.id = id^


def _json(status: Int, text: String) -> HttpResponse:
    """The answer of `status` whose body is the JSON `text`."""
    var response = HttpResponse(Int32(status))
    response.headers[String("content-type")] = String("application/json")
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        response.body.append(bytes[i])
    response.headers[String("content-length")] = String(len(bytes))
    return response^


def json_reply(status: Int, text: String) -> HttpResponse:
    """The answer of `status` whose body is the JSON `text` (`crate::http::json`)."""
    return _json(status, text)


def refusal_reply(refusal: Refusal) -> HttpResponse:
    """The answer of `refusal`: `{"error":"<code>"}` (`crate::http::error`)."""
    return _json(refusal.status, String('{"error":"', refusal.code, '"}'))


def stop_reply(stop: Stop) -> HttpResponse:
    """The answer a request that stopped is given."""
    if stop.kind == Stop.OFFSET_MISMATCH:
        return _json(409, String('{"error":"offset_mismatch","received":', stop.received, "}"))
    return refusal_reply(stop.refusal)


def store_failed[W: Writable](why: W) -> Stop:
    """A failure of the store or the list: logged, and answered `store_failed`."""
    error["an upload to the Xcode store failed", _MODULE](Field("why", ArgStr(String(why))))
    return Stop.refused(STORE_FAILED)


def operator_of(caller: Caller) raises Stop -> Operator:
    """The operator the request is made by: 401 `unauthorized` for none, an unknown token and CI's."""
    try:
        return caller.operator()
    except _:
        raise Stop.refused(UNAUTHORIZED)


def _number(text: String, plus: Bool) -> Optional[UInt64]:
    """`text` as a decimal number of 64 bits: the digits, a `+` before them when `plus`; none for anything else or a number that
    does not fit."""
    var bytes = text.as_bytes()
    var start = 0
    if plus and len(bytes) > 1 and bytes[0] == UInt8(ord("+")):
        start = 1
    if len(bytes) - start < 1:
        return Optional[UInt64]()
    var value = UInt64(0)
    for i in range(start, len(bytes)):
        var digit = Int(bytes[i]) - ord("0")
        if digit < 0 or digit > 9:
            return Optional[UInt64]()
        if value > (UInt64.MAX - UInt64(digit)) // 10:
            return Optional[UInt64]()
        value = value * 10 + UInt64(digit)
    return Optional[UInt64](value)


def digits(text: String) -> Optional[UInt64]:
    """`text` as digits alone: a decimal number that fits 64 bits."""
    return _number(text, False)


def wanted_of(req: HttpRequest) -> Optional[Wanted]:
    """The archive the path and the query of `req` name: none when the path is not the prefix and a SHA-256, or the query is not the
    keys `version` and `build` once each with values that fit. Nothing is percent-decoded."""
    var sha256 = String(req.path)
    if req.path.startswith(PREFIX):
        sha256 = String(req.path[byte = PREFIX.byte_length() :])
    if not is_sha256(sha256):
        return Optional[Wanted]()
    if req.query_string.byte_length() == 0:
        return Optional[Wanted]()
    var version = Optional[String]()
    var build = Optional[String]()
    var pairs = req.query_string.split("&")
    for i in range(len(pairs)):
        var pair = String(pairs[i])
        var equals = pair.find("=")
        if not equals:
            return Optional[Wanted]()
        var key = String(pair[byte = : equals.value()])
        var value = String(pair[byte = equals.value() + 1 :])
        if key == "version":
            if version:
                return Optional[Wanted]()
            version = Optional[String](value^)
        elif key == "build":
            if build:
                return Optional[Wanted]()
            build = Optional[String](value^)
        else:
            return Optional[Wanted]()
    if not version or not build:
        return Optional[Wanted]()
    var text = build.value().as_bytes()
    if len(text) < 1 or len(text) > MAX_BUILD_BYTES:
        return Optional[Wanted]()
    for i in range(len(text)):
        var c = Int(text[i])
        var alnum = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
        if not (alnum or c == 46):
            return Optional[Wanted]()
    try:
        var parsed = XcodeVersion.parse(version.value())
        return Optional[Wanted](Wanted(sha256, XcodeId(parsed^, build.value())))
    except _:
        return Optional[Wanted]()


def declared(req: HttpRequest) -> Optional[UInt64]:
    """The length the request's `Content-Length` declares, if it has a readable one."""
    var value = req.headers.get(String("content-length"))
    if not value:
        return Optional[UInt64]()
    return _number(value.value(), True)


def listed[K: KnownReleases](mut known: K, id: XcodeId) raises Stop:
    """Refuses `id` unless the list the coordinator read last holds it as a release: 409 `not_listed`; a list that cannot be read is
    500 `store_failed`."""
    var list: List[XcodeRelease]
    try:
        list = known.known()
    except why:
        raise store_failed(why)
    for i in range(len(list)):
        if list[i].channel == Channel(Channel.RELEASE) and list[i].id == id:
            return
    raise Stop.refused(NOT_LISTED)


def unheld[F: StoreFs](mut store: XcodeStore[F], wanted: Wanted) raises Stop:
    """Refuses the archive `wanted` when the store holds the release or the bytes (409 `already_held`), or another build of the
    version (409 `xcode_version_taken`, which is noted, for the alert); a store that cannot be read is 500 `store_failed`."""
    var held: Held
    try:
        held = store.holds(wanted.id, wanted.sha256)
    except why:
        raise store_failed(why)
    if held.kind == Held.FREE:
        return
    if held.kind == Held.ALREADY:
        raise Stop.refused(ALREADY_HELD)
    var version = wanted.id.version.as_str()
    store.note_taken(version, held.build, wanted.id.build)
    warn["an Xcode archive was refused: the store holds another build of that version", _MODULE](
        Field("version", ArgStr(version)),
        Field("held_build", ArgStr(held.build.copy())),
        Field("refused_build", ArgStr(wanted.id.build.copy())),
    )
    raise Stop.refused(VERSION_TAKEN)


def stays[B: Backend, F: StoreFs](core: Core[B], mut store: XcodeStore[F], installed: List[XcodeId], wanted: Wanted) raises Stop:
    """Refuses the archive `wanted` when the store would remove it as soon as it was stored: of the archives the store holds and this
    one, `kept` removes this one (an older release than those the store keeps, that no host has installed): 409 `not_kept`."""
    var archives: List[Archive]
    try:
        archives = store.archives()
    except why:
        raise store_failed(why)
    archives.append(Archive(wanted.sha256, wanted.id.copy(), 0, String(), 0))
    var plan = kept(archives, xcode_keep_largest(core), installed)
    for i in range(len(plan.goes)):
        if plan.goes[i].sha256 == wanted.sha256:
            raise Stop.refused(NOT_KEPT)


def receive[B: UploadBody, S: ByteSink](mut body: B, mut out: S, max: UInt64) raises Stop -> Digesting:
    """`body` written to `out` and hashed as it arrives: the SHA-256 and the number of bytes. A body that fails or stalls is 400
    `bad_request`; more than `max` bytes is 413 `too_large` as soon as it is seen; a write that fails is 500 `store_failed`."""
    var digest = Digesting()
    while True:
        var frame: Optional[List[UInt8]]
        try:
            frame = body.next()
        except _:
            raise Stop.refused(BAD_REQUEST)
        if not frame:
            break
        var chunk = frame.take()
        digest.feed(chunk)
        if digest.bytes() > max:
            raise Stop.refused(TOO_LARGE)
        try:
            out.write_all(chunk)
        except why:
            raise store_failed(why)
    return digest^


def _commit_locked[
    B: Backend, F: StoreFs
](
    core: Core[B],
    mut store: XcodeStore[F],
    installed: List[XcodeId],
    operator: Operator,
    wanted: Wanted,
    archive: Archive,
    path: String,
) raises Stop:
    """The body of `commit`, under the store's change lock."""
    unheld(store, wanted)
    stays(core, store, installed, wanted)
    var entry = AuditEntry.of(operator, String(XCODE_PUT))
    entry.reason = Optional[String](
        String(
            "Xcode ", archive.id.version, " (", archive.id.build, "), sha256 ", archive.sha256, ", ", archive.size, " bytes"
        )
    )
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        _ = core.ops.land(open^, entry^)
    except why:
        error["an Xcode upload could not be audited", _MODULE](Field("why", ArgStr(String(why))))
        raise Stop.refused(AUDIT_UNAVAILABLE)
    try:
        store.commit(path, archive)
    except why:
        raise store_failed(why)


def commit[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    installed: List[XcodeId],
    operator: Operator,
    wanted: Wanted,
    size: UInt64,
    path: String,
) raises Stop -> Archive:
    """Commits the upload at `path`, whose SHA-256 is `wanted`'s and which has `size` bytes, as the archive: under the store's change
    lock what the store holds is read again (another build of the version, or these bytes, committed meanwhile is refused as before,
    and so is a newer release committed meanwhile that makes this one older than those the store keeps), the upload is audited as
    `xcode_put` (an audit line that cannot be appended is 503 `audit_unavailable` and stores nothing), then committed (500
    `store_failed`: the audit line stands) and the store pruned."""
    var archive = Archive(wanted.sha256, wanted.id.copy(), size, operator.name(), core.ops.unix_now())
    _ = xcode.store.value().changing()
    var failure = Optional[Stop]()
    try:
        _commit_locked(core, xcode.store.value(), installed, operator, wanted, archive, path)
    except e:
        failure = Optional[Stop](e^)
    xcode.store.value().done_changing()
    if failure:
        raise failure.take()
    _ = prune_xcode_store(core, xcode, installed)
    return archive^
