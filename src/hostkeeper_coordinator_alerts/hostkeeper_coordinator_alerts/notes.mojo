# =============================================================================
# notes.mojo -- `Alerts.Acknowledge` and `Alerts.Rebaseline`: what an operator says of an alert or of a host's capacity, with notes on
# what was done.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_notes.rs (docs/design/host-health-alerts.md, section 5.2): `acknowledge_alert`,
# `rebaseline_host`, and their notes, finding, audit and log writes.
#
# Each call is any operator's (a CI token is refused), needs notes of 1 to 120 bytes once trimmed with no control character, writes one
# audit entry under the caller's name (the notes as its reason) and then a `note` record to the host's hardware event log: source
# `operator`, `by` the operator, `about` the first record of the alert (or of the capacity assertion a rebaseline ended), `message` the
# notes. The log is the history: an acknowledgement is a note whose `raw` names the alert's kind, severity, boot and finding
# (`acknowledge <kind> <severity> <boot or -> <finding>`), which the alert derivation reads back; nothing else is stored.
#
# The audit entry is written first. When the log then cannot be written the call is `store_failed` and the entry stands: asking again
# is safe, as a note's id is made from its host, finding, kind, second, operator and notes, so the same call in one second writes one
# record.
#
# Refusals, in the order they are judged: `unauthorized`, `forbidden`; `notes_required` (none, or only white space); `invalid_request`
# (notes over 120 bytes or with a control character, a host id that is no node id, for an acknowledgement a finding that is empty, over
# 96 bytes or has a control character); `unknown_alert` (the host has no current alert with that finding), `unknown_host` (a rebaseline
# of a host the coordinator holds no baseline of, or no capacity report); `audit_unavailable` (nothing changed); `store_failed`.
#
# Differences from the Rust:
# - the calls are functions of the parts of the coordinator they use (as `list_alerts` is), and a refusal is raised as `AlertsRefused`.
# - the notes are trimmed of Unicode white space as Rust's `str::trim` trims them (`_trimmed`), and a control character is a Unicode
#   `Cc` one.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.alert_notes import (
    AcknowledgeAlertRequest,
    AcknowledgeAlertResponse,
    RebaselineHostRequest,
    RebaselineHostResponse,
)
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import AlertsRefusal
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.seams import Seams
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_groups.service_health import UnhealthyStore
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import ALERT_ACKNOWLEDGE, ALERT_REBASELINE
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode

from hostkeeper_coordinator_alerts.alerts import Alert
from hostkeeper_coordinator_alerts.baseline import Capacity
from hostkeeper_coordinator_alerts.baseline_store import BaselineStore, RebaselineError, rebaseline_capacity
from hostkeeper_coordinator_alerts.enrollment_read import EnrollmentRead
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_alerts import severity_token
from hostkeeper_coordinator_alerts.log_records import CODE_NOTE, SOURCE_OPERATOR, digest_id, write_own_records
from hostkeeper_coordinator_alerts.observe import AlertsRefused, Reads, find_alerts
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime _MODULE = "hostkeeper_coordinator_alerts.notes"
comptime _R = AlertsRefusal

comptime MAX_NOTES_BYTES: Int = 120
"""The longest notes of a call, in bytes once trimmed: a record's message is 120 bytes at most."""

comptime MAX_FINDING_BYTES: Int = 96
"""The longest finding of an acknowledgement, in bytes."""

comptime _HOST: StaticString = "host"
"""The component of a note whose alert names none."""

comptime _MEMORY: StaticString = "memory"
"""The component of the note of a rebaseline: what it re-judges is the host's capacity."""


def _white_at(bytes: Span[UInt8, _], at: Int) -> Int:
    """The length in bytes of the white-space character (Unicode `White_Space`) that starts at `at`; 0 when none does."""
    var c = Int(bytes[at])
    if c == 32 or (c >= 9 and c <= 13):
        return 1
    var left = len(bytes) - at
    if c == 0xC2 and left >= 2:
        var d = Int(bytes[at + 1])
        return 2 if d == 0x85 or d == 0xA0 else 0
    if c == 0xE1 and left >= 3:
        return 3 if Int(bytes[at + 1]) == 0x9A and Int(bytes[at + 2]) == 0x80 else 0
    if c == 0xE2 and left >= 3:
        var d = Int(bytes[at + 1])
        var e = Int(bytes[at + 2])
        if d == 0x80 and ((e >= 0x80 and e <= 0x8A) or e == 0xA8 or e == 0xA9 or e == 0xAF):
            return 3
        return 3 if d == 0x81 and e == 0x9F else 0
    if c == 0xE3 and left >= 3:
        return 3 if Int(bytes[at + 1]) == 0x80 and Int(bytes[at + 2]) == 0x80 else 0
    return 0


def _char_len(lead: Int) -> Int:
    """The length in bytes of the UTF-8 character whose first byte is `lead`."""
    if lead >= 0xF0:
        return 4
    if lead >= 0xE0:
        return 3
    if lead >= 0xC0:
        return 2
    return 1


def _trimmed(text: String) -> String:
    """`text` without the white space at its start and its end, as Rust's `str::trim` takes it off."""
    var bytes = text.as_bytes()
    var first = -1
    var end = 0
    var at = 0
    while at < len(bytes):
        var white = _white_at(bytes, at)
        if white > 0:
            at += white
            continue
        if first < 0:
            first = at
        at += _char_len(Int(bytes[at]))
        end = at
    if first < 0:
        return String()
    return String(text[byte=first:end])


def _has_control(text: String) -> Bool:
    """Whether `text` holds a control character (Unicode category Cc): U+0000 to U+001F, U+007F, or U+0080 to U+009F."""
    var bytes = text.as_bytes()
    for at in range(len(bytes)):
        var c = Int(bytes[at])
        if c < 0x20 or c == 0x7F:
            return True
        if c == 0xC2 and at + 1 < len(bytes) and Int(bytes[at + 1]) >= 0x80 and Int(bytes[at + 1]) <= 0x9F:
            return True
    return False


def notes_of(text: String) raises AlertsRefused -> String:
    """`text` as notes: trimmed, 1 to `MAX_NOTES_BYTES` bytes with no control character. Raises `notes_required` or
    `invalid_request`."""
    var notes = _trimmed(text)
    if notes.byte_length() == 0:
        raise AlertsRefused(_R.ALERTS_REFUSAL_NOTES_REQUIRED)
    if notes.byte_length() > MAX_NOTES_BYTES or _has_control(notes):
        raise AlertsRefused(_R.ALERTS_REFUSAL_INVALID_REQUEST)
    return notes^


def finding_of(text: String) raises AlertsRefused -> String:
    """`text` as a finding: 1 to `MAX_FINDING_BYTES` bytes with no control character. Raises `invalid_request`."""
    if text.byte_length() == 0 or text.byte_length() > MAX_FINDING_BYTES or _has_control(text):
        raise AlertsRefused(_R.ALERTS_REFUSAL_INVALID_REQUEST)
    return text.copy()


def _host_of(text: String) raises AlertsRefused -> HostId:
    """The host id `text`, or `invalid_request`."""
    try:
        return HostId.parse(text)
    except _:
        raise AlertsRefused(_R.ALERTS_REFUSAL_INVALID_REQUEST)


def _operator_of(caller: Caller) raises AlertsRefused -> Operator:
    """The operator who calls: `unauthorized` or `forbidden` for anyone else."""
    try:
        return caller.operator()
    except denied:
        raise AlertsRefused(refusal_of[AlertsRefusal](denied).value)


def alert_severity(alert: Alert) -> String:
    """The token of the severity `alert` has: its own, else its kind's."""
    if alert.said.severity:
        return severity_token(alert.said.severity.value())
    return severity_token(alert.subject.kind.severity())


def _note_of(host: HostId, by: String, unix: UInt64, text: String, boot_id: String) -> Record:
    """The note `text` of `by` about `host` at `unix`, read in the boot `boot_id` (empty when unknown), with every field a note has
    but its id, component, `about` and `raw`."""
    var out = Record()
    out.host_id = host.as_str()
    out.time_unix = unix
    out.boot_id = boot_id.copy()
    out.severity = "info"
    out.state = "event"
    out.source = String(SOURCE_OPERATOR)
    out.code = String(CODE_NOTE)
    out.message = text.copy()
    out.by = by.copy()
    return out^


def _audited_note[
    B: Backend
](core: Core[B], by: Operator, action: String, host: HostId, notes: String) raises AlertsRefused -> AuditEntry:
    """The audit entry of `action` by `by` about `host`, with `notes` as its reason, written to the ops store: no state changes with
    it. Raises `audit_unavailable` when the audit line could not be appended, `store_failed` for any other failure."""
    var entry = AuditEntry.of(by, action)
    entry.node_id = Optional[String](host.as_str())
    entry.reason = Optional[String](notes.copy())
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        return core.ops.land(open^, entry^)
    except why:
        error["an operator's change could not be written: nothing changed", _MODULE](Field("why", ArgStr(String(why))))
        if why.kind == OpsError.AUDIT_UNAVAILABLE:
            raise AlertsRefused(_R.ALERTS_REFUSAL_AUDIT_UNAVAILABLE)
        raise AlertsRefused(_R.ALERTS_REFUSAL_STORE_FAILED)


def _write_note[
    B: Backend, E: EnrolledHosts, L: HardwareLog
](core: Core[B], enrolled: E, log: L, host: HostId, records: List[Record]) raises AlertsRefused:
    """Writes `records`, notes, to the log of `host`; `store_failed` when it cannot be."""
    try:
        write_own_records(core, enrolled, log, host, records)
    except why:
        error["the note could not be written to the host's log", _MODULE](
            Field("why", ArgStr(String(why))), Field("host", ArgStr(host.as_str()))
        )
        raise AlertsRefused(_R.ALERTS_REFUSAL_STORE_FAILED)


def _last_boot(reads: Reads, host: HostId) -> String:
    """The boot the last health `host` sent names; empty when it sent none or names none."""
    var last = reads.health.last(host)
    if last:
        return last.value().boot_id.copy()
    return String()


def acknowledge_alert[
    B: Backend,
    E: EnrolledHosts,
    EN: EnrollmentRead,
    L: HardwareLog,
    U: UnhealthyStore,
    K: KnownReleases,
    H: XcodeHeld,
    F: StoreFs,
    S: Seams,
](
    core: Core[B],
    enrolled: E,
    mut enrollment: EN,
    log: L,
    unhealthy: U,
    mut xcode: Xcode[K, H, F],
    mut seams: S,
    reads: Reads,
    thresholds: Thresholds,
    caller: Caller,
    request: AcknowledgeAlertRequest,
) raises AlertsRefused -> AcknowledgeAlertResponse:
    """`Alerts.Acknowledge`: writes the note that flags each current alert of `request.host_id` whose finding is `request.finding`
    acknowledged, and audits it `alert_acknowledge`. The alert is still derived; it comes back unacknowledged on a new boot of the host
    or a worse severity. The answer is the audit entry. Raises `unauthorized`, `forbidden`, `notes_required`, `invalid_request`,
    `unknown_alert` (the host has no current alert with that finding), `audit_unavailable` (nothing changed), `store_failed` (the
    alerts could not be read, the audit could not be written, or the log could not be written: the entry then stands)."""
    var by = _operator_of(caller)
    var notes = notes_of(request.notes)
    var host = _host_of(request.host_id)
    var finding = finding_of(request.finding)
    var found: Tuple[List[Alert], UInt64]
    try:
        found = find_alerts(core, enrolled, enrollment, log, unhealthy, xcode, seams, reads, thresholds)
    except why:
        error["the alerts could not be read: nothing is acknowledged", _MODULE](Field("why", ArgStr(String(why))))
        raise AlertsRefused(_R.ALERTS_REFUSAL_STORE_FAILED)
    var named = List[Alert]()
    var alerts = found[0].copy()
    for i in range(len(alerts)):
        if alerts[i].subject.host == host.as_str() and alerts[i].subject.finding == finding:
            named.append(alerts[i].copy())
    if len(named) == 0:
        raise AlertsRefused(_R.ALERTS_REFUSAL_UNKNOWN_ALERT)
    var done = _audited_note(core, by, String(ALERT_ACKNOWLEDGE), host, notes)
    var unix = core.ops.unix_now()
    var boot = _last_boot(reads, host)
    var records = List[Record]()
    for i in range(len(named)):
        var kind = String(named[i].subject.kind.log_token())
        ref said = named[i].said
        var boot_word = boot.copy() if boot.byte_length() > 0 else String("-")
        var parts = List[String]()
        parts.append(host.as_str())
        parts.append(finding.copy())
        parts.append(kind.copy())
        parts.append(String(unix))
        parts.append(by.name())
        parts.append(notes.copy())
        var record = _note_of(host, by.name(), unix, notes, boot)
        record.event_id = digest_id("note", parts)
        record.component = said.component.copy() if said.component != "" else String(_HOST)
        record.about = said.events[0].copy() if len(said.events) > 0 else String()
        record.raw = "acknowledge " + kind + " " + alert_severity(named[i]) + " " + boot_word + " " + finding
        records.append(record^)
    _write_note(core, enrolled, log, host, records)
    return AcknowledgeAlertResponse(Optional[ProtoEntry](entry_proto(done)))


def rebaseline_host[
    B: Backend, E: EnrolledHosts, L: HardwareLog, S: BaselineStore
](
    core: Core[B],
    enrolled: E,
    log: L,
    baselines: S,
    reads: Reads,
    caller: Caller,
    request: RebaselineHostRequest,
) raises AlertsRefused -> RebaselineHostResponse:
    """`Alerts.Rebaseline`: replaces `request.host_id`'s capacity baseline by its last report, confirmed, ends each capacity
    assertion it held open (`rebaseline_capacity`), audits it `alert_rebaseline`, and writes the note. The answer is the audit entry.
    Raises `unauthorized`, `forbidden`, `notes_required`, `invalid_request`, `unknown_host` (the coordinator holds no baseline of the
    host, or no capacity report of it), `audit_unavailable` (nothing changed), `store_failed` (the baseline could not be read or
    written, or the log could not be written: the audit entry then stands, and so does a baseline already replaced)."""
    var by = _operator_of(caller)
    var notes = notes_of(request.notes)
    var host = _host_of(request.host_id)
    var has_report = False
    try:
        var held = baselines.get(host.as_str())
        has_report = Bool(held) and not (held.value().last == Capacity())
    except why:
        error["the baseline could not be read: nothing is rebaselined", _MODULE](Field("why", ArgStr(String(why))))
        raise AlertsRefused(_R.ALERTS_REFUSAL_STORE_FAILED)
    if not has_report:
        raise AlertsRefused(_R.ALERTS_REFUSAL_UNKNOWN_HOST)
    var done = _audited_note(core, by, String(ALERT_REBASELINE), host, notes)
    var ended: List[String]
    try:
        ended = rebaseline_capacity(core, enrolled, log, baselines, host)
    except why:
        if why.kind == RebaselineError.NO_BASELINE:
            raise AlertsRefused(_R.ALERTS_REFUSAL_UNKNOWN_HOST)
        error["the baseline could not be replaced", _MODULE](Field("why", ArgStr(String(why))))
        raise AlertsRefused(_R.ALERTS_REFUSAL_STORE_FAILED)
    var unix = core.ops.unix_now()
    var boot = _last_boot(reads, host)
    var parts = List[String]()
    parts.append(host.as_str())
    parts.append(String())
    parts.append("rebaseline")
    parts.append(String(unix))
    parts.append(by.name())
    parts.append(notes.copy())
    var note = _note_of(host, by.name(), unix, notes, boot)
    note.event_id = digest_id("note", parts)
    note.component = String(_MEMORY)
    note.about = ended[0].copy() if len(ended) > 0 else String()
    note.raw = "rebaseline"
    var records = List[Record]()
    records.append(note^)
    _write_note(core, enrolled, log, host, records)
    return RebaselineHostResponse(Optional[ProtoEntry](entry_proto(done)))
