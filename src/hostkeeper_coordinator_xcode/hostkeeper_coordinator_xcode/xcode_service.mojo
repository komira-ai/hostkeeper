# =============================================================================
# xcode_service.mojo -- the operator's side of the Xcode store: `Xcode.List` and `Xcode.Remove` of `hostkeeper.operator.v1`.
# =============================================================================
#
# Ports `subject_of`, `archive_proto`, `upload_proto`, `xcode_list`, `xcode_remove`, `xcode_remove_upload` and `xcode_taken` of
# crates/hostkeeper-coordinator/src/xcode_service.rs (docs/design/maintenance-updates.md, sections 2.2 and 4.2). The upload is
# xcode_put and the read a Mac makes xcode_get; the prune and the lapse are xcode_keep.mojo's.
#
# Both calls take the operator token only: a CI token is `forbidden`, and no token, or any other, `unauthorized`. `List` reads and
# writes no audit entry; without a store (`--xcode-dir`) it answers `configured` false. `Remove` is audited as `xcode_remove`, the entry
# written before the files are removed, so that a removal whose audit line cannot be appended is refused `audit_unavailable` and not
# made. The SHA-256 of an upload the store holds only in part is removed the same way, audited `xcode_partial_remove`, and refused
# `partial_locked` while a writer holds its lock; `List` answers such uploads, the one written longest ago first.
#
# Differences from the Rust:
# - a call is a free function over the `Core` and the `Xcode`, and its refusal is raised as an `XcodeRefused` holding the number of the
#   `XcodeRefusal`, as the groups' operator calls raise theirs;
# - the change lock of the store (`changing`, `done_changing`) is taken and ended by the call on every way out;
# - the log lines are not read by the tests (the logger has no capture here): the refusals are.
#
# Not here: `version_taken` (it builds the alert `xcode_version_taken`: the alerts package's xcode_alerts.mojo). `xcode_remove`'s gRPC
# transport is step H11's.
# =============================================================================

from log import ArgStr, Field, error, info

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.xcode import (
    ListXcodeRequest,
    ListXcodeResponse,
    RemoveXcodeRequest,
    RemoveXcodeResponse,
    XcodeArchive,
    XcodeRefusal,
    XcodeReleaseWaiting,
    XcodeUpload,
)
from hostkeeper_release.grammar import is_sha256

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of, valid_reason
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.audit_actions import XCODE_PARTIAL_REMOVE, XCODE_REMOVE, about
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_keep import xcode_keep_largest
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_partial import (
    LockError,
    Upload,
    UploadLock,
    lock_upload,
    remove_upload,
    upload,
    uploads,
)
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive, StoreError, Taken, XcodeStore

comptime _R = XcodeRefusal


struct XcodeRefused(Copyable, Movable, Writable):
    """Why an `Xcode` call refused: the number of the `XcodeRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def refusal(self) -> XcodeRefusal:
        """The refusal the call answers."""
        return XcodeRefusal(self.number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("xcode refusal ", self.number)


def _operator(caller: Caller) raises XcodeRefused -> Operator:
    """The operator the call is made by: `forbidden` for a CI token, `unauthorized` for none."""
    try:
        return caller.operator()
    except denied:
        raise XcodeRefused(refusal_of[XcodeRefusal](denied).value)


def ops_refusal(why: OpsError) -> XcodeRefused:
    """The refusal for a change that was not written: `audit_unavailable` when its audit line could not be appended, `store_failed`
    for any other failure (`From<OpsError>`); logged."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return XcodeRefused(_R.XCODE_REFUSAL_AUDIT_UNAVAILABLE)
    return XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)


def subject_of(archive: Archive) -> String:
    """`archive` as the audit says it concerned: `Xcode 27.2 (27B52) <sha256>`."""
    return "Xcode " + String(archive.id.version) + " (" + archive.id.build + ") " + archive.sha256


def archive_proto(archive: Archive) -> XcodeArchive:
    """`archive` as `Xcode.List` says it."""
    return XcodeArchive(
        archive.sha256.copy(),
        archive.id.version.as_str(),
        archive.id.build.copy(),
        archive.size,
        archive.by.copy(),
        archive.at_unix,
    )


def upload_proto(upload: Upload) -> XcodeUpload:
    """`upload` as `Xcode.List` says it."""
    return XcodeUpload(
        upload.sha256.copy(),
        upload.record.version.copy(),
        upload.record.build.copy(),
        upload.received,
        upload.record.size,
        upload.record.by.copy(),
        upload.last_write_unix,
    )


def xcode_list[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](core: Core[B], mut xcode: Xcode[K, H, F], caller: Caller, request: ListXcodeRequest) raises XcodeRefused -> ListXcodeResponse:
    """`Xcode.List`: the archives the store holds, newest release first, with the release the alert `xcode_release_waiting` names,
    how many releases the store keeps and the largest archive it takes. Without a store the answer is `configured` false, with no
    archive. Raises `unauthorized`, `forbidden`, `store_failed` (the store's directory could not be read)."""
    _ = _operator(caller)
    var waiting = Optional[XcodeReleaseWaiting]()
    var release = xcode.release_waiting()
    if release:
        waiting = Optional[XcodeReleaseWaiting](
            XcodeReleaseWaiting(
                release.value().id.version.as_str(), release.value().id.build.copy(), release.value().requires_macos.copy()
            )
        )
    if not xcode.store:
        return ListXcodeResponse(False, List[XcodeArchive](), waiting^, 0, 0, List[XcodeUpload]())
    var archives: List[Archive]
    try:
        archives = xcode.store.value().archives()
    except why:
        error["the Xcode store could not be listed", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    var held: List[Upload]
    try:
        held = uploads(xcode.store.value())
    except why:
        error["the uploads in progress of the Xcode store could not be listed", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    var listed = List[XcodeArchive]()
    for i in range(len(archives)):
        listed.append(archive_proto(archives[i]))
    var partial = List[XcodeUpload]()
    for i in range(len(held)):
        partial.append(upload_proto(held[i]))
    var keep = xcode_keep_largest(core)
    if keep < 1:
        keep = 1
    return ListXcodeResponse(True, listed^, waiting^, keep, xcode.store.value().max_bytes, partial^)


def xcode_remove[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](
    core: Core[B], mut xcode: Xcode[K, H, F], caller: Caller, request: RemoveXcodeRequest
) raises XcodeRefused -> RemoveXcodeResponse:
    """`Xcode.Remove`: removes the archive `sha256` and its record, and with them the refusal of a second build of its version; or,
    when the store holds no archive of it, the partial upload of it. One `xcode_remove` entry, by the operator, with the operator's
    reason and the release and archive as its subject, is appended before any file is removed. Raises `unauthorized`, `forbidden`,
    `invalid_request` (not 64 lowercase hex characters, or a reason that is not 1 to 256 bytes with no control character),
    `no_store`, `unknown_archive`, `store_failed`, `audit_unavailable`, `partial_locked` (a partial upload of the SHA-256 whose lock
    is fresh)."""
    var by = _operator(caller)
    if not is_sha256(request.sha256):
        raise XcodeRefused(_R.XCODE_REFUSAL_INVALID_REQUEST)
    var reason = valid_reason(request.reason)
    if not reason:
        raise XcodeRefused(_R.XCODE_REFUSAL_INVALID_REQUEST)
    if not xcode.store:
        raise XcodeRefused(_R.XCODE_REFUSAL_NO_STORE)
    _ = xcode.store.value().changing()
    var answered = Optional[RemoveXcodeResponse]()
    var refused = Optional[XcodeRefused]()
    try:
        answered = Optional[RemoveXcodeResponse](
            _remove_held(core, xcode.store.value(), by, request.sha256, reason.take())
        )
    except e:
        refused = Optional[XcodeRefused](e^)
    xcode.store.value().done_changing()
    if refused:
        raise refused.take()
    return answered.take()


def _remove_held[
    B: Backend, F: StoreFs
](core: Core[B], mut store: XcodeStore[F], by: Operator, sha256: String, var reason: String) raises XcodeRefused -> RemoveXcodeResponse:
    """The body of `xcode_remove`, under the store's change lock."""
    var held: Optional[Archive]
    try:
        held = store.archive(sha256)
    except why:
        error["an Xcode archive's record could not be read", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    if not held:
        return _remove_upload(core, store, by, sha256, reason^)
    var archive = held.take()
    var entry = about(by, String(XCODE_REMOVE), subject_of(archive))
    entry.reason = Optional[String](reason^)
    var done: ProtoEntry
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        done = entry_proto(core.ops.land(open^, entry^))
    except failed:
        raise ops_refusal(failed)
    try:
        store.remove(archive)
    except why:
        error["an Xcode archive could not be removed", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    info["an Xcode archive was removed", "hostkeeper_coordinator_xcode.xcode_service"](
        Field("version", ArgStr(archive.id.version.as_str())),
        Field("build", ArgStr(archive.id.build.copy())),
        Field("sha256", ArgStr(archive.sha256.copy())),
    )
    return RemoveXcodeResponse(Optional[ProtoEntry](done^))


def _remove_upload[
    B: Backend, F: StoreFs
](
    core: Core[B], mut store: XcodeStore[F], by: Operator, sha256: String, var reason: String
) raises XcodeRefused -> RemoveXcodeResponse:
    """`Xcode.Remove` of a SHA-256 the store holds no archive of: when it holds a partial upload of it, that is removed, after the
    entry `xcode_partial_remove` is appended, under the upload's lock (a fresh lock another writer holds is `partial_locked`); else it
    is `unknown_archive`. The caller holds the store's change lock."""
    var found: Optional[Upload]
    try:
        found = upload(store, sha256)
    except why:
        error["a partial Xcode upload's record could not be read", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    if not found:
        raise XcodeRefused(_R.XCODE_REFUSAL_UNKNOWN_ARCHIVE)
    var partial = found.take()
    var lock = Optional[UploadLock]()
    try:
        lock = Optional[UploadLock](lock_upload(store, sha256))
    except locked:
        if locked.kind == LockError.HELD:
            raise XcodeRefused(_R.XCODE_REFUSAL_PARTIAL_LOCKED)
        error["a partial Xcode upload could not be locked", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(locked))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    var answered = Optional[RemoveXcodeResponse]()
    var refused = Optional[XcodeRefused]()
    try:
        answered = Optional[RemoveXcodeResponse](_remove_locked(core, store, by, partial, reason^))
    except e:
        refused = Optional[XcodeRefused](e^)
    var held_lock = lock.take()
    held_lock^.release(store)
    if refused:
        raise refused.take()
    return answered.take()


def _remove_locked[
    B: Backend, F: StoreFs
](
    core: Core[B], mut store: XcodeStore[F], by: Operator, partial: Upload, var reason: String
) raises XcodeRefused -> RemoveXcodeResponse:
    """The removal of the partial upload `partial`, under its lock: the entry first, then the files."""
    var subject = "Xcode " + partial.record.version + " (" + partial.record.build + ") " + partial.sha256
    var entry = about(by, String(XCODE_PARTIAL_REMOVE), subject)
    entry.reason = Optional[String](reason^)
    var done: ProtoEntry
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        done = entry_proto(core.ops.land(open^, entry^))
    except failed:
        raise ops_refusal(failed)
    try:
        remove_upload(store, partial.sha256)
    except why:
        error["a partial Xcode upload could not be removed", "hostkeeper_coordinator_xcode.xcode_service"](Field("why", ArgStr(String(why))))
        raise XcodeRefused(_R.XCODE_REFUSAL_STORE_FAILED)
    info["a partial Xcode upload was removed", "hostkeeper_coordinator_xcode.xcode_service"](
        Field("version", ArgStr(partial.record.version.copy())),
        Field("build", ArgStr(partial.record.build.copy())),
        Field("sha256", ArgStr(partial.sha256.copy())),
    )
    return RemoveXcodeResponse(Optional[ProtoEntry](done^))


def xcode_taken[K: KnownReleases, H: XcodeHeld, F: StoreFs](xcode: Xcode[K, H, F]) -> List[Taken]:
    """The refusals of a second build under a version the store holds that stand (`XcodeStore.taken`); none without a store."""
    if not xcode.store:
        return List[Taken]()
    return xcode.store.value().taken()
