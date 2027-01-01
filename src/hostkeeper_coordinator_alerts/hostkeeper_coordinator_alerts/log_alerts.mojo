# =============================================================================
# log_alerts.mojo -- the host alerts derived from each host's hardware event log and last health: `hardware_fault`,
# `capacity_regressed`, `storage_failing`, `unexpected_reboot`, `host_not_monitored` and `bmc_missing`, one alert for each finding,
# the records' `code` and `subject` (`memory_uncorrectable/DIMM D1`, `not_monitored/rasdaemon`), so that two DIMMs' faults are two
# alerts and one DIMM's hundredth record is one.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_log.rs: `HealthFacts`, `severity_token`, `derive`, `stamp_last_seen`,
# `health_facts` (the `Coordinator` method, as a function of the parts it reads) and the constants `FAULT_WINDOW_SECS` and
# `REBOOT_WINDOW_SECS`.
#
# What each kind reads, of the host's records:
#   - `hardware_fault`: a record of the component `memory`, `cpu`, `pcie`, `thermal`, `power` or `board`, at warning or above, from a
#     source other than the coordinator's own (`coordinator`, `baseline`, `operator`, `shutdown`), that is an `event` of the last 7
#     days or an `asserted` one no `deasserted` record is about. The alert's severity is the worst of its records', a fan's record (the
#     codes `fan_failed` and `fan_threshold`) counting as a warning at most, whatever it was stored at;
#   - `capacity_regressed`: a `capacity_short` record of the source `baseline`, asserted and not deasserted;
#   - `storage_failing`: a record of the component `disk` read as for `hardware_fault`, and each filesystem the last health reports
#     nearly full (no record holds it, so it names no event);
#   - `unexpected_reboot`: an `unexpected_reboot` record of the last 24 hours, one alert for each boot, unless the host is in its turn
#     of a maintenance run;
#   - `host_not_monitored`: each source the host is expected to have that its last health reports unsupported or unreadable, but the
#     BMC's event log (`sel`) while a `bmc_missing` record stands;
#   - `bmc_missing`: a `bmc_missing` record asserted and not deasserted.
#
# An alert names its records in the `events` of `Said`, oldest first; the first is the alert's anchor, the record an operator's acknowledgement
# is about. It is acknowledged when a note of an operator is about that record and says the alert's kind and finding, a severity at
# least as bad as the alert's now, and the boot the host is in.
#
# Differences from the Rust: a `BTreeMap` of findings is an `OrderedMap`; the closures that select a record are the `_keeps` and
# `_finding_of` of a mode; `health_facts` takes the parts of the coordinator it reads (the reports, the services, the store of the
# unhealthy seconds, the enrollment and the log) and `holds_groups` for "the coordinator holds host groups".
#
# Not here: the observation that calls these (observe.mojo).
# =============================================================================

from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_decide.fleet import Fleet
from hostkeeper_proto.host_health import HostHealth
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import HostId
from log import ArgStr, Field, warn

from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_groups.service_health import ServiceReports, Services, Since, UnhealthyStore

from hostkeeper_coordinator_alerts.alerts import Alert, At, Said, Subject
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.health import HealthAlert, host_not_monitored, storage_failing
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_records import (
    CODE_BMC_MISSING,
    CODE_CAPACITY_SHORT,
    CODE_NOTE,
    CODE_UNEXPECTED_REBOOT,
    SOURCE_BASELINE,
    SOURCE_COORDINATOR,
    SOURCE_OPERATOR,
    SOURCE_SHUTDOWN,
    host_records,
)
from hostkeeper_coordinator_alerts.turns import in_turn

comptime _MODULE = "hostkeeper_coordinator_alerts.log_alerts"

comptime FAULT_WINDOW_SECS: UInt64 = 7 * 24 * 3600
"""How long an event record of a hardware fault stands: 7 days."""

comptime REBOOT_WINDOW_SECS: UInt64 = 24 * 3600
"""How long an `unexpected_reboot` record stands: 24 hours."""

comptime _SEL_NOT_MONITORED: StaticString = "not_monitored/sel"
"""The finding of `host_not_monitored` of the BMC's event log."""

comptime _HOST: StaticString = "host"
"""The component of the alerts about the host as a whole."""

# What a host's records are selected by.
comptime _FAULT = 0
comptime _CAPACITY = 1
comptime _BMC = 2
comptime _REBOOT = 3


def _hardware() -> List[String]:
    """The components `hardware_fault` reads."""
    return ["memory", "cpu", "pcie", "thermal", "power", "board"]


def _disk() -> List[String]:
    """The components `storage_failing` reads of the log."""
    return ["disk"]


def _is_own_source(source: String) -> Bool:
    """Whether `source` is one of the coordinator's own: its records raise no hardware alert."""
    return (
        source == String(SOURCE_COORDINATOR)
        or source == String(SOURCE_BASELINE)
        or source == String(SOURCE_OPERATOR)
        or source == String(SOURCE_SHUTDOWN)
    )


def _is_fan(code: String) -> Bool:
    """Whether `code` is a fan's: `fan_failed` and `fan_threshold` count as a warning at most."""
    return code == "fan_failed" or code == "fan_threshold"


def _listed(items: List[String], item: String) -> Bool:
    for i in range(len(items)):
        if items[i] == item:
            return True
    return False


struct HealthFacts(Copyable, Movable):
    """What the alerts of host health read beyond the fleet and the ops state, read once per observation."""

    var records: HostMap[List[Record]]
    """Every heard host's hardware event log, newest first."""
    var last: HostMap[HostHealth]
    """The last health each host sent."""
    var read: Bool
    """Whether every log was read: when a read failed the alerts of the logs are derived from less than the logs hold, and the
    journal writes nothing."""
    var services: OrderedMap[Services]
    """What each heard host's last heartbeat said of its services."""
    var unhealthy_since: Since
    """When each service of those hosts became unhealthy, unix seconds, by host and service."""
    var groups: OrderedMap[String]
    """The host group of each of those hosts, while the coordinator holds host groups; a host in none is not named."""

    def __init__(out self):
        """Facts of nothing, none of them read."""
        self.records = HostMap[List[Record]]()
        self.last = HostMap[HostHealth]()
        self.read = False
        self.services = OrderedMap[Services]()
        self.unhealthy_since = Since()
        self.groups = OrderedMap[String]()


def _rank(token: String) -> Int:
    """How bad a severity token is: 0 for a token that is no warning, 1 a warning, 2 a critical."""
    if token == "critical":
        return 2
    if token == "warning":
        return 1
    return 0


def _is_critical(record: Record) -> Bool:
    """Whether `record` counts as critical for an alert: it is at critical and is not a fan's."""
    return record.severity == "critical" and not _is_fan(record.code)


def severity_token(severity: AlertSeverity) -> String:
    """The token of `severity`, as a record and an acknowledgement say it."""
    if severity.number() == AlertSeverity.ALERT_SEVERITY_CRITICAL:
        return "critical"
    return "warning"


def _code_subject(record: Record) -> String:
    """The finding of a record: its code and subject."""
    return record.code + "/" + record.subject


struct _Finding(Copyable, Equatable, Movable):
    """The records of one finding."""

    var newest: Record
    """The newest record: its message and component are the alert's."""
    var events: List[String]
    """The ids of the records, newest first."""
    var critical: Bool
    """Whether any record counts as critical."""

    def __init__(out self, record: Record):
        self.newest = record.copy()
        self.events = List[String]()
        self.events.append(record.event_id.copy())
        self.critical = _is_critical(record)

    def add(mut self, record: Record):
        """Adds `record`, older than those held."""
        self.events.append(record.event_id.copy())
        self.critical = self.critical or _is_critical(record)

    def __eq__(self, other: Self) -> Bool:
        return self.events == other.events and self.critical == other.critical

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _splitn5(text: String) -> Optional[List[String]]:
    """The five parts of `text` that `splitn(5, ' ')` makes, the last holding the rest; none for a text of fewer."""
    var parts = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    var i = 0
    while i < len(bytes) and len(parts) < 4:
        if bytes[i] == 32:
            parts.append(String(text[byte = start:i]))
            start = i + 1
        i += 1
    if len(parts) < 4:
        return Optional[List[String]]()
    parts.append(String(text[byte = start : len(bytes)]))
    return Optional[List[String]](parts^)


struct _Host(Movable):
    """One host's log and last health, as the derivations read them."""

    var id: String
    var records: List[Record]
    """Its records, newest first."""
    var ended: List[String]
    """The ids of the records a `deasserted` record is about: the assertions that ended."""
    var boot: String
    """The boot of its last health; empty when it sent none."""
    var health: Optional[HostHealth]
    var at: At

    def __init__(out self, id: String, facts: HealthFacts, at: At):
        self.id = id.copy()
        self.records = List[Record]()
        var held = facts.records.get(id)
        if held:
            self.records = held.take()
        self.health = facts.last.get(id)
        self.ended = List[String]()
        for i in range(len(self.records)):
            if self.records[i].state == "deasserted":
                self.ended.append(self.records[i].about.copy())
        self.boot = String()
        if self.health:
            self.boot = self.health.value().boot_id.copy()
        self.at = at

    def _is_open(self, record: Record) -> Bool:
        """Whether `record` begins a condition no record ended."""
        return record.state == "asserted" and not _listed(self.ended, record.event_id)

    def _is_fault(self, record: Record, components: List[String], since: UInt64) -> Bool:
        """Whether `record` is a fault of one of `components` that stands: at warning or above, from a source that is not the
        coordinator's own, and an event since `since` or an open assertion."""
        var stands = False
        if record.state == "event":
            stands = record.time_unix >= since
        elif record.state == "asserted":
            stands = self._is_open(record)
        return (
            stands
            and _listed(components, record.component)
            and _rank(record.severity) >= 1
            and not _is_own_source(record.source)
        )

    def _keeps(self, mode: Int, components: List[String], since: UInt64, record: Record) -> Bool:
        if mode == _FAULT:
            return self._is_fault(record, components, since)
        if mode == _CAPACITY:
            return (
                record.code == String(CODE_CAPACITY_SHORT)
                and record.source == String(SOURCE_BASELINE)
                and self._is_open(record)
            )
        if mode == _BMC:
            return record.code == String(CODE_BMC_MISSING) and self._is_open(record)
        return record.code == String(CODE_UNEXPECTED_REBOOT) and record.time_unix >= since

    def _finding_of(self, mode: Int, record: Record) -> String:
        if mode == _REBOOT:
            var boot = record.boot_id.copy() if record.boot_id != "" else record.event_id.copy()
            return String(CODE_UNEXPECTED_REBOOT) + "/" + boot
        return _code_subject(record)

    def _acknowledged(self, kind: Kind, finding: String, severity: AlertSeverity, anchor: String) -> Bool:
        """Whether an operator's note acknowledges the alert of `kind` and `finding` that is `severity` now and is anchored at
        the record `anchor` (empty for an alert with no record): a note about the anchor whose raw line is `acknowledge <kind>
        <severity> <boot or -> <finding>` with that kind and finding, a severity at least as bad, and the boot the host is in
        (any when it or the note names none)."""
        var wanted = _rank(severity_token(severity))
        for i in range(len(self.records)):
            ref note = self.records[i]
            if not (
                note.source == String(SOURCE_OPERATOR) and note.code == String(CODE_NOTE) and note.about == anchor
            ):
                continue
            var words = _splitn5(note.raw)
            if not words:
                continue
            var w = words.take()
            if w[0] != "acknowledge":
                continue
            var same_boot = w[3] == "-" or self.boot == "" or w[3] == self.boot
            if (
                w[1] == String(kind.log_token())
                and w[4] == finding
                and _rank(w[2]) >= wanted
                and same_boot
            ):
                return True
        return False

    def _alert(self, kind: Kind, finding: String, found: _Finding, own_severity: Bool) -> Alert:
        """The alert of `kind` for the finding `finding` of `found`; `own_severity` makes its severity the worst of its records',
        else it is the kind's."""
        var events = List[String]()
        for i in range(len(found.events)):
            events.append(found.events[len(found.events) - 1 - i].copy())
        var severity = Optional[AlertSeverity]()
        if own_severity:
            if found.critical:
                severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL))
            else:
                severity = Optional[AlertSeverity](AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING))
        var shown = kind.severity()
        if severity:
            shown = severity.value()
        var anchor = String()
        if len(events) > 0:
            anchor = events[0].copy()
        var said = Said()
        said.severity = severity^
        said.component = found.newest.component.copy()
        said.acknowledged = self._acknowledged(kind, finding, shown, anchor)
        said.events = events^
        return Alert(
            Subject.of(kind, host=self.id, finding=finding),
            self.id + ": " + found.newest.message,
            said^,
        )

    def _alerts_of(self, kind: Kind, own_severity: Bool, mode: Int, components: List[String], since: UInt64) -> List[Alert]:
        """The alerts of `kind` of the records `mode` selects, one for each finding."""
        var found = OrderedMap[_Finding]()
        for i in range(len(self.records)):
            ref record = self.records[i]
            if not self._keeps(mode, components, since, record):
                continue
            var key = self._finding_of(mode, record)
            var held = found.get(key)
            if held:
                var one = held.take()
                one.add(record)
                _ = found.insert(key, one^)
            else:
                _ = found.insert(key, _Finding(record))
        var out = List[Alert]()
        for i in range(len(found)):
            out.append(self._alert(kind, found.key_at(i), found.value_at(i), own_severity))
        return out^

    def faults(self, kind: Kind, components: List[String]) -> List[Alert]:
        """`hardware_fault` of the hardware components, or `storage_failing` of the disks, of the log."""
        var since = self._since(FAULT_WINDOW_SECS)
        return self._alerts_of(kind, True, _FAULT, components, since)

    def _since(self, window: UInt64) -> UInt64:
        if self.at.unix < window:
            return 0
        return self.at.unix - window

    def capacity(self) -> List[Alert]:
        """`capacity_regressed`: each capacity the baseline found short and no record ended."""
        return self._alerts_of(Kind.CAPACITY_REGRESSED, False, _CAPACITY, List[String](), 0)

    def bmc(self) -> List[Alert]:
        """`bmc_missing`: each BMC record asserted and not deasserted."""
        return self._alerts_of(Kind.BMC_MISSING, False, _BMC, List[String](), 0)

    def reboots(self) -> List[Alert]:
        """`unexpected_reboot`: one alert for each boot with such a record of the last 24 hours."""
        return self._alerts_of(Kind.UNEXPECTED_REBOOT, False, _REBOOT, List[String](), self._since(REBOOT_WINDOW_SECS))

    def filesystems(self) -> List[Alert]:
        """`storage_failing` of each filesystem the host's last health reports nearly full."""
        var said = Optional[List[HealthAlert]]()
        if self.health:
            said = storage_failing(self.health.value())
        return self._of_health(said^, Kind.STORAGE_FAILING, "disk")

    def unmonitored(self) -> List[Alert]:
        """`host_not_monitored` of each expected source the host's last health reports unsupported or unreadable, but the BMC's
        event log while a `bmc_missing` alert stands for it."""
        var bmc_missing = False
        for i in range(len(self.records)):
            if self.records[i].code == String(CODE_BMC_MISSING) and self._is_open(self.records[i]):
                bmc_missing = True
                break
        var said = Optional[List[HealthAlert]]()
        if self.health:
            var all = host_not_monitored(self.health.value())
            if all:
                var kept = List[HealthAlert]()
                var held = all.take()
                for i in range(len(held)):
                    if not (bmc_missing and held[i].finding == String(_SEL_NOT_MONITORED)):
                        kept.append(held[i].copy())
                said = Optional[List[HealthAlert]](kept^)
        return self._of_health(said^, Kind.HOST_NOT_MONITORED, String(_HOST))

    def _of_health(self, said: Optional[List[HealthAlert]], kind: Kind, component: String) -> List[Alert]:
        """The alerts of `kind` of `said`, what the host's last health derives (none when it said nothing of it), each of
        `component` and of no record."""
        var out = List[Alert]()
        if not said:
            return out^
        var held = said.value().copy()
        for i in range(len(held)):
            var word = Said()
            word.severity = Optional[AlertSeverity](held[i].severity)
            word.component = component.copy()
            word.acknowledged = self._acknowledged(kind, held[i].finding, held[i].severity, String())
            out.append(
                Alert(
                    Subject.of(kind, host=self.id, finding=held[i].finding),
                    self.id + ": " + held[i].message,
                    word^,
                )
            )
        return out^


def derive(ops: OpsState, facts: HealthFacts, at: At) -> List[Alert]:
    """The alerts of host health: each heard host's, from its records and its last health, at `at`."""
    var hosts = OrderedSet()
    var logged = facts.records.hosts()
    for i in range(len(logged)):
        _ = hosts.insert(logged[i])
    var heard = facts.last.hosts()
    for i in range(len(heard)):
        _ = hosts.insert(heard[i])
    var alerts = List[Alert]()
    for i in range(len(hosts)):
        var name = hosts.key_at(i)
        var host = _Host(name, facts, at)
        alerts.extend(host.faults(Kind.HARDWARE_FAULT, _hardware()))
        alerts.extend(host.capacity())
        alerts.extend(host.faults(Kind.STORAGE_FAILING, _disk()))
        alerts.extend(host.filesystems())
        if not in_turn(ops, name):
            alerts.extend(host.reboots())
        alerts.extend(host.unmonitored())
        alerts.extend(host.bmc())
    return alerts^


def stamp_last_seen(mut alerts: List[Alert], fleet: Fleet, at: At):
    """Sets what each alert says of when its host was last heard: for an alert of a host the fleet has heard, the unix second of
    its last heartbeat; for any other, `at`."""
    for i in range(len(alerts)):
        var seen = Optional[Int]()
        try:
            var node = fleet.node(HostId.parse(alerts[i].subject.host))
            if node:
                seen = Optional[Int](node.value().seen)
        except _:
            pass
        if not seen:
            alerts[i].said.last_seen_unix = at.unix
            continue
        var silence = 0
        if at.now > seen.value():
            silence = at.now - seen.value()
        var back = UInt64(silence)
        alerts[i].said.last_seen_unix = at.unix - back if at.unix > back else 0


def health_facts[
    E: EnrolledHosts, L: HardwareLog, U: UnhealthyStore
](
    reports: HealthReports,
    services: ServiceReports,
    unhealthy: U,
    enrolled: E,
    log: L,
    holds_groups: Bool,
    heard: List[HostId],
) -> HealthFacts:
    """The facts of host health for `heard`: each host's whole log, the last health of each host that sent one, and the services of
    each host of `heard` that said anything of them, with when each became unhealthy and (when the coordinator `holds_groups`) the
    host's group. A log that cannot be read is logged, left out and makes `read` false; when the seconds of the services cannot be
    read, they are logged and none is unhealthy for this observation."""
    var said = services.all()
    var named = OrderedMap[Services]()
    for i in range(len(said)):
        for j in range(len(heard)):
            if heard[j].as_str() == said.key_at(i):
                _ = named.insert(said.key_at(i), said.value_at(i))
                break
    var held = Since()
    try:
        held = unhealthy.all()
    except why:
        warn[
            "when the hosts' services became unhealthy could not be read: no service is unhealthy for this observation", _MODULE
        ](Field("why", ArgStr(String(why))))
    var facts = HealthFacts()
    facts.last = reports.reports.copy()
    facts.read = True
    for i in range(len(named)):
        var host = named.key_at(i)
        var since = held.get(host)
        if since:
            _ = facts.unhealthy_since.insert(host, since.take())
        if holds_groups:
            try:
                var found = enrolled.enrolled_host(host)
                if found and found.value().host_group != "":
                    _ = facts.groups.insert(host, found.value().host_group.copy())
            except why:
                warn["cannot read an enrolled host's group: it is in none", _MODULE](
                    Field("node_id", ArgStr(host)), Field("why", ArgStr(String(why)))
                )
    facts.services = named^
    for i in range(len(heard)):
        try:
            facts.records.put(heard[i].as_str(), host_records(log, heard[i]))
        except why:
            warn["the host's hardware event log could not be read: its alerts are derived without it", _MODULE](
                Field("host_id", ArgStr(heard[i].as_str())), Field("why", ArgStr(String(why)))
            )
            facts.read = False
    return facts^
