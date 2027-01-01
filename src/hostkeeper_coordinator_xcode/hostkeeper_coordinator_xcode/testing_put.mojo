# =============================================================================
# testing_put.mojo -- what the tests of the upload, the upload that resumes and the host's read stand on.
# =============================================================================
#
# Ports the helpers of crates/hostkeeper-coordinator/src/xcode_put_support_tests.rs: the bytes the pushes send (`ARCHIVE`, `OTHER`,
# `SIXTEEN`), the list the coordinator has read (`feed`), the requests (`push`, `request_for`, `part_of`, `query_of`, `to`), the
# scripted body (`ScriptedBody`: frames, a broken body, a stall, and what happens when it ends: an archive landing in the store, or the
# lock of a partial upload taken by another coordinator), the coordinator with a store (`put_farm`), the answers as text (`Answer`),
# and the reads of what they leave (`listing`, `puts`, `files_of`). Public, because a test cannot import another test file.
#
# Differences from the Rust: the rig is the groups' `World` of `Farm` (testing_service.mojo); the request's caller and certificate are
# arguments of the call, not a header and a peer; the scripted body's end hooks are two kinds (`Landing`, `Theft`), not a closure.
# =============================================================================

from std.pathlib import Path

from hostkeeper_coordinator_groups.text_bytes import text_of

from http_core.codec.types import HttpMethod, HttpRequest
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller, entries
from hostkeeper_coordinator_store.audit_actions import XCODE_PUT
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_xcode.testing_service import Farm, FaultyFarm
from hostkeeper_coordinator_xcode.testing_store import names
from hostkeeper_coordinator_xcode.testing_xcode import bytes_of, id, release
from hostkeeper_coordinator_xcode.upload_body import BodyFailed, UploadBody
from hostkeeper_coordinator_xcode.xcode_fs import ByteSink, FsError, RealFs
from hostkeeper_coordinator_xcode.xcode_partial import LOCK_STALE, UploadLock, lock_upload
from hostkeeper_coordinator_xcode.xcode_put import xcode_put
from hostkeeper_coordinator_xcode.xcode_store import Archive, Digesting, XcodeStore
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease, XcodeVersion
from hostkeeper_coordinator_store.audit import AuditEntry
from http_core.codec.types import HttpResponse

comptime ARCHIVE: StaticString = "the bytes of an Xcode archive"
"""The bytes the good pushes send."""
comptime OTHER: StaticString = "the bytes of another Xcode archive"
"""Other bytes, another archive."""
comptime SIXTEEN: StaticString = "0123456789abcdef"
"""Sixteen bytes: the cap of the tests of the cap."""
comptime TAMPERED: StaticString = "the bytes of an Xcode archivX"
"""The bytes of `ARCHIVE` with one letter changed: the same size, other bytes."""
comptime SIZE: Int = 29
"""The size of `ARCHIVE`."""
comptime LOCK_EPOCH: UInt64 = 1_800_000_000
"""The unix second the store's clock reads when the tests start."""
comptime ROOMY: UInt64 = 1 << 20
"""A store cap no test of the other behaviour comes near."""


def digest_of(bytes: List[UInt8]) -> String:
    """The SHA-256 of `bytes`, as the path of a push names it."""
    var digest = Digesting()
    digest.feed(bytes)
    return digest^.finish()


def sha_of(text: String) -> String:
    """The SHA-256 of the bytes of `text`."""
    return digest_of(bytes_of(text))


def feed() raises -> List[XcodeRelease]:
    """The list the coordinator has read: 27.2 (27B52) is the newest release, 27.1 is older, and 28.0 is a beta."""
    var out = List[XcodeRelease]()
    out.append(release("27.2", "27B52", Channel.RELEASE))
    out.append(release("27.1", "27B40", Channel.RELEASE))
    out.append(release("28.0", "28A5", Channel.BETA))
    return out^


struct Piece(Copyable, Movable):
    """What a scripted body gives next."""

    comptime DATA: UInt8 = 0
    """A frame of these bytes."""
    comptime FAIL: UInt8 = 1
    """An error: the client went away."""
    comptime STALL: UInt8 = 2
    """No byte for longer than the wait."""
    var kind: UInt8
    var bytes: List[UInt8]

    def __init__(out self, kind: UInt8, var bytes: List[UInt8]):
        self.kind = kind
        self.bytes = bytes^


struct Landing(Movable):
    """An archive another coordinator commits into the store's directory when the body ends: what a second push of the same
    operator, or another coordinator's, would have committed while this body streamed."""

    var dir: String
    var bytes: List[UInt8]
    var version: String
    var build: String

    def __init__(out self, dir: String, bytes: String, version: String, build: String):
        self.dir = dir.copy()
        self.bytes = bytes_of(bytes)
        self.version = version.copy()
        self.build = build.copy()


struct Theft(Movable):
    """When the body ends, the time passes `LOCK_STALE` seconds and another coordinator takes the partial upload's lock as stale."""

    var other: XcodeStore[RealFs]
    var clock: UnixClock
    var sha256: String
    var lock: Optional[UploadLock]

    def __init__(out self, var other: XcodeStore[RealFs], var clock: UnixClock, sha256: String):
        self.other = other^
        self.clock = clock^
        self.sha256 = sha256.copy()
        self.lock = Optional[UploadLock]()


def land_text(dir: String, bytes: String, version: String, build: String) raises:
    """Commits `bytes` as the archive of Xcode `version` of `build` into the store in `dir`, as another coordinator's push would."""
    land(dir, bytes_of(bytes), version, build)


def land(dir: String, bytes: List[UInt8], version: String, build: String) raises:
    """Commits `bytes` as the archive of Xcode `version` of `build` into the store in `dir`, by `elsewhere`."""
    var store = XcodeStore[RealFs].open(RealFs(), dir, ROOMY, 0)
    var sha256 = digest_of(bytes)
    var made = store.upload_file(sha256)
    made.file.write_all(bytes)
    var archive = Archive(sha256, XcodeId(XcodeVersion.parse(version), build), UInt64(len(bytes)), "elsewhere", 1)
    _ = store.changing()
    store.commit(made.path, archive)
    store.done_changing()


struct ScriptedBody(UploadBody, Movable):
    """A request body of the pieces it is given, then its end; `polled` is set when it is asked for a frame."""

    var pieces: List[Piece]
    var at: Int
    var polled: Bool
    var landing: Optional[Landing]
    var theft: Optional[Theft]

    def __init__(out self):
        self.pieces = List[Piece]()
        self.at = 0
        self.polled = False
        self.landing = Optional[Landing]()
        self.theft = Optional[Theft]()

    def data(var self, bytes: String) -> Self:
        """The body with a frame of `bytes` more."""
        self.pieces.append(Piece(Piece.DATA, bytes_of(bytes)))
        return self^

    def frame(var self, bytes: List[UInt8]) -> Self:
        """The body with a frame of `bytes` more."""
        self.pieces.append(Piece(Piece.DATA, bytes.copy()))
        return self^

    def fail(var self) -> Self:
        """The body that fails after the frames so far."""
        self.pieces.append(Piece(Piece.FAIL, List[UInt8]()))
        return self^

    def stall(var self) -> Self:
        """The body that gives no byte for longer than the wait after the frames so far."""
        self.pieces.append(Piece(Piece.STALL, List[UInt8]()))
        return self^

    def next(mut self) raises BodyFailed -> Optional[List[UInt8]]:
        self.polled = True
        if self.at < len(self.pieces):
            var kind = self.pieces[self.at].kind
            var bytes = self.pieces[self.at].bytes.copy()
            self.at += 1
            if kind == Piece.FAIL:
                raise BodyFailed("the client went away")
            if kind == Piece.STALL:
                raise BodyFailed("no byte came within the wait")
            return Optional[List[UInt8]](bytes^)
        try:
            self._ends()
        except e:
            raise BodyFailed("the hook at the end failed: " + String(e))
        return Optional[List[UInt8]]()

    def _ends(mut self) raises:
        if self.landing:
            var landing = self.landing.take()
            land(landing.dir, landing.bytes, landing.version, landing.build)
        if self.theft:
            self.theft.value().clock.set(self.theft.value().clock.now() + LOCK_STALE)
            self.theft.value().lock = Optional[UploadLock](lock_upload(self.theft.value().other, self.theft.value().sha256))


def whole(bytes: String) -> ScriptedBody:
    """A body of one frame of `bytes`."""
    return ScriptedBody().data(bytes)


struct FailingSink(ByteSink, Movable):
    """A writer whose writes fail: the disk is full."""

    def __init__(out self):
        pass

    def write_all(mut self, bytes: List[UInt8]) raises FsError:
        raise FsError.other("the disk is full")


def request_for(method: HttpMethod, path: String, query: String = String()) -> HttpRequest:
    """A request of `method` for `path` with the query `query` (without its `?`)."""
    var req = HttpRequest(method, path)
    req.query_string = query.copy()
    return req^


def query_text(version: String, build: String) -> String:
    """The query of a push of the release `version` of `build`."""
    return "version=" + version + "&build=" + build


def path_of(sha256: String) -> String:
    """The path of the archive `sha256`."""
    return "/v1/xcode/" + sha256


def uri_push(sha256: String, version: String, build: String) -> HttpRequest:
    """A `PUT` of the archive `sha256` that is Xcode `version` of `build`."""
    return request_for(HttpMethod.put(), path_of(sha256), query_text(version, build))


def good_push(bytes: String) -> HttpRequest:
    """A `PUT` of `bytes` as Xcode 27.2 (27B52)."""
    return uri_push(sha_of(bytes), "27.2", "27B52")


def ranged(sha256: String, version: String, build: String, first: Int, end: Int, size: Int) -> HttpRequest:
    """A `PUT` of the part `first..end` (the last byte is `end - 1`) of an archive of `size` bytes: `Content-Range` and the part's
    `Content-Length`."""
    var req = uri_push(sha256, version, build)
    req.headers[String("content-range")] = "bytes " + String(first) + "-" + String(end - 1) + "/" + String(size)
    req.headers[String("content-length")] = String(end - first)
    return req^


def part_request(first: Int, end: Int) -> HttpRequest:
    """The push of the bytes `first..end` of `ARCHIVE` as Xcode 27.2 (27B52)."""
    return ranged(sha_of(ARCHIVE), "27.2", "27B52", first, end, SIZE)


def part_body(first: Int, end: Int) -> ScriptedBody:
    """The body of the push of the bytes `first..end` of `ARCHIVE`."""
    return whole(String(String(ARCHIVE)[byte=first:end]))


def query_of(sha256: String) -> HttpRequest:
    """A `GET` of what the store holds of the archive `sha256`."""
    return request_for(HttpMethod.get(), path_of(sha256) + "/upload")


struct Answer(Copyable, Equatable, Movable, Writable):
    """An answer as its status and its body's text."""

    var status: Int
    var body: String

    def __init__(out self, status: Int, body: String):
        self.status = status
        self.body = body.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.status == other.status and self.body == other.body

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.status, " ", self.body)


def answer(code: Int, text: String) -> Answer:
    """The answer `code` with the body `text`."""
    return Answer(code, text)


def refusal(status: Int, code: String) -> Answer:
    """The answer of a refusal: `{"error":"<code>"}`."""
    return Answer(status, '{"error":"' + code + '"}')


def answered(response: HttpResponse) -> Answer:
    """`response` as its status and the text of its body."""
    return Answer(Int(response.status), text_of(response.body))


def put_farm(max_bytes: UInt64 = ROOMY) raises -> Farm:
    """A coordinator with an Xcode store in a directory of its own, the list `feed` read, and the clock of the store's locks at
    `LOCK_EPOCH`."""
    var farm = Farm(max_bytes)
    farm.xcode.known.keep(feed())
    farm.xcode.store.value().clock.set(LOCK_EPOCH)
    return farm^


def faulty_put_farm(max_bytes: UInt64 = ROOMY) raises -> FaultyFarm:
    """`put_farm` over a store whose file calls a test makes fail (`FaultyFs`)."""
    var farm = FaultyFarm(max_bytes)
    farm.xcode.known.keep(feed())
    farm.xcode.store.value().clock.set(LOCK_EPOCH)
    return farm^


def send_faulty[Body: UploadBody](mut farm: FaultyFarm, req: HttpRequest, mut body: Body) -> Answer:
    """The answer of the private surface to `req` of the operator, with no certificate and no Xcode installed, over a `FaultyFarm`."""
    return answered(xcode_put(farm.world.rig.c.core, farm.xcode, caller(), False, List[XcodeId](), req, body))


def send[
    Body: UploadBody
](mut farm: Farm, req: HttpRequest, mut body: Body, who: Caller, cert: Bool, installed: List[XcodeId]) -> Answer:
    """The answer of the private surface to `req` of `who` (`cert`: a client certificate came) with `body`."""
    return answered(xcode_put(farm.world.rig.c.core, farm.xcode, who, cert, installed, req, body))


def send_as_operator[Body: UploadBody](mut farm: Farm, req: HttpRequest, mut body: Body) -> Answer:
    """`send` as the operator, with no certificate and no Xcode installed."""
    return send(farm, req, body, caller(), False, List[XcodeId]())


def listing(farm: Farm) raises -> List[String]:
    """The names in the store's directory, in byte order."""
    return names(farm.dir)


def files_of(sha256: String) -> List[String]:
    """The two files of the archive `sha256`, sorted."""
    var out = List[String]()
    out.append(sha256 + ".json")
    out.append(sha256 + ".xip")
    return out^


def puts(farm: Farm) raises -> List[AuditEntry]:
    """The `xcode_put` entries of the audit."""
    return entries(farm.world.rig, String(XCODE_PUT))


def partial_names() -> List[String]:
    """The names of the partial upload of `ARCHIVE`: its file and its record."""
    var sha256 = sha_of(ARCHIVE)
    var out = List[String]()
    out.append(".partial-" + sha256)
    out.append(".partial-" + sha256 + ".json")
    return out^


def lock_name() -> String:
    """The name of the lock of the partial upload of `ARCHIVE`."""
    return ".partial-" + sha_of(ARCHIVE) + ".lock"


def read_file(path: String) raises -> List[UInt8]:
    """The bytes of the file `path`."""
    return Path(path).read_bytes()
