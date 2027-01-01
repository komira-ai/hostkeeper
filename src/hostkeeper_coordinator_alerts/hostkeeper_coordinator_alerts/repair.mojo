# =============================================================================
# repair.mojo -- the repair cordon: a bad-hardware alert takes its host out of service, with no person in the loop, through the drain
# path of the maintenance runs, and the host stays out until an operator puts it back.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_repair.rs (docs/design/host-health-alerts.md, section 6): `cordons`,
# `cordon_for_repair` and the run, the audit entry and the note it makes.
#
# An alert cordons (`cordons`) when it is derived from records of the host's log and is a critical `hardware_fault`, a
# `capacity_regressed` of memory, CPUs or disks (a NIC's lost carrier does not), or a critical `storage_failing` (a nearly full
# filesystem names no record, so never cordons). At each observation of the alerts (`cordon_for_repair`), each such alert that has not
# cordoned its host yet does so:
# - when no repair run holds the host (`holds_for_repair`), the coordinator stores a run of its own: the one kind `repair` on the one
#   host, no window, no batch, no drain deadline, its group's last host taken, the reason `repair: <kind> <finding>`, by
#   `coordinator`, audited `maintenance_schedule` with the reason followed by `run <id>`;
# - when one does, the alert joins it: `; <kind> <finding>` is added to the run's reason (cut to `MAX_REASON_BYTES`), audited the same
#   way, so one host has one repair run at a time.
# Then a `note` record of the coordinator's goes to the host's hardware event log for each alert: `about` the alert's first record,
# `raw` `repair <run id> <kind> <finding>`. That note is what says the alert has cordoned its host: an alert whose first record a repair
# note is about cordons nothing again, so a host an operator put back while the alert still stands is not cordoned again by it; a new
# episode of the fault, whose first record is a new one, is. The note's id is made from the host, the run and that first record, so a
# note written twice is one record, and a note that could not be written is written at the next observation (the run is already there,
# so the alert joins nothing twice). Nothing is done while a host's log could not be read.
#
# The run is started like any run's turn (`decide_maintenance`), only when its daemon's report lists `repair` on demand; a waiting turn
# cordons nothing (the fleet's `run_cordons_for_repair`), so a daemon that does not know `repair` can still be updated to one that does.
#
# Differences from the Rust:
# - `cordon_for_repair` is a function of the parts of the coordinator it uses (the core, the enrollment and the log), not a method.
# - the one change of the ops store is `open_change` and `land_many` over the same closure's work; a change that alters nothing (every
#   alert named in its run's reason already) is abandoned, and the notes are written all the same.
# - the warnings are komira log lines with the fields `why`, `host` and `run`.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_maintenance.maintenance_runs import holds_for_repair, new_id, prune
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_SCHEDULE
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.maintenance_runs import Kind as RunKind
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_alerts.alerts import Alert, Observed
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.log_records import CODE_NOTE, SOURCE_COORDINATOR, cut, digest_id, write_own_records

comptime _MODULE = "hostkeeper_coordinator_alerts.repair"

comptime MAX_REASON_BYTES: Int = 256
"""The longest reason of a repair run, in bytes: an operator's reason's bound."""

comptime REPAIR_RAW: StaticString = "repair "
"""What the `raw` of the coordinator's repair note begins with: then the run's id, the alert's kind and its finding."""


def cordons(alert: Alert) -> Bool:
    """Whether `alert` cordons its host for repair: it is derived from records of the host's log, and is a critical
    `hardware_fault`, a `capacity_regressed` of memory, CPUs or disks, or a critical `storage_failing`."""
    if len(alert.said.events) == 0:
        return False
    var kind = alert.subject.kind
    if kind == Kind.HARDWARE_FAULT or kind == Kind.STORAGE_FAILING:
        return Bool(alert.said.severity) and alert.said.severity.value().number() == AlertSeverity.ALERT_SEVERITY_CRITICAL
    if kind == Kind.CAPACITY_REGRESSED:
        var part = alert.said.component
        return part == "memory" or part == "cpu" or part == "disk"
    return False


def _named(alert: Alert) -> String:
    """`<kind> <finding>`: what a repair run's reason and note name of the alert that cordoned it."""
    return String(alert.subject.kind.log_token()) + " " + alert.subject.finding


def _noted(records: List[Record], anchor: String) -> Bool:
    """Whether `records`, a host's log, hold the coordinator's repair note about `anchor`, the first record of an alert: the alert has
    cordoned the host already."""
    for i in range(len(records)):
        if (
            records[i].source == String(SOURCE_COORDINATOR)
            and records[i].code == String(CODE_NOTE)
            and records[i].about == anchor
            and records[i].raw.startswith(String(REPAIR_RAW))
        ):
            return True
    return False


struct _Fresh(Copyable, Movable):
    """A host with the alerts that cordon it and have not yet, in the order observed."""

    var host: HostId
    var alerts: List[Alert]

    def __init__(out self, var host: HostId, var alerts: List[Alert]):
        self.host = host^
        self.alerts = alerts^


def _fresh(observed: List[Observed], facts: HealthFacts) -> List[_Fresh]:
    """The alerts of `observed` that cordon their host and have not cordoned it yet, by host (in the order of their ids), each host's
    in the order observed; none when a log could not be read."""
    var out = List[_Fresh]()
    if not facts.read:
        return out^
    var places = OrderedMap[List[Int]]()
    for i in range(len(observed)):
        ref alert = observed[i].alert
        if not cordons(alert):
            continue
        var host: HostId
        try:
            host = HostId.parse(alert.subject.host)
        except _:
            continue
        var held = List[Record]()
        var logged = facts.records.get(host.as_str())
        if logged:
            held = logged.take()
        if _noted(held, alert.said.events[0]):
            continue
        var listed = places.get(host.as_str())
        var mine = listed.take() if listed else List[Int]()
        mine.append(i)
        _ = places.insert(host.as_str(), mine^)
    for h in range(len(places)):
        var alerts = List[Alert]()
        var at = places.value_at(h)
        for j in range(len(at)):
            alerts.append(observed[at[j]].alert.copy())
        try:
            out.append(_Fresh(HostId.parse(places.key_at(h)), alerts^))
        except _:
            continue
    return out^


def repair_run(id: String, host: HostId, group: String, reason: String, unix: UInt64) -> Run:
    """The repair run of the coordinator's for `host`, in the group `group` (empty: none), scheduled at `unix` with the id `id` for
    `reason`."""
    var run = Run(id.copy(), reason.copy(), String(COORDINATOR), unix)
    run.kinds.append(RunKind.REPAIR)
    run.host_ids.append(host.as_str())
    run.drain_deadline_secs = Optional[UInt64](0)
    run.take_last_host = True
    var turn = RunHost(host.as_str(), Step.WAITING, 0)
    turn.host_group = group.copy()
    turn.kinds.append(RunKind.REPAIR)
    run.hosts.append(turn^)
    return run^


def _entry(host: HostId, group: String, run_id: String, reason: String) -> AuditEntry:
    """The coordinator's `maintenance_schedule` entry of the repair run `run_id` of `host` in `group` (empty: none), for `reason`."""
    var entry = AuditEntry.new(String(COORDINATOR), String(MAINTENANCE_SCHEDULE))
    entry.node_id = Optional[String](host.as_str())
    if group != "":
        entry.host_group = Optional[String](group.copy())
    entry.reason = Optional[String](reason + " run " + run_id)
    return entry^


def repair_note(host: HostId, run_id: String, alert: Alert, unix: UInt64, boot_id: String) -> Record:
    """The coordinator's note that `alert` cordoned `host` for repair in the run `run_id` at `unix`, read in the boot `boot_id`
    (empty when unknown)."""
    var anchor = alert.said.events[0].copy()
    var what = _named(alert)
    var parts = List[String]()
    parts.append(host.as_str())
    parts.append("repair")
    parts.append(run_id.copy())
    parts.append(anchor.copy())
    var out = Record()
    out.host_id = host.as_str()
    out.event_id = digest_id("note", parts)
    out.time_unix = unix
    out.boot_id = boot_id.copy()
    out.component = alert.said.component.copy() if alert.said.component != "" else String("host")
    out.severity = "info"
    out.state = "event"
    out.source = String(SOURCE_COORDINATOR)
    out.code = String(CODE_NOTE)
    out.message = "cordoned for repair: " + what + "; drained and held until put back"
    out.raw = String(REPAIR_RAW) + run_id + " " + what
    out.about = anchor^
    out.by = String(COORDINATOR)
    return out^


def cordon_for_repair[
    B: Backend, E: EnrolledHosts, L: HardwareLog
](core: Core[B], enrolled: E, log: L, observed: List[Observed], facts: HealthFacts):
    """Cordons for repair each host of `observed` with an alert that cordons (`cordons`) and has not cordoned it yet, by the facts of
    host health the observation read: one change of the ops store that stores a repair run for each such host that has none, and adds
    the alerts to the reason of the one it has, audited `maintenance_schedule` by `coordinator`; then a note to each host's log for
    each alert. A change the store refuses, or a note that could not be written, is logged, and the next observation makes it again."""
    var fresh = _fresh(observed, facts)
    if len(fresh) == 0:
        return
    var groups = List[String]()
    for i in range(len(fresh)):
        var group = String()
        try:
            var held = enrolled.enrolled_host(fresh[i].host.as_str())
            if held:
                group = held.value().host_group.copy()
        except _:
            pass
        groups.append(group^)
    var unix = core.ops.unix_now()
    var run_ids = List[String]()
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        var audit = List[AuditEntry]()
        for i in range(len(fresh)):
            var name = fresh[i].host.as_str()
            var at = -1
            for r in range(len(open.state.maintenance_runs)):
                if holds_for_repair(open.state.maintenance_runs[r], name):
                    at = r
                    break
            if at >= 0:
                var reason = open.state.maintenance_runs[at].reason.copy()
                for a in range(len(fresh[i].alerts)):
                    var what = _named(fresh[i].alerts[a])
                    if what not in reason:
                        reason = cut(reason + "; " + what, MAX_REASON_BYTES)
                if reason != open.state.maintenance_runs[at].reason:
                    open.state.maintenance_runs[at].reason = reason.copy()
                    audit.append(_entry(fresh[i].host, groups[i], open.state.maintenance_runs[at].id, reason))
                run_ids.append(open.state.maintenance_runs[at].id.copy())
            else:
                var names = List[String]()
                for a in range(len(fresh[i].alerts)):
                    names.append(_named(fresh[i].alerts[a]))
                var reason = cut("repair: " + String("; ").join(names), MAX_REASON_BYTES)
                var id = new_id(open.state.maintenance_runs, unix)
                audit.append(_entry(fresh[i].host, groups[i], id, reason))
                open.state.maintenance_runs.append(repair_run(id, fresh[i].host, groups[i], reason, unix))
                prune(open.state.maintenance_runs, unix)
                run_ids.append(id^)
        if len(audit) == 0:
            core.ops.abandon(open^)
        else:
            _ = core.ops.land_many(open^, audit^)
    except why:
        warn["a repair cordon was not stored; the next observation tries again", _MODULE](Field("why", ArgStr(String(why))))
        return
    for i in range(len(fresh)):
        var boot = String()
        var last = facts.last.get(fresh[i].host.as_str())
        if last:
            boot = last.value().boot_id.copy()
        var notes = List[Record]()
        for a in range(len(fresh[i].alerts)):
            notes.append(repair_note(fresh[i].host, run_ids[i], fresh[i].alerts[a], unix, boot))
        try:
            write_own_records(core, enrolled, log, fresh[i].host, notes)
        except why:
            warn["a repair cordon's note was not written; the next observation writes it", _MODULE](
                Field("why", ArgStr(String(why))),
                Field("host", ArgStr(fresh[i].host.as_str())),
                Field("run", ArgStr(run_ids[i])),
            )
