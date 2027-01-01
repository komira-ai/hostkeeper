# =============================================================================
# xcode_get.mojo -- the route that serves a host an Xcode archive of the store: `GET /v1/xcode/<sha256>`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/xcode_get.rs (docs/design/maintenance-updates.md, sections 2.0 and 2.2): the archive exactly
# as the operator pushed it, read from the file of the store, never held whole in memory. The caller is a host: its client certificate
# names one, as for a heartbeat. No certificate or one that names no host is 403 `forbidden`, a denied or retiring host 403 `denied`,
# a method other than `GET` 405 `method_not_allowed`. Only a host of a host group whose `xcode_keep` is at least 1 reads the store: a
# host in no group, or in a group that keeps no Xcode, is 403 `forbidden`. A `<sha256>` that is not 64 lowercase hex characters, or
# that the store does not hold, or whose file is gone, is 404 `not_found`; a store that cannot be read, or a file that cannot be
# opened for another reason, is 500 `store_failed`.
#
# A held archive is answered by komira's `FileBody`: 200 with `Accept-Ranges: bytes`, `ETag: "<sha256>"`, `Content-Type:
# application/octet-stream` and the `Content-Length` of the file; `Range: bytes=<first>-<last>`, `bytes=<first>-` or `bytes=-<count>`
# (one range, decimal numbers) is 206 with `Content-Range: bytes <first>-<last>/<size>` and exactly those bytes; a range that starts at
# or past the end, a suffix of no bytes and any range of an empty file are 416 with `Content-Range: bytes */<size>`; a `Range` not
# understood, or one that comes with an `If-Range` that is not the `ETag`, is ignored and the whole file is answered. The grammar is
# `FileBody`'s (its tests hold it), so the Rust tests of the grammar and of the resolve are not ported here.
#
# Differences from the Rust:
# - the route is a function over komira's `HttpRequest`: the transport resolves the host's `Admission` (its identity and whether it is
#   denied; `Admission.unknown()` for no certificate, or one that names no host), and the answer is the response head and the open
#   `FileBody` the server's round sends after it (`StreamedRequestDispatcher.take_file_body`); a 416 and an empty file have no body;
# - komira numbers are `Int`: a range number above 2^63 - 1 is not understood (the whole file is answered), where the Rust's `u64`
#   answers 416; an archive is never so large;
# - a file that ends before the length promised ends the body with an error in `FileBody` (the round drops the connection), with no
#   log line;
# - `ConnectionHold` is an HTTP/2 transport concern and is not here.
#
# Not here (step H11's): the listener, the client certificate's check (`identify`, `admission`), the streamed TLS round.
# =============================================================================

from http_core.codec.types import HttpMethod, HttpRequest, HttpResponse
from http_server.file_body import FileBody
from log import ArgStr, Field, error, warn

from hostkeeper_coordinator_enrollment.identity import Admission
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_keep import xcode_keep_of
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import PREFIX, XcodeStore
from hostkeeper_coordinator_xcode.xcode_upload import (
    FORBIDDEN,
    NOT_FOUND,
    NOT_PUT,
    STORE_FAILED,
    Refusal,
    refusal_reply,
)
from hostkeeper_release.grammar import is_sha256

comptime _MODULE = "hostkeeper_coordinator_xcode.xcode_get"

comptime DENIED = Refusal(403, "denied")
"""A host an operator denied, or that is retiring."""

comptime CONTENT_TYPE: StaticString = "application/octet-stream"
"""What an archive is served as."""


struct XcodeServed(Movable):
    """What the route answers: the response head, and the file whose bytes follow it (none for a refusal, a 416 and an empty file)."""

    var response: HttpResponse
    """The answer's head, and the whole of it for a refusal."""
    var body: Optional[FileBody]
    """The open archive, narrowed to the bytes the head promises."""

    def __init__(out self, var response: HttpResponse, var body: Optional[FileBody]):
        self.response = response^
        self.body = body^


def _refused(refusal: Refusal) -> XcodeServed:
    return XcodeServed(refusal_reply(refusal), Optional[FileBody]())


def xcode_get[
    B: Backend, E: EnrolledHosts, K: KnownReleases, H: XcodeHeld, F: StoreFs
](
    core: Core[B], enrolled: E, mut xcode: Xcode[K, H, F], admission: Admission, req: HttpRequest
) -> XcodeServed:
    """Answers the request `req` of the host `admission` names for a path under the Xcode prefix: the archive, or the part of it asked
    for, with its `FileBody`; or a refusal."""
    if not (req.method == HttpMethod.get()):
        return _refused(NOT_PUT)
    if not xcode.store:
        return _refused(NOT_FOUND)
    if admission.kind == Admission.DENIED:
        var node_id = String()
        if admission.identity:
            node_id = admission.identity.value().host_id.as_str()
        warn["refused a read of the Xcode store: the host is denied", _MODULE](Field("node_id", ArgStr(node_id)))
        return _refused(DENIED)
    if admission.kind != Admission.ADMITTED or not admission.identity:
        warn["refused a read of the Xcode store: no certificate that names a host", _MODULE]()
        return _refused(FORBIDDEN)
    var host = admission.identity.value().host_id.as_str()
    if xcode_keep_of(core, enrolled, host) == 0:
        warn["refused a read of the Xcode store: the host's group keeps no Xcode", _MODULE](Field("node_id", ArgStr(host)))
        return _refused(FORBIDDEN)
    if not req.path.startswith(PREFIX):
        return _refused(NOT_FOUND)
    var sha256 = String(req.path[byte = PREFIX.byte_length() :])
    if not is_sha256(sha256):
        return _refused(NOT_FOUND)
    try:
        var held = xcode.store.value().archive(sha256)
        if not held:
            return _refused(NOT_FOUND)
    except why:
        error["the Xcode store could not be read", _MODULE](Field("why", ArgStr(String(why))))
        return _refused(STORE_FAILED)
    return _serve(xcode.store.value(), sha256, req)


def _serve[F: StoreFs](mut store: XcodeStore[F], sha256: String, req: HttpRequest) -> XcodeServed:
    """The answer to a read of the archive `sha256`, whose record the store holds: its file opened and answered by `req`'s range."""
    var path = store.archive_path(sha256)
    try:
        _ = store.fs.stat(path)
    except why:
        if why.is_not_found():
            return _refused(NOT_FOUND)
        error["an Xcode archive could not be opened", _MODULE](Field("why", ArgStr(String(why))), Field("path", ArgStr(path)))
        return _refused(STORE_FAILED)
    var file: FileBody
    try:
        file = FileBody.open(path)
    except why:
        error["an Xcode archive could not be opened", _MODULE](Field("why", ArgStr(String(why))), Field("path", ArgStr(path)))
        return _refused(STORE_FAILED)
    var head = file.answer(req, String('"', sha256, '"'), String(CONTENT_TYPE))
    if file.remaining() == 0:
        return XcodeServed(head^, Optional[FileBody]())
    return XcodeServed(head^, Optional[FileBody](file^))
