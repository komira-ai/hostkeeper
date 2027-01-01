# =============================================================================
# testing_notes.mojo -- what the tests of the repair cordon, `Alerts.Acknowledge` and `Alerts.Rebaseline` are written with.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/alerts_notes_tests.rs (`world`, `fault`, `dimm`, `write`, `notes`, `audited`,
# `alert_of`, `ack`, `rebase`, `acknowledge`, `short_baseline`, `short_record`, `FlakyBaselines`) and alerts_repair_tests.rs (`alert`,
# `runs`, `scheduled`, `repair_notes`, `observe`, `fault_of`). No production module imports this one; it is a public module, since a
# test file cannot import a sibling test file.
#
# Differences from the Rust:
# - the coordinator is a `MaintRig` (the groups' world with the reports of maintenance kept) with a `Station`, a book over no rows and
#   the baselines in memory that fail as a test says (`FlakyBaselines`); its time is `NOW`, the maintenance rig's.
# - the calls answer the number of the refusal, or `NONE` (-1) when the call is taken; a test that needs the answer asks for it.
# =============================================================================

from std.memory import ArcPointer

from proto_codec import encode_proto

from hostkeeper_proto.alert_notes import (
    AcknowledgeAlertRequest,
    AcknowledgeAlertResponse,
    RebaselineHostRequest,
    RebaselineHostResponse,
)
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertSeverity
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.caller import Caller, entry_proto
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_maintenance.testing_calls import MaintRig, UNIX, none
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_SCHEDULE
from hostkeeper_coordinator_store.maintenance_runs import Run
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.alerts import Alert, Observed, Said, Subject
from hostkeeper_coordinator_alerts.baseline import Capacity, HostBaseline, Open
from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, BaselineStore, MemoryBaselines
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts
from hostkeeper_coordinator_alerts.log_records import host_records, write_own_records
from hostkeeper_coordinator_alerts.notes import acknowledge_alert, rebaseline_host
from hostkeeper_coordinator_alerts.repair import cordon_for_repair
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime NOW: UInt64 = UNIX
"""The time the coordinators of these tests read."""

comptime NONE: Int = -1
"""What a call answers when it is taken."""

comptime FINDING = "memory_uncorrectable/DIMM D1"
"""The finding of the alert of DIMM D1 the tests acknowledge."""

comptime NOTES = "replaced DIMM D1"
"""The notes of the calls that are not about the notes."""

comptime NAMED = "hardware_fault memory_uncorrectable/DIMM D1"
"""The kind and finding of the alert of DIMM D1, as a repair run's reason and a repair note name it."""


def host(name: String) raises -> HostId:
    """The host `name`."""
    return HostId.parse(name)


def fault(
    event_id: String, time_unix: UInt64, component: String, code: String, subject: String, severity: String
) -> Record:
    """A record of a fault a daemon read of `component`, `code` and `subject`, as `severity`."""
    var out = Record()
    out.event_id = event_id.copy()
    out.time_unix = time_unix
    out.component = component.copy()
    out.subject = subject.copy()
    out.severity = severity.copy()
    out.state = "event"
    out.source = "sel"
    out.code = code.copy()
    out.message = code + " on " + subject
    return out^


def dimm(event_id: String, time_unix: UInt64, name: String) -> Record:
    """The record of an uncorrectable error of DIMM `name`."""
    return fault(event_id, time_unix, "memory", "memory_uncorrectable", name, "critical")


def capacity_of(mem_total_kib: UInt64) -> Capacity:
    """A capacity of `mem_total_kib` of memory and nothing else."""
    var out = Capacity()
    out.mem_total_kib = mem_total_kib
    return out^


def short_baseline() -> HostBaseline:
    """The baseline of a 256 GiB host that lost 16 GiB: its highest report, the one it sent last, the 16 modules its inventory record
    names, and one open `capacity_short`."""
    var out = HostBaseline()
    out.installed_memory_bytes = 274_877_906_944
    out.memory_modules = 16
    out.high = capacity_of(268_320_876)
    out.last = capacity_of(251_543_660)
    out.boot_id = "b7c1"
    out.boot_first_unix = NOW - 3_600
    out.open.append(Open("memory", "memory", "baseline:short"))
    return out^


def short_record() -> Record:
    """The record that asserts the short memory `short_baseline` holds open."""
    var out = Record()
    out.event_id = "baseline:short"
    out.time_unix = NOW - 3_600
    out.component = "memory"
    out.subject = "memory"
    out.severity = "warning"
    out.state = "asserted"
    out.source = "baseline"
    out.code = "capacity_short"
    out.message = "Memory 16 GiB short"
    return out^


struct _Mode(Movable):
    var reads_fail: Bool
    var writes_fail: Bool
    var vanishes: Bool
    """Whether reads answer that nothing is held once `left` reads were answered."""
    var left: Int

    def __init__(out self):
        self.reads_fail = False
        self.writes_fail = False
        self.vanishes = False
        self.left = 0


struct FlakyBaselines(BaselineStore, Copyable, Movable):
    """Baselines in memory that fail as the test says: the store of a coordinator whose database answers badly. Its copies are one
    store."""

    var inner: MemoryBaselines
    var mode: ArcPointer[_Mode]

    def __init__(out self):
        self.inner = MemoryBaselines()
        self.mode = ArcPointer[_Mode](_Mode())

    def whole(self):
        """From now on, fail no more."""
        self.mode[].reads_fail = False
        self.mode[].writes_fail = False
        self.mode[].vanishes = False
        self.mode[].left = 0

    def reads_fail(self):
        """From now on, every read fails."""
        self.whole()
        self.mode[].reads_fail = True

    def writes_fail(self):
        """From now on, every write fails."""
        self.whole()
        self.mode[].writes_fail = True

    def vanishes_after(self, reads: Int):
        """From now on, `reads` reads of a host answer what is held; after them every read answers that nothing is."""
        self.whole()
        self.mode[].vanishes = True
        self.mode[].left = reads

    def get(self, host: String) raises BaselineFailure -> Optional[HostBaseline]:
        if self.mode[].reads_fail:
            raise BaselineFailure("the table cannot be read")
        if self.mode[].vanishes:
            if self.mode[].left == 0:
                return Optional[HostBaseline]()
            self.mode[].left -= 1
        return self.inner.get(host)

    def all(self) raises BaselineFailure -> OrderedMap[HostBaseline]:
        if self.mode[].reads_fail:
            raise BaselineFailure("the table cannot be read")
        return self.inner.all()

    def put(self, host: String, baseline: HostBaseline) raises BaselineFailure:
        if self.mode[].writes_fail:
            raise BaselineFailure("the table cannot be written")
        self.inner.put(host, baseline)


struct NoteRig(Movable):
    """A coordinator with the host `d1` heard, over a log and baselines that can fail, and what observes and calls it."""

    var rig: MaintRig
    var station: Station
    var book: Book[NoRows]
    var baselines: FlakyBaselines

    def __init__(out self) raises:
        """A coordinator whose time is `NOW`, that has heard the host `d1`."""
        self.rig = MaintRig()
        self.station = Station()
        self.book = Book[NoRows](Thresholds())
        self.baselines = FlakyBaselines()
        self.rig.hear("d1", True, none())

    # ---- the log -----------------------------------------------------------------------------

    def write(self, name: String, var records: List[Record]) raises:
        """Writes `records` to the log of `name` as the coordinator's own records."""
        write_own_records(self.rig.farm.world.rig.c.core, self.rig.farm.world.enrolled, self.station.log, host(name), records)

    def records_of(self, name: String) raises -> List[Record]:
        """Every record of `name`'s log, oldest first."""
        var read = host_records(self.station.log, host(name))
        read.reverse()
        return read^

    def notes(self) raises -> List[Record]:
        """Every record of `d1`'s log a person wrote, oldest first."""
        var out = List[Record]()
        var all = self.records_of("d1")
        for i in range(len(all)):
            if all[i].source == "operator":
                out.append(all[i].copy())
        return out^

    def repair_notes(self, name: String) raises -> List[Record]:
        """The coordinator's repair notes of `name`'s log, oldest first."""
        var out = List[Record]()
        var all = self.records_of(name)
        for i in range(len(all)):
            if all[i].source == "coordinator" and all[i].code == "note":
                out.append(all[i].copy())
        return out^

    # ---- the alerts --------------------------------------------------------------------------

    def observe(mut self) raises -> List[Observed]:
        """Observes the alerts."""
        return self.station.observe(self.rig.farm.world, self.book)

    def listed(mut self) raises -> List[ProtoAlert]:
        """The alerts `Alerts.List` answers."""
        return self.station.list(self.rig.farm.world, self.book).alerts.copy()

    def alert_of(mut self, kind: Int, finding: String) raises -> Optional[ProtoAlert]:
        """The alert of the kind whose number is `kind` with `finding`."""
        var all = self.listed()
        for i in range(len(all)):
            if all[i].kind.value == kind and all[i].finding == finding:
                return Optional[ProtoAlert](all[i].copy())
        return Optional[ProtoAlert]()

    def cordon(self, observed: List[Observed], facts: HealthFacts):
        """`cordon_for_repair` of `observed`, over the facts `facts`."""
        cordon_for_repair(
            self.rig.farm.world.rig.c.core, self.rig.farm.world.enrolled, self.station.log, observed, facts
        )

    # ---- the store ---------------------------------------------------------------------------

    def runs(self) -> List[Run]:
        """The maintenance runs the coordinator holds."""
        return self.rig.runs()

    def scheduled(self) raises -> List[AuditEntry]:
        """The `maintenance_schedule` entries of the audit, oldest first."""
        var out = List[AuditEntry]()
        var all = self.rig.audit()
        for i in range(len(all)):
            if all[i].action == String(MAINTENANCE_SCHEDULE):
                out.append(all[i].copy())
        return out^

    def audited(self) raises -> List[AuditEntry]:
        """The audit entries of the alerts' two actions, oldest first."""
        var out = List[AuditEntry]()
        var all = self.rig.audit()
        for i in range(len(all)):
            if all[i].action.startswith("alert_"):
                out.append(all[i].copy())
        return out^

    # ---- the calls ---------------------------------------------------------------------------

    def ack_as(mut self, who: Caller, name: String, finding: String, notes: String) raises -> Int:
        """The number of the refusal of an acknowledgement of `finding` of `name` by `who`, or `NONE`."""
        var seams = self.rig.farm.world.group_seams()
        try:
            _ = acknowledge_alert(
                self.rig.farm.world.rig.c.core,
                self.rig.farm.world.enrolled,
                self.station.enrollment,
                self.station.log,
                self.station.unhealthy,
                self.station.xcode,
                seams,
                self.station.reads,
                Thresholds(),
                who,
                AcknowledgeAlertRequest(name.copy(), finding.copy(), notes.copy()),
            )
        except refused:
            return refused.number
        return NONE

    def ack(mut self, name: String, finding: String, notes: String) raises -> Int:
        """`ack_as` the operator."""
        return self.ack_as(caller(), name, finding, notes)

    def acknowledge(mut self, finding: String) raises -> AcknowledgeAlertResponse:
        """`Alerts.Acknowledge` of `finding` of `d1` as an operator, with `NOTES`; raises when it is refused."""
        return self.acknowledge_with_notes(finding, String(NOTES))

    def acknowledge_with_notes(mut self, finding: String, notes: String) raises -> AcknowledgeAlertResponse:
        """`Alerts.Acknowledge` of `finding` of `d1` as an operator, with `notes`; raises when it is refused."""
        var seams = self.rig.farm.world.group_seams()
        try:
            return acknowledge_alert(
                self.rig.farm.world.rig.c.core,
                self.rig.farm.world.enrolled,
                self.station.enrollment,
                self.station.log,
                self.station.unhealthy,
                self.station.xcode,
                seams,
                self.station.reads,
                Thresholds(),
                caller(),
                AcknowledgeAlertRequest("d1", finding.copy(), notes.copy()),
            )
        except refused:
            raise Error("Alerts.Acknowledge refused: ", refused.number)

    def rebase_as(self, who: Caller, name: String, notes: String) raises -> Int:
        """The number of the refusal of a rebaseline of `name` by `who`, or `NONE`."""
        try:
            _ = rebaseline_host(
                self.rig.farm.world.rig.c.core,
                self.rig.farm.world.enrolled,
                self.station.log,
                self.baselines,
                self.station.reads,
                who,
                RebaselineHostRequest(name.copy(), notes.copy()),
            )
        except refused:
            return refused.number
        return NONE

    def rebase(self, name: String, notes: String) raises -> Int:
        """`rebase_as` the operator."""
        return self.rebase_as(caller(), name, notes)

    def rebaselined(self, name: String, notes: String) raises -> RebaselineHostResponse:
        """`Alerts.Rebaseline` of `name` as an operator; raises when it is refused."""
        try:
            return rebaseline_host(
                self.rig.farm.world.rig.c.core,
                self.rig.farm.world.enrolled,
                self.station.log,
                self.baselines,
                self.station.reads,
                caller(),
                RebaselineHostRequest(name.copy(), notes.copy()),
            )
        except refused:
            raise Error("Alerts.Rebaseline refused: ", refused.number)


def same_entry(answered: Optional[ProtoEntry], held: AuditEntry) raises -> Bool:
    """Whether `answered` is the audit entry `held` as the ring holds it."""
    return Bool(answered) and encode_proto(answered.value()) == encode_proto(entry_proto(held))


def alert_of_kind(
    kind: Kind, component: String, severity: Optional[Int], events: List[String], host_name: String = "d1"
) -> Alert:
    """An alert of `kind` of `host_name` about `component`, at `severity` (an `AlertSeverity` number), from the records `events`."""
    var subject = Subject.of(kind, host=host_name, finding=component + "/x")
    var said = Said()
    if severity:
        said.severity = Optional[AlertSeverity](AlertSeverity(severity.value()))
    said.events = events.copy()
    said.component = component.copy()
    return Alert(subject^, host_name + ": something", said^)


def sorted_strings(var texts: List[String]) -> List[String]:
    """`texts` in byte order."""
    for i in range(1, len(texts)):
        var at = i
        while at > 0 and texts[at] < texts[at - 1]:
            var lower = texts[at].copy()
            texts[at] = texts[at - 1].copy()
            texts[at - 1] = lower^
            at -= 1
    return texts^
