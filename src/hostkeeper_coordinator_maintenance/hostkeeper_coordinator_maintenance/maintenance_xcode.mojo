# =============================================================================
# maintenance_xcode.mojo -- whether `xcode` is due on a Mac, and what a `maintain` with `xcode` carries.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_xcode.rs (docs/design/maintenance-updates.md, sections 1, 1.1, 2.4, 5.1 and 6).
# A daemon lists no `xcode` item: it reports the Xcodes installed (`MaintenanceReport.xcodes`) and the coordinator decides, from
# them, the group's `xcode_keep` and `xcode_default`, and what its Xcode store holds (`Plan`).
#
# - Kept: the newest `xcode_keep` releases the store holds, newest first; none when the group's `xcode_keep` is 0 or the store holds
#   none. The default: `latest` is the newest kept release; a version is the kept release of that version, and a version no kept
#   release has is none (`xcode-select` is left as it is).
# - Installed: a kept release counts as installed only in its own directory (`Xcode-<version>.app`, not `foreign`) with its build.
# - Due on a Mac (its last heartbeat names `darwin-arm64`) whose report the coordinator keeps, when a kept release is not installed,
#   or `xcode-select` does not name the installed default: the item goes from the version `xcode-select` names (empty: none) to the
#   newest kept release missing, else to the default, its label the build.
# - Removed: each version installed in its own directory that is older than every kept release.
#
# `show_xcode_due` adds the item to the report `Hosts.List` and `Hosts.Get` show, `xcode_due_hosts` lists the Macs it is due on (the
# alert `updates_due` counts them), `check_order` is what the `maintain` of a probe turn that checks one archive carries, and
# `require_archive` holds the archive a run of `probe` names when it is scheduled. A store that cannot be read makes nothing due and
# is logged (`xcode_archives` answers none).
#
# Differences from the Rust:
# - The decision's node has no `maintenance` report: `due_of` takes the host's kept report beside its node, and the functions that
#   read every node (`xcodes_installed`, `xcode_due_hosts`, `show_xcode_due`) take the fleet and the `KeptReports`.
# - `xcode_archives` and what calls it take the `Xcode` (the coordinator's own is not a struct here), and the group's maintenance
#   table is read from a `SMap` of the tables by the group's name (`maintenance_tables.group_tables`).
# - `XcodeOrder` is written here: the generated `Maintain` carries its three fields flat (`xcodes`, `xcode_remove`, `xcode_default`).
# - `xcodes_installed` answers the ids the Xcode prune takes as a parameter (`prune_xcode_store`), sorted and without repeats.
# - `require_archive` raises `ArchiveRefused` with the `MaintenanceRefusal` where the Rust answers `Err`.
# - `xcode_due_hosts` reads each host's group through the groups' `EnrolledHosts`, as `xcode_keep_of` does.
# Not here: `Maintenance.Schedule` and the heartbeat turn, which call these (maintenance_schedule.mojo and service_maintain.mojo).
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.agent_maintenance import DueItem, InstalledXcode, MaintenanceKind, MaintenanceReport, XcodeEntry
from hostkeeper_proto.operator import Host
from hostkeeper_proto.operator_maintenance import MaintenanceRefusal

from hostkeeper_wire import HostId, Platform

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_groups.seams import EnrolledHosts

from hostkeeper_coordinator_store.policy_maintenance import Maintenance, XcodeDefault

from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_keep import membership_of
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive
from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeVersion

from hostkeeper_daemon_maintenance.report_bounds import MAX_DUE

from hostkeeper_coordinator_maintenance.maintenance import Kept, KeptReports
from hostkeeper_coordinator_maintenance.maintenance_tables import table_of


struct XcodeOrder(Copyable, Movable):
    """What a `maintain` with `xcode` carries: the entries to have, the versions to remove and the default."""

    var entries: List[XcodeEntry]
    """The releases to have, newest first."""
    var remove: List[String]
    """The versions to remove."""
    var default: Optional[String]
    """The version `xcode-select` is to name; none: leave it."""

    def __init__(out self, var entries: List[XcodeEntry], var remove: List[String], var default: Optional[String]):
        self.entries = entries^
        self.remove = remove^
        self.default = default^


struct Plan(Copyable, Movable):
    """What a group's Xcode settings and the store make of one Mac."""

    var kept: List[Archive]
    """The kept releases, newest first; empty: Xcode is left alone."""
    var default: Optional[Archive]
    """The kept release `xcode-select` is to name; none: leave it."""
    var remove: List[String]
    """The versions to remove, oldest first."""
    var due: Optional[DueItem]
    """The due item; none: nothing of Xcode is due."""

    def __init__(out self):
        """The plan of a group that leaves Xcode alone: nothing kept, removed or due."""
        self.kept = List[Archive]()
        self.default = Optional[Archive]()
        self.remove = List[String]()
        self.due = Optional[DueItem]()

    def is_empty(self) -> Bool:
        """Whether this is `Plan::default()`: nothing kept, no default, nothing to remove, nothing due."""
        return len(self.kept) == 0 and not self.default and len(self.remove) == 0 and not self.due

    def order(self) -> Optional[XcodeOrder]:
        """What a `maintain` with `xcode` carries of the plan; none when it keeps no release."""
        if len(self.kept) == 0:
            return Optional[XcodeOrder]()
        var entries = List[XcodeEntry]()
        for i in range(len(self.kept)):
            entries.append(entry_of(self.kept[i]))
        var default = Optional[String]()
        if self.default:
            default = Optional[String](self.default.value().id.version.as_str())
        return Optional[XcodeOrder](XcodeOrder(entries^, self.remove.copy(), default^))


def entry_of(archive: Archive) -> XcodeEntry:
    """`archive` as a `maintain` names it: version, build, size and SHA-256."""
    return XcodeEntry(archive.id.version.as_str(), archive.id.build.copy(), archive.size, archive.sha256.copy())


def _is_installed(installed: InstalledXcode, archive: Archive) -> Bool:
    """Whether `installed` is `archive` in its own directory."""
    return (
        not installed.foreign
        and installed.version == archive.id.version.as_str()
        and installed.build == archive.id.build
    )


def _before(a: Archive, b: Archive) -> Bool:
    """Whether `a` is listed before `b`: the newer release first, then by digest."""
    var by_id = a.id.compare(b.id)
    if by_id != 0:
        return by_id > 0
    return a.sha256 < b.sha256


def _newest_first(archives: List[Archive]) -> List[Archive]:
    var out = List[Archive]()
    for i in range(len(archives)):
        var at = len(out)
        while at > 0 and _before(archives[i], out[at - 1]):
            at -= 1
        out.insert(at, archives[i].copy())
    return out^


def plan(table: Maintenance, archives: List[Archive], installed: List[InstalledXcode]) -> Plan:
    """The plan of a Mac that reports `installed`, in a group whose maintenance table is `table`, by the store's `archives` (in
    any order): as the module says."""
    var newest_first = _newest_first(archives)
    var keep = Int(table.xcode_keep)
    var kept = List[Archive]()
    for i in range(min(keep, len(newest_first))):
        kept.append(newest_first[i].copy())
    if len(kept) == 0:
        return Plan()
    var oldest = kept[len(kept) - 1].copy()
    var default = Optional[Archive]()
    if table.xcode_default.kind == XcodeDefault.LATEST:
        default = Optional[Archive](kept[0].copy())
    else:
        for i in range(len(kept)):
            if kept[i].id.version.as_str() == table.xcode_default.text:
                default = Optional[Archive](kept[i].copy())
                break
    var older = List[XcodeVersion]()
    for i in range(len(installed)):
        if installed[i].foreign:
            continue
        try:
            var version = XcodeVersion.parse(installed[i].version)
            if version < oldest.id.version:
                var at = len(older)
                while at > 0 and version < older[at - 1]:
                    at -= 1
                if at > 0 and older[at - 1].compare(version) == 0:
                    continue
                older.insert(at, version^)
        except _:
            pass
    var remove = List[String]()
    for i in range(len(older)):
        remove.append(older[i].as_str())
    var selected = String()
    for i in range(len(installed)):
        if installed[i].selected:
            selected = installed[i].version.copy()
            break
    var due_archive = Optional[Archive]()
    for i in range(len(kept)):
        var present = False
        for j in range(len(installed)):
            if _is_installed(installed[j], kept[i]):
                present = True
                break
        if not present:
            due_archive = Optional[Archive](kept[i].copy())
            break
    if not due_archive and default:
        var selected_default = False
        for j in range(len(installed)):
            if installed[j].selected and _is_installed(installed[j], default.value()):
                selected_default = True
                break
        if not selected_default:
            due_archive = Optional[Archive](default.value().copy())
    var out = Plan()
    out.kept = kept^
    out.default = default^
    out.remove = remove^
    if due_archive:
        var archive = due_archive.take()
        out.due = Optional[DueItem](
            DueItem(
                MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE),
                selected,
                archive.id.version.as_str(),
                False,
                archive.id.build.copy(),
                False,
            )
        )
    return out^


def check_order(archive: Archive) -> XcodeOrder:
    """What the `maintain` of a probe turn that checks `archive` carries: that one entry, no version to remove and no default."""
    var entries = List[XcodeEntry]()
    entries.append(entry_of(archive))
    return XcodeOrder(entries^, List[String](), Optional[String]())


def due_of(node: Node, kept: Optional[Kept], table: Maintenance, archives: List[Archive]) -> Optional[DueItem]:
    """The `xcode` item due on the host of `node` (whose kept report is `kept`) of a group whose maintenance table is `table`, by
    the store's `archives`: none but on a Mac whose report the coordinator keeps."""
    if node.platform != Platform.DARWIN_ARM64:
        return Optional[DueItem]()
    if not kept:
        return Optional[DueItem]()
    return plan(table, archives, kept.value().report.xcodes).due.copy()


def add_due(mut report: MaintenanceReport, var due: DueItem):
    """`report` with the item `due` added: listed while the report lists fewer than `MAX_DUE` items, else counted as left out."""
    if len(report.due) < MAX_DUE:
        report.due.append(due^)
    elif report.due_left_out != UInt32.max:
        report.due_left_out += 1


def xcodes_installed(fleet: Fleet, kept: KeptReports) -> List[XcodeId]:
    """The Xcode releases the hosts report installed (`MaintenanceReport.xcodes` of each kept report of the fleet's hosts), which
    the store keeps whatever its groups keep: each by its version and build, in its own directory or not, sorted and without
    repeats; one whose version is not a version number names no release."""
    var out = List[XcodeId]()
    var nodes = fleet.nodes()
    for n in range(len(nodes)):
        var held = kept.get(nodes[n].id)
        if not held:
            continue
        var xcodes = held.value().report.xcodes.copy()
        for i in range(len(xcodes)):
            try:
                var id = XcodeId(XcodeVersion.parse(xcodes[i].version), xcodes[i].build)
                var at = len(out)
                var present = False
                while at > 0:
                    var by = id.compare(out[at - 1])
                    if by == 0:
                        present = True
                        break
                    if by > 0:
                        break
                    at -= 1
                if not present:
                    out.insert(at, id^)
            except _:
                pass
    return out^


def xcode_archives[
    K: KnownReleases, H: XcodeHeld, F: StoreFs
](mut xcode: Xcode[K, H, F]) -> Optional[List[Archive]]:
    """What the Xcode store holds, in any order: nothing without a store; none, logged, when it cannot be read."""
    if not xcode.store:
        return Optional[List[Archive]](List[Archive]())
    try:
        return Optional[List[Archive]](xcode.store.value().archives())
    except why:
        warn[
            "the Xcode store cannot be read: no Mac is shown due an Xcode, and no turn with xcode or with an archive to check starts",
            "hostkeeper_coordinator_maintenance.maintenance_xcode",
        ](Field("why", ArgStr(String(why))))
        return Optional[List[Archive]]()


struct ArchiveRefused(Copyable, Equatable, Movable, Writable):
    """Why `require_archive` refuses: the `MaintenanceRefusal` the operator is answered with."""

    var refusal: Int
    """The number of the `MaintenanceRefusal`."""

    def __init__(out self, refusal: Int):
        self.refusal = refusal

    def __eq__(self, other: Self) -> Bool:
        return self.refusal == other.refusal

    def __ne__(self, other: Self) -> Bool:
        return self.refusal != other.refusal

    def write_to(self, mut writer: Some[Writer]):
        writer.write("ArchiveRefused(", self.refusal, ")")


def require_archive[
    K: KnownReleases, H: XcodeHeld, F: StoreFs
](mut xcode: Xcode[K, H, F], sha256: String) raises ArchiveRefused:
    """Whether the Xcode store holds the archive `sha256`, for a run of `probe` that names it (`Maintenance.Schedule`'s
    `xcode_sha256`). Raises `invalid_request` when the store does not hold it, or the coordinator has no store, and `store_failed`
    when the store cannot be read (`xcode_archives` logs it)."""
    var archives = xcode_archives(xcode)
    if not archives:
        raise ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_STORE_FAILED)
    var held = archives.value().copy()
    for i in range(len(held)):
        if held[i].sha256 == sha256:
            return
    raise ArchiveRefused(MaintenanceRefusal.MAINTENANCE_REFUSAL_INVALID_REQUEST)


def show_xcode_due[
    K: KnownReleases, H: XcodeHeld, F: StoreFs
](
    mut xcode: Xcode[K, H, F],
    fleet: Fleet,
    kept: KeptReports,
    tables: SMap[Maintenance],
    mut hosts: List[Host],
):
    """Adds to each of `hosts` (as `Hosts.List` and `Hosts.Get` made them, their `host_group` named) that is a Mac with a kept
    report its `xcode` item, when one is due (`due_of`), by the maintenance table of its group in `tables`."""
    var any_report = False
    for i in range(len(hosts)):
        if hosts[i].maintenance:
            any_report = True
    if not any_report:
        return
    var archives = xcode_archives(xcode)
    if not archives:
        return
    var held = archives.value().copy()
    for i in range(len(hosts)):
        if not hosts[i].maintenance:
            continue
        var table = table_of(tables, hosts[i].host_group)
        try:
            var id = HostId.parse(hosts[i].node_id)
            var node = fleet.node(id)
            if not node:
                continue
            var due = due_of(node.value(), kept.get(id), table, held)
            if due:
                add_due(hosts[i].maintenance.value(), due.take())
        except _:
            pass


def xcode_due_hosts[
    K: KnownReleases, H: XcodeHeld, F: StoreFs, E: EnrolledHosts
](
    mut xcode: Xcode[K, H, F], enrolled: E, fleet: Fleet, kept: KeptReports, tables: SMap[Maintenance]
) -> List[HostId]:
    """The hosts `xcode` is due on (`due_of`), each read in the group the enrollment store records for it, in id order: none while
    the coordinator holds no host group (`tables` is empty), as no group then keeps an Xcode."""
    var out = List[HostId]()
    if len(tables) == 0:
        return out^
    var archives = xcode_archives(xcode)
    if not archives:
        return out^
    var held = archives.value().copy()
    var nodes = fleet.nodes()
    for n in range(len(nodes)):
        if nodes[n].node.platform != Platform.DARWIN_ARM64:
            continue
        var report = kept.get(nodes[n].id)
        if not report:
            continue
        var group = String()
        var member = membership_of(enrolled, nodes[n].id.as_str())
        if member:
            group = member.value()[0].as_str()
        var due = due_of(nodes[n].node, report, table_of(tables, group), held)
        if due:
            out.append(nodes[n].id.copy())
    return out^
