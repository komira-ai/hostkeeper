# =============================================================================
# failures.mojo -- the alerts of one host that cannot reach a service's desired version: its update or install of the version failed
# (`failed_update`), it holds a halt of the service of its own (`host_halt`), or it declined the version several times in a row for
# one reason (`repeated_deferral`).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_failures.rs: `of_hosts`, `failed_updates`, `host_halts`, `repeated_deferrals`,
# `wanted`, `hosts` and `ago`. Each is one alert per host and service, with the reason and what the host said, and each clears by
# itself: a failed update when the host reports another outcome (it reached the version, or a new try an operator asked for is under
# way; a failure the coordinator retries by itself stays through its tries) or the desired version changes, a host's halt when the host
# no longer reports it, a repeated deferral when the host updates, gives another reason, or the desired version changes.
#
# Differences from the Rust: the fleet is the fleet's state (`FleetState`: the decisions' `Fleet` and what the coordinator keeps beside
# it, of which `failing` and `failures_in_a_row` are read), the desired versions of the rollout file's services are a `SMap`, a
# `Wanted` is a group's package (`group` empty: the rollout file's) and its desired version, and the text of a `{:?}` of a detail is
# `debug_str`.
#
# Not here: the failure's own decisions (the retries, the verdicts) are the fleet's.
# =============================================================================

from hostkeeper_config import debug_str
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_store.host_groups import HostGroups
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_decide.consts import REPEATED_DEFERRALS
from hostkeeper_decide.consider import heard
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services
from hostkeeper_decide.settings import clears_by_itself
from hostkeeper_wire import Health, HostId, Outcome, Token, UpdateResult, Version

from hostkeeper_coordinator_alerts.alerts import Alert, At, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind


struct _Wanted(Copyable, Movable):
    """A service the alerts read the hosts of, in the group it is wanted in (none for a service of the rollout file), with its
    desired version when it has one."""

    var group: Optional[String]
    var service: String
    var version: Optional[Version]

    def __init__(out self, var group: Optional[String], var service: String, var version: Optional[Version]):
        self.group = group^
        self.service = service^
        self.version = version^


def _wanted(services: Services, groups: HostGroups, desired: SMap[Version]) -> List[_Wanted]:
    """Every package of every group of `groups`, with the group's desired version of it; with no group, every service of
    `services`, at its desired version in `desired`."""
    var out = List[_Wanted]()
    if groups.is_empty():
        var names = services.names()
        for i in range(len(names)):
            out.append(_Wanted(Optional[String](), names[i].copy(), desired.get(names[i])))
        return out^
    for i in range(len(groups.groups)):
        var name = groups.groups.key_at(i)
        var group = groups.groups.value_at(i)
        for j in range(len(group.packages)):
            var package = group.packages[j].copy()
            var want = group.desired.get(package)
            var version = Optional[Version]()
            if want:
                version = Optional[Version](want.value().version.copy())
            out.append(_Wanted(Optional[String](name.copy()), package^, version^))
    return out^


struct _Occupant(Copyable, Movable):
    var id: HostId
    var host: Host

    def __init__(out self, var id: HostId, var host: Host):
        self.id = id^
        self.host = host^


def _hosts(fleet: Fleet, want: _Wanted) -> List[_Occupant]:
    """The hosts of `want`'s service the fleet has a word of from their last heartbeat, in its group alone, excluded hosts left
    out."""
    var out = List[_Occupant]()
    var occupants = fleet.occupants_of(want.service)
    for i in range(len(occupants)):
        ref entry = occupants[i]
        if want.group and entry.host.role_name() != want.group.value():
            continue
        if not heard(fleet, want.service, entry.id):
            continue
        if fleet.is_excluded(want.service, entry.id):
            continue
        out.append(_Occupant(entry.id.copy(), entry.host.copy()))
    return out^


def _in_group(group: Optional[String]) -> String:
    """` in host group g`, or nothing for a service of the rollout file."""
    if group:
        return " in host group " + group.value()
    return String()


def of_hosts(
    state: FleetState,
    ops: OpsState,
    services: Services,
    groups: HostGroups,
    desired: SMap[Version],
    at: At,
) -> List[Alert]:
    """The alerts of the hosts of every service of `services`, or package of every group of `groups`: `failed_update`,
    `host_halt` and `repeated_deferral`, `desired` the coordinator's desired versions of the rollout file's services."""
    var alerts = _failed_updates(state, services, groups, desired)
    alerts.extend(_host_halts(state, ops, services, groups, at))
    alerts.extend(_repeated_deferrals(state, services, groups, desired))
    return alerts^


def _reason_of(reason: Optional[Token]) -> String:
    if reason:
        return String(reason.value().as_str())
    return "unspecified"


def _failed_updates(
    state: FleetState, services: Services, groups: HostGroups, desired: SMap[Version]
) -> List[Alert]:
    """`failed_update`: each host whose last report of a service is a failure of the version its group wants of it, or, for a
    failure the coordinator retries by itself (a package of a group), whose last such failure is set aside while the host has
    reported nothing else. A `halted` refusal is the host's own halt, which `host_halt` says."""
    var alerts = List[Alert]()
    var wants = _wanted(services, groups, desired)
    for w in range(len(wants)):
        ref want = wants[w]
        if not want.version:
            continue
        var version = want.version.value().copy()
        var occupants = _hosts(state.fleet, want)
        for h in range(len(occupants)):
            ref id = occupants[h].id
            ref host = occupants[h].host
            var report = Optional[UpdateResult]()
            if host.beat.last_update:
                ref last = host.beat.last_update.value()
                if last.outcome == Outcome.FAILED and last.target == version and not last.is_halted_refusal():
                    report = Optional[UpdateResult](last.copy())
            if not report:
                var run = state.failing(want.service, id)
                if run and run.value().report.target == version:
                    report = Optional[UpdateResult](run.value().report.copy())
            if not report:
                continue
            var held = report.take()
            var reason = _reason_of(held.reason)
            var detail = held.detail.value().copy() if held.detail else String()
            var said = String() if detail == "" else " (" + debug_str(detail) + ")"
            var next: String
            if want.group and clears_by_itself(held):
                var failures = state.failures_in_a_row(want.service, id)
                var count = UInt32(1)
                if failures:
                    count = failures.value()
                next = (
                    "; the host can clear it by itself ("
                    + String(count)
                    + " in a row): it is ordered "
                    + version.as_str()
                    + " again after the group's defer_backoff, longer after each failure"
                )
            else:
                next = (
                    "; it is not ordered "
                    + version.as_str()
                    + " again until an operator retries it (Hosts.Retry), holds or excludes it, or another version is set"
                )
            var word = Said()
            word.reason = reason.copy()
            word.detail = detail.copy()
            word.tries = held.order_try.value() if held.order_try else 0
            alerts.append(
                Alert(
                    Subject.of(
                        Kind.FAILED_UPDATE, service=want.service, host=id.as_str(), version=String(version.as_str())
                    ),
                    id.as_str()
                    + " failed "
                    + want.service
                    + " "
                    + version.as_str()
                    + _in_group(want.group)
                    + ": "
                    + reason
                    + said
                    + next,
                    word^,
                )
            )
    return alerts^


def _repeated_deferrals(
    state: FleetState, services: Services, groups: HostGroups, desired: SMap[Version]
) -> List[Alert]:
    """`repeated_deferral`: each host that declined the version its group wants of a service `REPEATED_DEFERRALS` times or more in
    a row for the same reason, and does not run it."""
    var alerts = List[Alert]()
    var wants = _wanted(services, groups, desired)
    for w in range(len(wants)):
        ref want = wants[w]
        if not want.version:
            continue
        var version = want.version.value().copy()
        var occupants = _hosts(state.fleet, want)
        for h in range(len(occupants)):
            ref id = occupants[h].id
            ref host = occupants[h].host
            # A host that runs the version declines it no longer, though no beat said it updated.
            if host.beat.health != Health.ABSENT and host.beat.version == version:
                continue
            var streak = state.declined_in_a_row(want.service, id, version)
            if not streak or streak.value().episodes < REPEATED_DEFERRALS:
                continue
            var reason = String(streak.value().reason.as_str())
            var times = streak.value().episodes
            var word = Said()
            word.reason = reason.copy()
            word.tries = UInt64(times)
            alerts.append(
                Alert(
                    Subject.of(
                        Kind.REPEATED_DEFERRAL, service=want.service, host=id.as_str(), version=String(version.as_str())
                    ),
                    id.as_str()
                    + " declined "
                    + want.service
                    + " "
                    + version.as_str()
                    + _in_group(want.group)
                    + " "
                    + String(times)
                    + " times in a row: "
                    + reason
                    + "; it is offered the version again after each wait, longer each time, and holds no other host or service, but"
                    + " its reason may not clear by itself",
                    word^,
                )
            )
    return alerts^


def _host_halts(state: FleetState, ops: OpsState, services: Services, groups: HostGroups, at: At) -> List[Alert]:
    """`host_halt`: each host that holds a halt of a service of its own (its beat's `local_halt`), stale or not: stale when the
    generation it holds is above any the coordinator issued for the service in its group, so that no generation the coordinator
    sends lifts it but the one a `Releases.ClearHalt` issues past it."""
    var alerts = List[Alert]()
    var wants = _wanted(services, groups, SMap[Version]())
    for w in range(len(wants)):
        ref want = wants[w]
        var group = Optional[GroupName]()
        if want.group:
            try:
                group = Optional[GroupName](GroupName.parse(want.group.value()))
            except _:
                pass
        var issued = ops.halt_generation_in(group, want.service)
        var occupants = _hosts(state.fleet, want)
        for h in range(len(occupants)):
            ref id = occupants[h].id
            ref host = occupants[h].host
            if not host.beat.local_halt:
                continue
            ref halt = host.beat.local_halt.value()
            var reason = _reason_of(halt.reason)
            var held = String()
            var since: UInt64 = 0
            if halt.age_secs:
                var age = halt.age_secs.value()
                held = ", written " + ago(age) + " ago"
                since = at.unix - age if at.unix > age else 0
            var stale = String()
            if halt.generation > issued:
                stale = (
                    "; its generation is above any this coordinator issued, so it is a halt of an earlier coordinator, whose cause"
                    " may be gone"
                )
            var word = Said()
            word.reason = reason.copy()
            word.since_unix = since
            alerts.append(
                Alert(
                    Subject.of(
                        Kind.HOST_HALT,
                        service=want.service,
                        host=id.as_str(),
                        version=String(host.beat.version.as_str()),
                    ),
                    id.as_str()
                    + " holds its own halt of "
                    + want.service
                    + _in_group(want.group)
                    + " ("
                    + reason
                    + ", generation "
                    + String(halt.generation)
                    + held
                    + ")"
                    + stale
                    + ": it refuses every order of the service until an operator clears the halt (Releases.ClearHalt)",
                    word^,
                )
            )
    return alerts^


def ago(secs: UInt64) -> String:
    """`secs` in words: the largest two units of days, hours, minutes and seconds that it holds."""
    var days = secs // 86_400
    var hours = secs // 3_600 % 24
    var minutes = secs // 60 % 60
    if days == 0 and hours == 0 and minutes == 0:
        return String(secs) + " s"
    if days == 0 and hours == 0:
        return String(minutes) + " min"
    if days == 0:
        return String(hours) + " h " + String(minutes) + " min"
    return String(days) + " d " + String(hours) + " h"
