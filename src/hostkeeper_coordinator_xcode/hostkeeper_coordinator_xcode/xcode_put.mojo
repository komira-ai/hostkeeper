# =============================================================================
# xcode_put.mojo -- `PUT /v1/xcode/<sha256>?version=<version>&build=<build>`: an operator pushes one Xcode archive into the store.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/xcode_put.rs (the checks, the copy of the body into a file of the store, and the answer);
# the items the upload that resumes shares are xcode_upload.mojo's, and `GET /v1/xcode/<sha256>/upload` and a part of an upload are
# xcode_put_range.mojo's. The route exists only on a coordinator that has the store (`--xcode-dir`); without it the path is a 404.
#
# The request is checked, in this order, before anything is stored; each refusal is the JSON `{"error":"<code>"}` and every one of
# them leaves the store as it was, whatever part of the body had been written:
#
# 1. any method but `PUT`: 405 `method_not_allowed`;
# 2. a client certificate: 403 `forbidden`. No operator credential is a certificate, and a host's never uploads;
# 3. the operator's bearer token: 401 `unauthorized` for none, an unknown one, and CI's. The body is not read before this;
# 4. the path and the query: after the prefix exactly 64 lowercase hex characters, the archive's SHA-256; the query is exactly the
#    keys `version` (dot-separated decimal numbers) and `build` (1 to 32 ASCII letters, digits and dots), each once, and nothing is
#    percent-decoded: 400 `bad_request`;
# 5. a `Content-Length` over the store's `--xcode-max-bytes`: 413 `too_large`, the body unread;
# 6. the release must be one the list the coordinator read last holds, of the channel `release`: 409 `not_listed`; a list that cannot
#    be read: 500 `store_failed`;
# 7. what the store holds: the release, or an archive of these bytes, is 409 `already_held`; another build of the version is 409
#    `xcode_version_taken`, which stands as the alert of that name until the held archive is removed; a store that cannot be read is
#    500 `store_failed`;
# 8. an upload the store would remove at once (`kept`): an older release than those it keeps is 409 `not_kept`, its body unread;
# 9. another upload of the version in progress: 409 `upload_in_progress`.
#
# The body is then streamed into a file of the store, never held whole: a stall, or a body that fails, is 400 `bad_request`, the bytes
# are counted and hashed as they arrive, and more than `--xcode-max-bytes` is 413 `too_large` as soon as the count passes it. A body
# whose SHA-256 is not the path's is 400 `digest_mismatch`. The commit runs under the store's change lock: what the store holds is read
# again, the upload is audited as `xcode_put` by the token's name, with the release, the SHA-256 and the size as its reason, and a
# line that cannot be appended is 503 `audit_unavailable`; only then is the archive committed, whose failure is 500 `store_failed`.
# The store is then pruned, and the answer is 201 with the JSON `{"build":..,"sha256":..,"size":..,"version":..}` (the keys in the
# order `serde_json` writes an object without `preserve_order`).
#
# The upload file is removed when the request ends by any way but the commit. A `Content-Range` makes the request a part of an upload
# that resumes (xcode_put_range.mojo); the checks above run for it as for a whole upload, with the size the range names for 5.
#
# Differences from the Rust:
# - the route is a function over komira's `HttpRequest` and `HttpResponse`: the transport resolves the bearer (`caller`), whether a
#   client certificate came (`client_cert`) and the body (`UploadBody`); the Xcode ids the hosts report installed (`installed`) are
#   the maintenance package's;
# - the version reservation and the upload file end on every way out of `xcode_put` (the Rust's `Reserved` and `Partial` guards);
# - a request dropped while its body streams (the Rust drops the future) has no counterpart: a body that fails ends the request the
#   same way, and its file is removed.
#
# Not here (step H11's): the listener, the bearer's lookup, the body's making from a connection, `ConnectionWaits`.
# =============================================================================

from http_core.codec.types import HttpMethod, HttpRequest, HttpResponse
from log import ArgStr, Field, info

from hostkeeper_coordinator_fleet.caller import Caller, Operator
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_xcode.upload_body import UploadBody
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_put_range import (
    UPLOAD_PATH,
    Range,
    content_range,
    part,
    xcode_upload_query,
)
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_partial import is_writing
from hostkeeper_coordinator_xcode.xcode_store import UploadFile, remove_quietly
from hostkeeper_coordinator_xcode.xcode_upload import (
    BAD_REQUEST,
    DIGEST_MISMATCH,
    Done,
    FORBIDDEN,
    IN_PROGRESS,
    NOT_FOUND,
    NOT_PUT,
    PARTIAL_LOCKED,
    Stop,
    TOO_LARGE,
    Wanted,
    commit,
    declared,
    json_reply,
    listed,
    operator_of,
    receive,
    refusal_reply,
    stays,
    stop_reply,
    store_failed,
    unheld,
    wanted_of,
)
from hostkeeper_coordinator_xcode.xcode_version import XcodeId

comptime _MODULE = "hostkeeper_coordinator_xcode.xcode_put"


def _whole[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, Body: UploadBody
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    installed: List[XcodeId],
    operator: Operator,
    wanted: Wanted,
    mut body: Body,
) raises Stop -> Done:
    """A whole upload, once the version is reserved: the body copied into a new file of the store, hashed, and committed."""
    var made: UploadFile
    try:
        made = xcode.store.value().upload_file(wanted.sha256)
    except why:
        raise store_failed(why)
    var path = made.path.copy()
    var done = Optional[Done]()
    var failure = Optional[Stop]()
    try:
        var hashed = receive(body, made.file, xcode.store.value().max_bytes)
        try:
            made.file.sync()
        except why:
            raise store_failed(why)
        var size = hashed.bytes()
        if hashed^.finish() != wanted.sha256:
            raise Stop.refused(DIGEST_MISMATCH)
        done = Optional[Done](Done.stored(commit(core, xcode, installed, operator, wanted, size, path)))
    except e:
        failure = Optional[Stop](e^)
    # A committed upload is renamed away, so there is nothing to remove then.
    remove_quietly(xcode.store.value().fs, path)
    if failure:
        raise failure.take()
    return done.take()


def _reserved[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, Body: UploadBody
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    installed: List[XcodeId],
    operator: Operator,
    wanted: Wanted,
    part_asked: Optional[Range],
    mut body: Body,
) raises Stop -> Done:
    """What follows the checks, with the version reserved."""
    if part_asked:
        return part(core, xcode, installed, operator, wanted, part_asked.value(), body)
    return _whole(core, xcode, installed, operator, wanted, body)


def _put[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, Body: UploadBody
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    caller: Caller,
    client_cert: Bool,
    installed: List[XcodeId],
    req: HttpRequest,
    mut body: Body,
) raises Stop -> Done:
    """Stores the upload of `req`, or says why not."""
    if not (req.method == HttpMethod.put()):
        raise Stop.refused(NOT_PUT)
    if client_cert:
        raise Stop.refused(FORBIDDEN)
    var operator = operator_of(caller)
    var wanted_release = wanted_of(req)
    if not wanted_release:
        raise Stop.refused(BAD_REQUEST)
    var wanted = wanted_release.take()
    var asked = content_range(req)
    var length = declared(req)
    # A part is judged by the size of the archive it is a part of, and must be as long as its range says.
    var size = length.copy()
    if asked:
        size = Optional[UInt64](asked.value().size)
    if size and size.value() > xcode.store.value().max_bytes:
        raise Stop.refused(TOO_LARGE)
    if asked and (not length or length.value() != asked.value().len()):
        raise Stop.refused(BAD_REQUEST)
    listed(xcode.known, wanted.id)
    unheld(xcode.store.value(), wanted)
    stays(core, xcode.store.value(), installed, wanted)
    var version = wanted.id.version.as_str()
    if not xcode.store.value().reserve(version):
        # A part of an archive that this coordinator is receiving a part of already is the partial upload's lock, not another
        # upload of the version.
        if asked and is_writing(xcode.store.value(), wanted.sha256):
            raise Stop.refused(PARTIAL_LOCKED)
        raise Stop.refused(IN_PROGRESS)
    var done = Optional[Done]()
    var failure = Optional[Stop]()
    try:
        done = Optional[Done](_reserved(core, xcode, installed, operator, wanted, asked, body))
    except e:
        failure = Optional[Stop](e^)
    xcode.store.value().release(version)
    if failure:
        raise failure.take()
    return done.take()


def xcode_put[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs, Body: UploadBody
](
    core: Core[B],
    mut xcode: Xcode[K, H, F],
    caller: Caller,
    client_cert: Bool,
    installed: List[XcodeId],
    req: HttpRequest,
    mut body: Body,
) -> HttpResponse:
    """Answers the request `req` to upload an archive to the store of `xcode`, or, for a `GET` of `/v1/xcode/<sha256>/upload`, what the
    store holds of it. `caller` is the bearer the transport resolved, `client_cert` whether a client certificate came, `installed`
    the Xcode ids the hosts report installed. 201 with the archive, 202 with the bytes held after a part, 200 for the query, or the
    refusal: a coordinator with no store answers 404 `not_found`."""
    if not xcode.store:
        return refusal_reply(NOT_FOUND)
    if req.method == HttpMethod.get() and req.path.endswith(UPLOAD_PATH):
        return xcode_upload_query(xcode, caller, client_cert, req)
    try:
        var done = _put(core, xcode, caller, client_cert, installed, req, body)
        if done.kind == Done.DUE:
            return json_reply(202, String('{"received":', done.received, "}"))
        var archive = done.archive.take()
        info["an Xcode archive was stored", _MODULE](
            Field("version", ArgStr(archive.id.version.as_str())),
            Field("build", ArgStr(archive.id.build.copy())),
            Field("sha256", ArgStr(archive.sha256.copy())),
            Field("size", ArgStr(String(archive.size))),
            Field("by", ArgStr(archive.by.copy())),
        )
        return json_reply(
            201,
            String(
                '{"build":"',
                archive.id.build,
                '","sha256":"',
                archive.sha256,
                '","size":',
                archive.size,
                ',"version":"',
                archive.id.version,
                '"}',
            ),
        )
    except stop:
        return stop_reply(stop)
