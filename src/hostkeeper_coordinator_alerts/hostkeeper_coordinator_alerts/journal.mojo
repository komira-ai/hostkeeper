# =============================================================================
# journal.mojo -- the journal of the alerts of hosts: for every alert that names a host, an `alert_raised` record in the host's log
# when the alert is first observed and an `alert_cleared` record when it ends.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_journal.rs: `journal_alerts` (with `journal_host`, `key_of`, `raised`, `cleared`,
# `token_of` and `open_raised`). The journal reads the host's log, not the coordinator's memory: an alert is raised when the host's log
# holds no open `alert_raised` record (one no `alert_cleared` record is about) for it, and an open record whose alert is no longer found
# is cleared. So a restarted coordinator, or another one over the same database, neither raises an alert twice nor leaves one open.
# Every id is made by `digest_id` from the alert and its episode (its first record, else the second it was first observed), so two
# coordinators that write the same record write one.
#
# An alert is the same alert, for the journal, while its kind, host, service, version, request, other host, group and finding are: the
# key a record's `raw` holds (`alert <digest>`). An alert that ends and comes back is a new episode: a record of its own.
#
# Nothing is written when a log could not be read for the observation (`read` of `HealthFacts`): an alert derived from less than the log holds
# would clear what stands.
#
# Differences from the Rust: `journal_alerts` is a function of the parts of the coordinator it uses (the core, the enrollment and the
# log), not a method; the info line `alert=cleared` is a komira log line with the fields `kind`, `host` and `raised`.
# =============================================================================

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ordered import OrderedMap, OrderedSet
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import HostId
from log import ArgStr, Field, info, warn

from hostkeeper_coordinator_groups.seams import EnrolledHosts

from hostkeeper_coordinator_alerts.alerts import Alert, Observed
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts, severity_token
from hostkeeper_coordinator_alerts.log_records import (
    CODE_ALERT_CLEARED,
    CODE_ALERT_RAISED,
    SOURCE_COORDINATOR,
    digest_id,
    host_records,
    write_own_records,
)

comptime _MODULE = "hostkeeper_coordinator_alerts.journal"

comptime _HOST: StaticString = "host"
"""The component of a record about an alert that names none: the host itself."""


def key_of(alert: Alert) -> String:
    """The key of `alert` in the journal: a digest of what makes it the same alert."""
    var subject = alert.subject
    var parts = List[String]()
    parts.append(String(subject.kind.log_token()))
    parts.append(subject.host.copy())
    parts.append(subject.service.copy())
    parts.append(subject.version.copy())
    parts.append(subject.request.copy())
    parts.append(subject.other_host.copy())
    parts.append(subject.group.copy())
    parts.append(subject.finding.copy())
    return digest_id("key", parts)


def _raw_of(key: String) -> String:
    """The `raw` of the records about the alert whose key is `key`."""
    return "alert " + key


struct _Found(Copyable, Movable):
    """An alert that names the host being journaled, with its key and the `raw` of its records."""

    var key: String
    var raw: String
    var observed: Observed

    def __init__(out self, var key: String, var raw: String, var observed: Observed):
        self.key = key^
        self.raw = raw^
        self.observed = observed^


def _raised(observed: Observed, key: String, boot: String) -> Record:
    """The record that raises `observed`, whose key is `key`, on a host in the boot `boot`."""
    ref alert = observed.alert
    var episode = String(observed.first_unix)
    if len(alert.said.events) > 0:
        episode = alert.said.events[0].copy()
    var severity = alert.subject.kind.severity()
    if alert.said.severity:
        severity = alert.said.severity.value()
    var component = String(_HOST)
    if alert.said.component != "":
        component = alert.said.component.copy()
    var parts = List[String]()
    parts.append(key.copy())
    parts.append(episode^)
    var out = Record()
    out.event_id = digest_id("alert_raised", parts)
    out.time_unix = observed.first_unix
    out.boot_id = boot.copy()
    out.component = component^
    out.severity = severity_token(severity)
    out.state = "asserted"
    out.source = String(SOURCE_COORDINATOR)
    out.code = String(CODE_ALERT_RAISED)
    out.message = String(alert.subject.kind.log_token()) + ": " + alert.message
    out.raw = _raw_of(key)
    return out^


def token_of(raised: Record) -> String:
    """The kind token of the alert the record `raised` raised: its message's first words."""
    var bytes = raised.message.as_bytes()
    for i in range(len(bytes) - 1):
        if bytes[i] == 58 and bytes[i + 1] == 32:
            return String(raised.message[byte=0:i])
    return raised.message.copy()


def _cleared(raised: Record, now: UInt64, boot: String) -> Record:
    """The record that ends the alert `raised` raised, at `now`, on a host in the boot `boot`."""
    var parts = List[String]()
    parts.append(raised.event_id.copy())
    var out = Record()
    out.event_id = digest_id("alert_cleared", parts)
    out.time_unix = now
    out.boot_id = boot.copy()
    out.component = raised.component.copy()
    out.severity = "info"
    out.state = "deasserted"
    out.source = String(SOURCE_COORDINATOR)
    out.code = String(CODE_ALERT_CLEARED)
    out.message = token_of(raised) + ": ended"
    out.raw = raised.raw.copy()
    out.about = raised.event_id.copy()
    return out^


def _open_raised(records: List[Record]) -> List[Record]:
    """The `alert_raised` records of `records` that no `alert_cleared` record is about."""
    var ended = OrderedSet()
    for i in range(len(records)):
        if records[i].code == String(CODE_ALERT_CLEARED):
            _ = ended.insert(records[i].about)
    var out = List[Record]()
    for i in range(len(records)):
        if (
            records[i].code == String(CODE_ALERT_RAISED)
            and records[i].source == String(SOURCE_COORDINATOR)
            and not ended.contains(records[i].event_id)
        ):
            out.append(records[i].copy())
    return out^


def journal_alerts[
    B: Backend, E: EnrolledHosts, L: HardwareLog
](core: Core[B], enrolled: E, log: L, observed: List[Observed], facts: HealthFacts):
    """Writes the journal of `observed`, the alerts an observation found, given the facts `facts` it read: for each host that is
    heard or that an alert names, a raising for each alert of the host with no open raising in its log, and a clearing, with its
    info line, for each open raising whose alert was not found. A host whose log cannot be written is logged and left; the next
    observation does it again. Nothing is done when `facts` says a log was not read."""
    if not facts.read:
        return
    var hosts = OrderedSet()
    var named = OrderedMap[List[Int]]()
    for i in range(len(observed)):
        var name = observed[i].alert.subject.host
        try:
            _ = HostId.parse(name)
        except _:
            continue
        var held = named.get(name)
        var places = held.take() if held else List[Int]()
        places.append(i)
        _ = named.insert(name, places^)
        _ = hosts.insert(name)
    var logged = facts.records.hosts()
    for i in range(len(logged)):
        _ = hosts.insert(logged[i])
    for i in range(len(hosts)):
        var name = hosts.key_at(i)
        var current = List[Observed]()
        var places = named.get(name)
        if places:
            var list = places.take()
            for j in range(len(list)):
                current.append(observed[list[j]].copy())
        _journal_host(core, enrolled, log, name, current, facts)


def _journal_host[
    B: Backend, E: EnrolledHosts, L: HardwareLog
](core: Core[B], enrolled: E, log: L, name: String, current: List[Observed], facts: HealthFacts):
    """The journal of one host: `current` are the alerts that name it."""
    var host: HostId
    try:
        host = HostId.parse(name)
    except _:
        return
    var records = List[Record]()
    var held = facts.records.get(name)
    if held:
        records = held.take()
    else:
        try:
            records = host_records(log, host)
        except why:
            warn[
                "the hardware event log of a host an alert names could not be read: its alerts are not journaled", _MODULE
            ](Field("host_id", ArgStr(name)), Field("why", ArgStr(String(why))))
            return
    var boot = String()
    var last = facts.last.get(name)
    if last:
        boot = last.value().boot_id.copy()
    var found = List[_Found]()
    for i in range(len(current)):
        var key = key_of(current[i].alert)
        found.append(_Found(key.copy(), _raw_of(key), current[i].copy()))
    var open = _open_raised(records)
    var standing = OrderedSet()
    for i in range(len(open)):
        _ = standing.insert(open[i].raw)
    var written = List[Record]()
    var found_raws = OrderedSet()
    for i in range(len(found)):
        _ = found_raws.insert(found[i].raw)
        if not standing.contains(found[i].raw):
            written.append(_raised(found[i].observed, found[i].key, boot))
    var ended = List[Record]()
    for i in range(len(open)):
        if not found_raws.contains(open[i].raw):
            ended.append(open[i].copy())
    var now = core.ops.unix_now()
    for i in range(len(ended)):
        written.append(_cleared(ended[i], now, boot))
    if len(written) == 0:
        return
    try:
        write_own_records(core, enrolled, log, host, written)
    except why:
        warn["the alerts of a host could not be journaled in its log: the next observation tries again", _MODULE](
            Field("host_id", ArgStr(name)), Field("why", ArgStr(String(why)))
        )
        return
    for i in range(len(ended)):
        info["alert cleared", _MODULE](
            Field("alert", ArgStr("cleared")),
            Field("kind", ArgStr(token_of(ended[i]))),
            Field("host", ArgStr(name)),
            Field("raised", ArgStr(ended[i].event_id)),
            Field("message", ArgStr(ended[i].message)),
        )
