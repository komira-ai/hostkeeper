# =============================================================================
# service_alerts.mojo -- the alerts of the hosts' services: `service_unhealthy` and `service_crash_loop`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_services.rs: `derive` (`unhealthy` and `crash_loops`), `CRITICAL_AFTER_SECS` and
# `GROUP_OUTAGE_HOSTS`. A service that has been unhealthy for `--alert-unhealthy-secs` is a warning, a critical one after 30
# minutes; three hosts or more of a group (half or more of those of it that run the service) are one alert of the group; a service
# whose units restarted more than `--alert-restarts` times in 10 minutes is a critical crash loop. A host in its turn of a maintenance
# run raises no `service_unhealthy`; a crash loop is raised in a turn all the same.
#
# Differences from the Rust: the `BTreeMap` of the services of a group is an `OrderedMap` keyed by the group and the service.
# =============================================================================

from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_decide.ordered import pair_key, pair_first, pair_second
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_config import debug_str

from hostkeeper_coordinator_groups.service_health import ServiceSaid

from hostkeeper_coordinator_alerts.alerts import Alert, At, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.thresholds import Thresholds
from hostkeeper_coordinator_alerts.turns import in_turn

comptime CRITICAL_AFTER_SECS: UInt64 = 30 * 60
"""How long a service unhealthy is a warning; after it, critical: 30 minutes."""

comptime GROUP_OUTAGE_HOSTS: Int = 3
"""How many hosts of a group unhealthy on one service make one alert of the group."""


struct _Unhealthy(Copyable, Equatable, Movable):
    """One service of one host that is unhealthy past the threshold."""

    var host: String
    var service: String
    var said: ServiceSaid
    var secs: UInt64

    def __init__(out self, host: String, service: String, said: ServiceSaid, secs: UInt64):
        self.host = host.copy()
        self.service = service.copy()
        self.said = said.copy()
        self.secs = secs

    def severity(self) -> AlertSeverity:
        """Critical once the service has been unhealthy for 30 minutes, else a warning."""
        if self.secs >= CRITICAL_AFTER_SECS:
            return AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)
        return AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING)

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.service == other.service and self.secs == other.secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _why(said: ServiceSaid) -> String:
    """What the host said of why the service is unhealthy: ` (reason)` and `: "body"`, each when it said it."""
    var words = String()
    if said.reason and said.reason.value() != "":
        words += " (" + said.reason.value() + ")"
    if said.body and said.body.value() != "":
        words += ": " + debug_str(said.body.value())
    return words^


def _minutes(secs: UInt64) -> String:
    var minutes = secs // 60
    if minutes == 1:
        return "1 minute"
    return String(minutes) + " minutes"


def _host_alert(one: _Unhealthy) -> Alert:
    var said = Said()
    said.severity = Optional[AlertSeverity](one.severity())
    return Alert(
        Subject.of(Kind.SERVICE_UNHEALTHY, service=one.service, host=one.host),
        one.host + ": " + one.service + " has been unhealthy for " + _minutes(one.secs) + _why(one.said),
        said^,
    )


def _group_alert(group: String, service: String, hosts: List[_Unhealthy], of: Int) -> Alert:
    var place = "in no host group" if group == "" else "of " + group
    var critical = False
    for i in range(len(hosts)):
        if hosts[i].severity().number() == AlertSeverity.ALERT_SEVERITY_CRITICAL:
            critical = True
    var first = _why(hosts[0].said) if len(hosts) > 0 else String()
    var said = Said()
    if critical:
        said.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))
    else:
        said.severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))
    return Alert(
        Subject.of(Kind.SERVICE_UNHEALTHY, service=service, group=group),
        service
        + " is unhealthy on "
        + String(len(hosts))
        + " of the "
        + String(of)
        + " hosts "
        + place
        + " that run it"
        + first,
        said^,
    )


def _group_of(facts: HealthFacts, host: String) -> String:
    var found = facts.groups.get(host)
    if found:
        return found.take()
    return String()


def _unhealthy(ops: OpsState, facts: HealthFacts, at: At, thresholds: Thresholds) -> List[Alert]:
    var found = List[_Unhealthy]()
    for i in range(len(facts.services)):
        var host = facts.services.key_at(i)
        if in_turn(ops, host):
            continue
        var services = facts.services.value_at(i)
        var held = facts.unhealthy_since.get(host)
        for j in range(len(services)):
            var service = services.key_at(j)
            var said = services.value_at(j)
            if not held or not said.counts_unhealthy():
                continue
            var since = held.value().get(service)
            if not since:
                continue
            var secs: UInt64 = 0
            if at.unix > since.value():
                secs = at.unix - since.value()
            if secs >= thresholds.unhealthy_secs:
                found.append(_Unhealthy(host, service, said, secs))
    # How many hosts of each group report each service.
    var running = OrderedMap[UInt64]()
    for i in range(len(facts.services)):
        var group = _group_of(facts, facts.services.key_at(i))
        var services = facts.services.value_at(i)
        for j in range(len(services)):
            var key = pair_key(group, services.key_at(j))
            var count = running.get(key)
            _ = running.insert(key, (count.value() if count else UInt64(0)) + 1)
    var by_group = OrderedMap[List[Int]]()
    for i in range(len(found)):
        var key = pair_key(_group_of(facts, found[i].host), found[i].service)
        var held = by_group.get(key)
        var places = held.take() if held else List[Int]()
        places.append(i)
        _ = by_group.insert(key, places^)
    var alerts = List[Alert]()
    for i in range(len(by_group)):
        var key = by_group.key_at(i)
        var group = pair_first(key)
        var service = pair_second(key)
        var places = by_group.value_at(i)
        var hosts = List[_Unhealthy]()
        for j in range(len(places)):
            hosts.append(found[places[j]].copy())
        var counted = running.get(key)
        var of = Int(counted.value()) if counted else 0
        if len(hosts) >= GROUP_OUTAGE_HOSTS and len(hosts) * 2 >= of:
            alerts.append(_group_alert(group, service, hosts, of))
        else:
            for j in range(len(hosts)):
                alerts.append(_host_alert(hosts[j]))
    return alerts^


def _crash_loops(facts: HealthFacts, thresholds: Thresholds) -> List[Alert]:
    var alerts = List[Alert]()
    for i in range(len(facts.services)):
        var host = facts.services.key_at(i)
        var services = facts.services.value_at(i)
        for j in range(len(services)):
            var service = services.key_at(j)
            var said = services.value_at(j)
            if not said.restarts or said.restarts.value().recent <= thresholds.restarts:
                continue
            var restarts = said.restarts.value().copy()
            var last = String()
            if restarts.last_result != "":
                last += "; last result " + restarts.last_result
            if restarts.exit_status:
                last += ", exit status " + String(restarts.exit_status.value())
            var times = "time" if restarts.recent == 1 else "times"
            alerts.append(
                Alert(
                    Subject.of(Kind.SERVICE_CRASH_LOOP, service=service, host=host),
                    host
                    + ": "
                    + service
                    + " restarted "
                    + String(restarts.recent)
                    + " "
                    + times
                    + " in the last 10 minutes ("
                    + String(restarts.count)
                    + " in all"
                    + last
                    + ")",
                    Said(),
                )
            )
    return alerts^


def derive(ops: OpsState, facts: HealthFacts, at: At, thresholds: Thresholds) -> List[Alert]:
    """The alerts of the hosts' services: `service_unhealthy` (of a host, or of a group when half of it or more, and three hosts or
    more, are) and `service_crash_loop`."""
    var alerts = _unhealthy(ops, facts, at, thresholds)
    alerts.extend(_crash_loops(facts, thresholds))
    return alerts^
