# =============================================================================
# force_plan.mojo -- whom a force orders: the hosts of a service its targets name, less the ones it skips.
# =============================================================================
#
# The port of `Plan`, `UnknownTarget`, `plan`, `settled_at` and `unordered` of crates/hostkeeper-coordinator/src/force.rs
# (docs/design/hostkeeper-design.md, section 5.6). A force of a service to a version with targets (the whole fleet, a role,
# or a list of hosts) orders the hosts of the service the targets name, less the held pairs (unless the call includes them),
# the hosts whose daemon did not announce `forced-v1` (`daemon_too_old`), those settled at the version already
# (`already_runs_version`) and those the pick finds no entry for (`no_target`, `no_build_for_host`, `installer_dropped`); a
# host named in the call that does not run the service is `unknown_target`. A pure function: it changes nothing.
#
# Differences from the Rust:
# - times are whole seconds; the hosts of a group's definition are those whose recorded role is the group's (`hosts_in` of
#   fleet_groups.rs, a private method of the Rust fleet, is `members` here);
# - `UnknownTarget` is a struct that raises, and the skipped hosts are `Skipped` values with their reason as text.
# =============================================================================

from hostkeeper_wire import Health, Heartbeat, HostId, Outcome, Version

from hostkeeper_coordinator_store.force import ForceTargets

from hostkeeper_decide.fleet import Fleet, HostEntry
from hostkeeper_decide.picks import Pick, pick
from hostkeeper_decide.services import ServiceDef, Services

from hostkeeper_coordinator_fleet.consts import FORCED_FEATURE


struct UnknownTarget(Copyable, Movable, Writable):
    """A force names a role the service does not run on, or a host the coordinator has not heard from since it started."""

    def __init__(out self):
        pass

    def write_to(self, mut writer: Some[Writer]):
        writer.write("unknown_target")


struct Skipped(Copyable, Movable):
    """A targeted host a force orders nothing, with the reason token."""

    var node_id: String
    var reason: String

    def __init__(out self, var node_id: String, var reason: String):
        self.node_id = node_id^
        self.reason = reason^


struct ForcePlan(Copyable, Movable):
    """Whom a force orders, as `plan` finds them in the fleet."""

    var ordered: List[HostId]
    """The hosts ordered, by node id."""
    var held: List[String]
    """The targeted hosts skipped because an operator holds the pair."""
    var skipped: List[Skipped]
    """The other targeted hosts not ordered, each with its reason token (`daemon_too_old`, `already_runs_version`,
    `unknown_target`, or the pick's: `no_target`, `no_build_for_host`, `installer_dropped`)."""
    var left: List[Version]
    """The versions the ordered hosts run that are newer than the version forced: a downgrade leaves them, and they are
    marked bad."""
    var passed: List[String]
    """The hosts holding an update slot that the force passes, as `host:service`."""

    def __init__(out self):
        self.ordered = List[HostId]()
        self.held = List[String]()
        self.skipped = List[Skipped]()
        self.left = List[Version]()
        self.passed = List[String]()

    def orders(self, id: HostId) -> Bool:
        """Whether the host `id` is ordered."""
        for i in range(len(self.ordered)):
            if self.ordered[i] == id:
                return True
        return False


def settled_at(beat: Heartbeat, version: Version) -> Bool:
    """Whether the host whose beat of the service is `beat` runs `version` and is settled there: it reports the version, its
    service is not absent, and its last update is no failed update to that version. A force that failed at its last step
    leaves the host on the target (design 5.6), so the version alone does not say the host needs no force of it; a host
    that is not settled at the version is ordered a force of it again."""
    var failed_there = False
    if beat.last_update:
        var last = beat.last_update.value().copy()
        failed_there = last.outcome == Outcome.FAILED and last.target == version
    return beat.version == version and beat.health != Health.ABSENT and not failed_there


def _unordered(service: String, version: Version, id: HostId, fleet: Fleet) -> Optional[String]:
    """Why the force of `service` to `version` orders the host `id` nothing: the pick finds the host no entry (a host whose
    daemon's installers are not read yet is ordered, and is sent the force once they are and an entry is picked)."""
    var kind = pick(fleet, service, version, id).kind
    if kind == Pick.NO_TARGET:
        return Optional[String](String("no_target"))
    if kind == Pick.NO_BUILD_FOR_HOST:
        return Optional[String](String("no_build_for_host"))
    if kind == Pick.INSTALLER_DROPPED:
        return Optional[String](String("installer_dropped"))
    return Optional[String]()


def members(fleet: Fleet, def_: ServiceDef) -> List[HostEntry]:
    """The hosts `def_` counts, whose role is one it runs on: those of its group alone, for a service made for one."""
    var out = List[HostEntry]()
    var all = fleet.hosts_of(def_.name)
    var group = def_.group()
    for i in range(len(all)):
        var role = all[i].host.role_name()
        if group and role != group.value().as_str():
            continue
        if def_.roles.contains(role):
            out.append(all[i].copy())
    return out^


def _find(hosts: List[HostEntry], id: HostId) -> Optional[Int]:
    for i in range(len(hosts)):
        if hosts[i].id == id:
            return Optional[Int](i)
    return Optional[Int]()


def _contains(versions: List[Version], version: Version) -> Bool:
    for i in range(len(versions)):
        if versions[i] == version:
            return True
    return False


def plan(
    def_: ServiceDef,
    services: Services,
    version: Version,
    targets: ForceTargets,
    include_held: Bool,
    fleet: Fleet,
    now: Int,
) raises UnknownTarget -> ForcePlan:
    """Whom a force of `def_` to `version` with `targets` orders in `fleet` at `now`: the hosts of the service the targets
    name, less the held pairs (unless `include_held`), the hosts whose daemon did not announce `forced-v1`, those settled at
    `version` already (`settled_at`) and those the pick finds no entry for. Raises `UnknownTarget` for a role `def_` does not
    run on, or a host the fleet has not heard from."""
    var service = def_.name.copy()
    var out = ForcePlan()
    var found = members(fleet, def_)
    var targeted = List[HostEntry]()
    if targets.kind == ForceTargets.FLEET:
        targeted = found.copy()
    elif targets.kind == ForceTargets.ROLE:
        if not def_.roles.contains(targets.role):
            raise UnknownTarget()
        for i in range(len(found)):
            if found[i].host.role_name() == targets.role:
                targeted.append(found[i].copy())
    else:
        for i in range(len(targets.hosts)):
            var id: HostId
            try:
                id = HostId.parse(targets.hosts[i])
            except _:
                continue
            if not fleet.node(id):
                raise UnknownTarget()
            var at = _find(found, id)
            if at:
                targeted.append(found[at.value()].copy())
            else:
                out.skipped.append(Skipped(id.as_str(), String("unknown_target")))
    for i in range(len(targeted)):
        var id = targeted[i].id.copy()
        var beat = targeted[i].host.beat.copy()
        var running = beat.version.copy()
        if not include_held and fleet.is_held(service, id):
            out.held.append(id.as_str())
            continue
        if not fleet.announced(id, String(FORCED_FEATURE)):
            out.skipped.append(Skipped(id.as_str(), String("daemon_too_old")))
            continue
        if settled_at(beat, version):
            out.skipped.append(Skipped(id.as_str(), String("already_runs_version")))
            continue
        var why = _unordered(service, version, id, fleet)
        if why:
            out.skipped.append(Skipped(id.as_str(), why.take()))
            continue
        if not version.at_least(running) and not _contains(out.left, running):
            out.left.append(running.copy())
        out.ordered.append(id^)
    var defs = services.defs()
    for i in range(len(defs)):
        var name = defs[i].name.copy()
        var occupants = fleet.occupants_in(defs[i])
        for j in range(len(occupants)):
            var forced = name == service and out.orders(occupants[j].id)
            if not forced and fleet.holds_slot(name, occupants[j].id, occupants[j].host, now):
                out.passed.append(String(occupants[j].id.as_str(), ":", name))
    return out^
