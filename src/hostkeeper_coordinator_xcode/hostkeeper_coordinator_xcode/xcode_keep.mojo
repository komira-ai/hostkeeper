# =============================================================================
# xcode_keep.mojo -- how many Xcode releases the groups keep, the prune of the store to them, and the lapse of the partial uploads.
# =============================================================================
#
# Ports `xcode_keep_largest`, `xcode_keep_of`, `prune_xcode_store`, `lapse_xcode_uploads` of crates/hostkeeper-coordinator/src/
# xcode_service.rs and the `membership_of` of group_scope.rs that `xcode_keep_of` reads the host's group with. The store keeps as many
# of the newest releases as the largest `xcode_keep` of any group (at least one) and each release a host reports installed (`kept`);
# the rest is removed after each stored upload and by the daily job `xcode-feed`, each removal an `xcode_remove` entry by `coordinator`.
# The same job removes the partial uploads and upload files not written for 24 hours, each removal a log line and no audit entry.
#
# Differences from the Rust:
# - `xcodes_installed` (the Xcode ids the hosts report installed, read from each kept report of the fleet) is the maintenance package's
#   (maintenance_xcode.mojo): the installed ids are a parameter of `prune_xcode_store`.
# - `membership_of` reads the host's group through the groups' `EnrolledHosts` (the enrollment store's view of a host), and is here for
#   `xcode_keep_of` alone (`Coordinator::membership_of` is part of the groups' seams).
# - `prune_xcode_store` answers the SHA-256 of the archives it removed and `lapse_xcode_uploads` the names it removed, where the Rust
#   answers nothing: the logs are not read by the tests (the logger has no capture here).
# =============================================================================

from log import ArgStr, Field, error, info

from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.seams import EnrolledHost, EnrolledHosts
from hostkeeper_coordinator_store.audit import Named
from hostkeeper_coordinator_store.audit_actions import XCODE_REMOVE, about
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_partial import lapse
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive, XcodeStore, kept
from hostkeeper_coordinator_xcode.xcode_version import XcodeId



def xcode_keep_largest[B: Backend](core: Core[B]) -> UInt32:
    """The most Xcode releases any group keeps (`xcode_keep` of its maintenance table); 0 when no group keeps any."""
    var groups = core.desired.held_copy().host_groups.groups.copy()
    var most: UInt32 = 0
    for i in range(len(groups)):
        var keep = groups.value_at(i).policy.maintenance.xcode_keep
        if keep > most:
            most = keep
    return most


def membership_of[E: EnrolledHosts](enrolled: E, host: String) -> Optional[Tuple[GroupName, Bool]]:
    """The group the enrollment store records for the host `host`, and whether the host is moving into it: none for a host in none,
    a host never enrolled, a coordinator without enrollment and a record that cannot be read (logged)."""
    var found: Optional[EnrolledHost]
    try:
        found = enrolled.enrolled_host(host)
    except why:
        error["cannot read an enrolled host's group: it is in none", "hostkeeper_coordinator_xcode.xcode_keep"](
            Field("why", ArgStr(String(why))), Field("node_id", ArgStr(host.copy()))
        )
        return Optional[Tuple[GroupName, Bool]]()
    if not found or found.value().host_group == "":
        return Optional[Tuple[GroupName, Bool]]()
    try:
        var name = GroupName.parse(found.value().host_group)
        return Optional[Tuple[GroupName, Bool]]((name^, Bool(found.value().moving_from)))
    except _:
        return Optional[Tuple[GroupName, Bool]]()


def xcode_keep_of[B: Backend, E: EnrolledHosts](core: Core[B], enrolled: E, host: String) -> UInt32:
    """How many Xcode releases the group of `host` keeps; 0 for a host in no group, and on a coordinator without groups."""
    var member = membership_of(enrolled, host)
    if not member:
        return 0
    var groups = core.desired.held_copy().host_groups.groups.copy()
    var group = groups.get(member.value()[0].as_str())
    if not group:
        return 0
    return group.value().policy.maintenance.xcode_keep


def _prune[
    B: Backend, F: StoreFs
](core: Core[B], mut store: XcodeStore[F], keep: UInt32, installed: List[XcodeId]) -> List[String]:
    """The body of `prune_xcode_store`, under the store's change lock."""
    var removed = List[String]()
    var archives: List[Archive]
    try:
        archives = store.archives()
    except why:
        error["the Xcode store could not be listed to prune it", "hostkeeper_coordinator_xcode.xcode_keep"](Field("why", ArgStr(String(why))))
        return removed^
    var plan = kept(archives, keep, installed)
    for i in range(len(plan.goes)):
        var archive = plan.goes[i].copy()
        var subject = "Xcode " + String(archive.id.version) + " (" + archive.id.build + ") " + archive.sha256
        var entry = about(Named(String(COORDINATOR)), String(XCODE_REMOVE), subject)
        entry.reason = Optional[String](
            "pruned: Xcode " + String(archive.id.version) + " (" + archive.id.build + "), sha256 " + archive.sha256
        )
        try:
            var open = core.ops.open_change(Write.BEFORE_MEMORY)
            _ = core.ops.land(open^, entry^)
        except why:
            error["a pruned Xcode archive could not be audited: it stays", "hostkeeper_coordinator_xcode.xcode_keep"](
                Field("why", ArgStr(String(why))), Field("sha256", ArgStr(archive.sha256.copy()))
            )
            continue
        try:
            store.remove(archive)
            removed.append(archive.sha256.copy())
            info["an Xcode archive was pruned", "hostkeeper_coordinator_xcode.xcode_keep"](
                Field("version", ArgStr(archive.id.version.as_str())),
                Field("build", ArgStr(archive.id.build.copy())),
                Field("sha256", ArgStr(archive.sha256.copy())),
            )
        except why:
            error["a pruned Xcode archive could not be removed", "hostkeeper_coordinator_xcode.xcode_keep"](
                Field("why", ArgStr(String(why))), Field("sha256", ArgStr(archive.sha256.copy()))
            )
    return removed^


def prune_xcode_store[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](core: Core[B], mut xcode: Xcode[K, H, F], installed: List[XcodeId]) -> List[String]:
    """Removes from the store the archives it no longer keeps (`kept`: the newest `xcode_keep_largest` releases, at least one, and
    each of `installed`). Each removal is audited first, as `xcode_remove` by `coordinator`, and then made; one that cannot be
    audited or made is a log line and the archive stays for the next run. Answers the SHA-256 of each archive removed. Without a store
    it does nothing."""
    if not xcode.store:
        return List[String]()
    var keep = xcode_keep_largest(core)
    _ = xcode.store.value().changing()
    var removed = _prune(core, xcode.store.value(), keep, installed)
    xcode.store.value().done_changing()
    return removed^


def lapse_xcode_uploads[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](core: Core[B], mut xcode: Xcode[K, H, F]) -> List[String]:
    """Removes from the store's directory the upload files and partial uploads not written for 24 hours, by the clock of the audit
    (`lapse`). Each removal is a log line, and none is audited, since nothing of it was ever stored. A failure is a log line, and the
    next run tries again. Answers the names removed. Without a store it does nothing."""
    if not xcode.store:
        return List[String]()
    try:
        return lapse(xcode.store.value(), core.ops.unix_now())
    except why:
        error["the lapsed uploads of the Xcode store could not be removed", "hostkeeper_coordinator_xcode.xcode_keep"](Field("why", ArgStr(String(why))))
        return List[String]()
