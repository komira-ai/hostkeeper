# =============================================================================
# observe.mojo -- the observation of the alerts: find every alert now, note them in the book, write the journal, and answer
# `Alerts.List`.
# =============================================================================
#
# Ports the `impl Coordinator` of crates/hostkeeper-coordinator/src/alerts.rs: `find_alerts_with_facts` (the reading of the
# parts of the coordinator that the alerts derive from, and `derive_in`), `find_alerts`, `observe_alerts` and `list_alerts`.
#
# `observe_alerts` is one tick: the host that was silent past its `return_secs` is stored not back (`note_not_back`), the alerts are
# found and noted in the book (each one the last observation did not find is logged), and the journal of the alerts of hosts is
# written (`journal_alerts`). The alert of bad hardware then cordons its host for repair (`cordon_for_repair`, repair.mojo), after the
# journal, as the Rust does.
#
# Differences from the Rust:
# - The parts of the coordinator the alerts read are arguments: the core, the enrollment of the hosts (`EnrolledHosts`) and of the
#   requests (`EnrollmentRead`), the hardware event log, the store of when services became unhealthy, Xcode, the seams the fleet
#   refreshes its marks through, and `Reads`, what the coordinator holds in memory.
# - The interval (`OBSERVE_EVERY`, alerts.mojo) is the caller's: `observe_every` is step H14's loop over this tick, and an
#   observation that cannot read the enrollment store raises `StoreError` for the caller to log at error.
# - `list_alerts` takes the caller and raises `AlertsRefused`, which `refusal()` makes the generated `AlertsRefusal` of.
# - The Rust holds the fleet's lock from reading the hosts heard to the derivation; here the lock is held around each read of the
#   fleet alone (the core's `due_facts` takes it itself), as no other thread observes.
#
# Not here: `observe_every` (step H14's).
# =============================================================================

from log import ArgStr, Field, error, warn

from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_proto.agent import PrerequisitesReport
from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertsRefusal, ListAlertsRequest, ListAlertsResponse
from hostkeeper_wire import HostId, Version

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.caller import Caller, Denied, refusal_of
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.seams import Seams
from hostkeeper_coordinator_groups.placements import HostRun
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_coordinator_groups.service_health import ServiceReports, UnhealthyStore
from hostkeeper_coordinator_maintenance.maintenance import KeptReports
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_xcode.xcode_fs import StoreFs
from hostkeeper_coordinator_xcode.xcode_known import KnownReleases, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_service import xcode_taken
from hostkeeper_coordinator_xcode.xcode_state import Xcode

from hostkeeper_coordinator_alerts.alert_rows import AlertRows
from hostkeeper_coordinator_alerts.alerts import Alert, At, Observed, alert_proto
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.derive import derive_in
from hostkeeper_coordinator_alerts.enrollment_facts import EnrollmentFacts
from hostkeeper_coordinator_alerts.enrollment_read import EnrollmentRead, enrollment_facts
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.host_health import HealthReports
from hostkeeper_coordinator_alerts.host_map import HostMap
from hostkeeper_coordinator_alerts.journal import journal_alerts
from hostkeeper_coordinator_alerts.log_alerts import HealthFacts, health_facts, stamp_last_seen
from hostkeeper_coordinator_alerts.maintenance_alerts import note_not_back
from hostkeeper_coordinator_alerts.repair import cordon_for_repair
from hostkeeper_coordinator_alerts.thresholds import Thresholds
from hostkeeper_coordinator_alerts.updates import due_facts

comptime _MODULE = "hostkeeper_coordinator_alerts.observe"


struct Reads(Copyable, Movable):
    """What the coordinator holds in memory that the alerts read: the last health and the last word on services of each host, the
    last prerequisites report of each host, the maintenance reports kept, and the hosts that stand refusing jobs."""

    var health: HealthReports
    var services: ServiceReports
    var prerequisites: HostMap[PrerequisitesReport]
    var kept: KeptReports
    var refusing: List[HostRun]

    def __init__(out self):
        """Nothing heard."""
        self.health = HealthReports()
        self.services = ServiceReports()
        self.prerequisites = HostMap[PrerequisitesReport]()
        self.kept = KeptReports()
        self.refusing = List[HostRun]()


struct Found(Movable):
    """Every alert found now, the unix second it was found at and the facts of host health it read."""

    var alerts: List[Alert]
    var unix: UInt64
    var health: HealthFacts

    def __init__(out self, var alerts: List[Alert], unix: UInt64, var health: HealthFacts):
        self.alerts = alerts^
        self.unix = unix
        self.health = health^


struct AlertsRefused(Copyable, Movable, Writable):
    """Why `Alerts.List` refused: the number of the `AlertsRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def refusal(self) -> AlertsRefusal:
        """The refusal the call answers."""
        return AlertsRefusal(self.number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("alerts refusal ", self.number)


def _heard[B: Backend, S: Seams](core: Core[B], mut seams: S) -> Tuple[List[HostId], Bool]:
    """The hosts the fleet has heard, and whether the store's link is lost, read under the fleet's lock (its marks refreshed)."""
    core.lock_fleet(seams)
    var state = core.take_state()
    var heard = state.fleet.node_ids()
    var lost = state.fleet.store_lost
    core.put_state(state^)
    core.unlock_fleet()
    return (heard^, lost)


def _wanted[B: Backend](core: Core[B]) -> SMap[Version]:
    """For a coordinator with no host group, the desired version of each service that has one."""
    var out = SMap[Version]()
    var all = core.desired.all()
    for i in range(len(all)):
        out.put(all.key_at(i), all.value_at(i).version.copy())
    return out^


def find_alerts_with_facts[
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
) raises StoreError -> Found:
    """Every alert now, with the unix second it was found at and the facts of host health it read. Raises the enrollment store's
    error when it cannot be read and the database is not lost (the alert that says it is lost is not hidden by it)."""
    var there = _heard(core, seams)
    var heard = there[0].copy()
    var facts: EnrollmentFacts
    try:
        facts = enrollment_facts(enrollment, heard)
    except why:
        if not _heard(core, seams)[1]:
            raise why^
        warn["the enrollment store is not read while the database is lost", _MODULE](Field("why", ArgStr(String(why))))
        facts = EnrollmentFacts()
    facts.health = health_facts(reads.health, reads.services, unhealthy, enrolled, log, core.in_group_mode(), heard)
    facts.prerequisites = reads.prerequisites.copy()
    facts.xcode_waiting = xcode.release_waiting()
    facts.xcode_taken = xcode_taken(xcode)
    facts.due = due_facts(core, enrolled, xcode, reads.kept)
    facts.refusing = reads.refusing.copy()
    facts.wanted = _wanted(core)
    var at = At(core.now(), core.ops.unix_now())
    var ops = core.ops.state()
    var held = core.desired.held_copy()
    core.lock_fleet(seams)
    var state = core.take_state()
    var alerts = derive_in(state, ops, core.services, held.host_groups, facts, at, thresholds)
    stamp_last_seen(alerts, state.fleet, at)
    core.put_state(state^)
    core.unlock_fleet()
    return Found(alerts^, at.unix, facts.health.copy())


def find_alerts[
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
) raises StoreError -> Tuple[List[Alert], UInt64]:
    """Every alert now, with the unix second it was found at; nothing noted or logged."""
    var found = find_alerts_with_facts(core, enrolled, enrollment, log, unhealthy, xcode, seams, reads, thresholds)
    return (found.alerts.copy(), found.unix)


def observe_alerts[
    B: Backend,
    E: EnrolledHosts,
    EN: EnrollmentRead,
    L: HardwareLog,
    U: UnhealthyStore,
    K: KnownReleases,
    H: XcodeHeld,
    F: StoreFs,
    S: Seams,
    R: AlertRows,
](
    mut book: Book[R],
    core: Core[B],
    enrolled: E,
    mut enrollment: EN,
    log: L,
    unhealthy: U,
    mut xcode: Xcode[K, H, F],
    mut seams: S,
    reads: Reads,
) raises StoreError -> List[Observed]:
    """Observes the alerts now: notes the rebooting hosts that did not come back (`note_not_back`), finds every alert and notes each
    the last observation did not find in the book (logging it), then writes the raising and the clearing of the alerts of hosts to
    the hosts' logs (`journal_alerts`), then cordons for repair each host an alert of bad hardware names (`cordon_for_repair`). Raises the enrollment store's error when it cannot be read: nothing is noted or logged."""
    note_not_back(core)
    var found = find_alerts_with_facts(core, enrolled, enrollment, log, unhealthy, xcode, seams, reads, book.thresholds)
    var observed = book.observe(found.alerts, found.unix)
    journal_alerts(core, enrolled, log, observed, found.health)
    cordon_for_repair(core, enrolled, log, observed, found.health)
    return observed^


def list_alerts[
    B: Backend,
    E: EnrolledHosts,
    EN: EnrollmentRead,
    L: HardwareLog,
    U: UnhealthyStore,
    K: KnownReleases,
    H: XcodeHeld,
    F: StoreFs,
    S: Seams,
    R: AlertRows,
](
    mut book: Book[R],
    core: Core[B],
    enrolled: E,
    mut enrollment: EN,
    log: L,
    unhealthy: U,
    mut xcode: Xcode[K, H, F],
    mut seams: S,
    reads: Reads,
    caller: Caller,
    request: ListAlertsRequest,
) raises AlertsRefused -> ListAlertsResponse:
    """`Alerts.List`: every alert now, as an observation finds it. Changes nothing but the book of alerts; over rows it writes
    nothing (`Book.list_with`). Raises `unauthorized`, `forbidden` or `store_failed` (the enrollment store could not be read)."""
    try:
        _ = caller.operator()
    except denied:
        raise AlertsRefused(refusal_of[AlertsRefusal](denied).value)
    var found: Found
    try:
        found = find_alerts_with_facts(core, enrolled, enrollment, log, unhealthy, xcode, seams, reads, book.thresholds)
    except why:
        error["the alerts could not be listed: the enrollment store could not be read", _MODULE](
            Field("why", ArgStr(String(why)))
        )
        raise AlertsRefused(AlertsRefusal.ALERTS_REFUSAL_STORE_FAILED)
    var observed = book.list_with(found.alerts, found.unix)
    var answered = List[ProtoAlert]()
    for i in range(len(observed)):
        answered.append(alert_proto(observed[i]))
    return ListAlertsResponse(answered^)
