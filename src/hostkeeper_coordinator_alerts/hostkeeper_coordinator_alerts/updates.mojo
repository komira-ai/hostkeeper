# =============================================================================
# updates.mojo -- the alert `updates_due`: the hosts whose last maintenance report has something due, counted by host group.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_updates.rs (docs/design/maintenance-updates.md, section 4): `Due`, `updates_due`,
# `due_facts` and `groups_of_reports` (with `is_due`).
#
# A host counts while the report the coordinator keeps for it (which only a daemon that announces `maintenance-v1` has) lists a due item
# that counts as due in its group (`counts_as_due`: a major upgrade of macOS only in a group whose `macos_major` is true) or says some
# were left out, or while the coordinator finds `xcode` due on it (`Due.xcode`). One alert stands for each host group that has such
# hosts (and one for those in no group), and it ends when the beats of its hosts report nothing due. A report that is stale still counts
# what it lists.
#
# The groups are read from the enrollment store before the fleet is, for every host with a kept report: a host whose first report came
# in between the two reads is not in them, and is counted at the next observation rather than in no group.
#
# Differences from the Rust: the decision's `Node` has no kept report, so `Due` holds the reports the maintenance package keeps
# (`Due.kept`) and `updates_due` reads each host's from it; `due_facts` takes the parts it reads (the core, the enrollment, the Xcode
# and the kept reports) where the Rust reads the `Coordinator`'s.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap, SSet

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_keep import membership_of
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode

from hostkeeper_coordinator_maintenance.maintenance import Kept, KeptReports
from hostkeeper_coordinator_maintenance.maintenance_mac import counts_as_due
from hostkeeper_coordinator_maintenance.maintenance_tables import group_tables
from hostkeeper_coordinator_maintenance.maintenance_xcode import xcode_due_hosts
from hostkeeper_coordinator_maintenance.service_maintain import group_policy

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind


struct Due(Copyable, Movable):
    """What the alert `updates_due` reads besides the fleet."""

    var groups: Optional[SMap[String]]
    """The host group of each heard host with a kept maintenance report (`groups_of_reports`), by host id; none while the
    coordinator holds no host group."""
    var xcode: SSet
    """The hosts the coordinator finds `xcode` due on."""
    var macos_major: SSet
    """The groups of `groups` whose maintenance table allows a major upgrade of macOS (`macos_major`)."""
    var kept: KeptReports
    """The report kept of each host: the fleet's node holds it in the Rust."""

    def __init__(out self):
        """Nothing due, no group held."""
        self.groups = Optional[SMap[String]]()
        self.xcode = SSet()
        self.macos_major = SSet()
        self.kept = KeptReports()


def _is_due(kept: Optional[Kept], macos_major: Bool) -> Bool:
    """Whether the kept report of a host has updates due in a group whose `macos_major` is `macos_major`: an item that counts as due
    there (`counts_as_due`), or items left out."""
    if not kept:
        return False
    ref report = kept.value().report
    if report.due_left_out > 0:
        return True
    for i in range(len(report.due)):
        if counts_as_due(report.due[i], macos_major):
            return True
    return False


def updates_due(fleet: Fleet, due: Due) -> List[Alert]:
    """The `updates_due` alerts: the hosts of `fleet` that are due (by their report, read under their group's `macos_major`, or
    `xcode` by `due`), counted by their group in `due`'s groups, one alert for each group in group order. Without groups (a
    coordinator that holds no host group) every host is in none; with them, a host they map to the empty name is in none and a host
    they do not name is not counted."""
    var counts = SMap[Int]()
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        var id = nodes[i].id.copy()
        var group = String()
        if due.groups:
            var held = due.groups.value().get(id.as_str())
            if not held:
                continue
            group = held.take()
        if _is_due(due.kept.get(id), due.macos_major.contains(group)) or due.xcode.contains(id.as_str()):
            counts.put(group, counts.get(group).or_else(0) + 1)
    var out = List[Alert]()
    for i in range(len(counts)):
        var group = counts.key_at(i)
        var count = counts.value_at(i)
        var hosts = String("host") if count == 1 else String("hosts")
        var place = String("in no host group") if group == "" else "of " + group
        out.append(
            Alert(
                Subject.of(Kind.UPDATES_DUE, group=group),
                "Updates due on " + String(count) + " " + hosts + " " + place,
                Said(),
            )
        )
    return out^


def groups_of_reports[B: Backend, E: EnrolledHosts](core: Core[B], enrolled: E, kept: KeptReports) -> Optional[SMap[String]]:
    """The host group the enrollment store records for each host of the fleet that keeps a maintenance report, the empty name for a
    host in none; none while the coordinator holds no host group."""
    if core.desired.held_copy().host_groups.is_empty():
        return Optional[SMap[String]]()
    var out = SMap[String]()
    var nodes = core.fleet_state().fleet.nodes()
    for i in range(len(nodes)):
        if not kept.get(nodes[i].id):
            continue
        var group = String()
        var member = membership_of(enrolled, nodes[i].id.as_str())
        if member:
            group = member.value()[0].as_str()
        out.put(nodes[i].id.as_str(), group^)
    return Optional[SMap[String]](out^)


def due_facts[
    B: Backend, E: EnrolledHosts, K: KnownReleases, H: XcodeHeld, F: StoreFs
](core: Core[B], enrolled: E, mut xcode: Xcode[K, H, F], kept: KeptReports) -> Due:
    """What the alert `updates_due` reads besides the fleet (`Due`): the groups of the hosts that keep a report, read before the
    fleet is, the Macs `xcode` is due on, and the groups that allow a major upgrade of macOS."""
    var out = Due()
    out.kept = kept.copy()
    out.groups = groups_of_reports(core, enrolled, kept)
    if out.groups:
        var held = out.groups.value().copy()
        for i in range(len(held)):
            var group = held.value_at(i)
            if group_policy(core, group).maintenance.macos_major:
                _ = out.macos_major.add(group)
    var hosts = xcode_due_hosts(xcode, enrolled, core.fleet_state().fleet, kept, group_tables(core))
    for i in range(len(hosts)):
        _ = out.xcode.add(hosts[i].as_str())
    return out^
