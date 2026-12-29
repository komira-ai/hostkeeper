# =============================================================================
# store_running.mojo -- what the heartbeat path tells the store of a host: that it is live, heard, serving, what it runs, its BMC,
# and the group it is in.
# =============================================================================
#
# The port of `note_heartbeat`, `note_serving` and `report_live` of crates/hostkeeper-enrollment/src/enroll/hosts.rs, of
# `note_running` and `HostRunning` of enroll/running.rs, of `note_bmc` of enroll/bmc.rs and of `set_membership` of
# enroll/groups.rs.
#
# Each report is decided by a write that lands only on the host record as read, so of two reports at once exactly one is written
# and a record another writer changed since is never written back. A host whose record is known to hold what a report says (this
# store wrote or read it) is answered from memory, without the lock or a read; an approval of the host by this store forgets it
# (`EnrollmentStore.forget`). That memory is this store's alone.
#
# `RunningReport` and `ServiceReport` (Rust's `HostRunning` and `RunningService`) are rows.mojo's, imported here and so usable
# from this module.
#
# Differences from the Rust code:
# - `note_bmc` takes `Optional[RunningBmc]`, the BMC as the record keeps it (address and MAC as text, `at_unix` not read): none
#   is a report of no BMC and changes nothing, and so does one whose address or MAC does not read as one. The two are compared by
#   the address in its one spelling (`canonical_ip`, the Rust `IpAddr` display) and the MAC in its one spelling, as Rust's typed
#   `HostBmc` compares them.
# - `set_membership` answers `Optional[Membership]`, always set (what the host's record held before); a host id never approved, or
#   denied, raises `StoreError.no_host`, as Rust's `UnknownHost`.
# - The live daemons, the heard and serving hosts, what each host runs and its BMC are lists of small structs searched in order.
# - The warn event is a komira `log` call with the Rust text.
# =============================================================================

from hostkeeper_enrollment.names import HostId, MacAddress
from hostkeeper_enrollment.records import BMC_REMEMBERED_SECS, LIVE_WINDOW_SECS, Records
from hostkeeper_enrollment.record_key import Record, RecordKey, Seen
from hostkeeper_enrollment.rows import Membership, RunningReport, ServiceReport
from hostkeeper_enrollment.running_report import keeping_installers_of, report_of_record, report_to_record, reports_same
from hostkeeper_enrollment.store_core import (
    BmcNote,
    Decide,
    EnrollmentStore,
    LiveMark,
    RunningNote,
    decided,
    kept_bmc,
)
from hostkeeper_enrollment.store_errors import StoreError
from hostkeeper_enrollment.store_ip import canonical_ip
from hostkeeper_enrollment_store.store import Running, RunningBmc
from log import ArgStr, ArgU64, Field, warn


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a - b
    return 0


# -- report_live ------------------------------------------------------------------------------------------------------------


struct _ReportLive(Copyable, Decide, Movable):
    var host: HostId
    var machine_id: String
    var now: UInt64
    var duplicate: Bool

    def __init__(out self, host: HostId, machine_id: String, now: UInt64):
        self.host = host
        self.machine_id = machine_id.copy()
        self.now = now
        self.duplicate = False

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.duplicate = False
        var found = store.load_host(self.host)
        if not found:
            raise StoreError.no_host(String(self.host))
        var row = found.take()
        var name = String(self.host)
        var kept = List[LiveMark]()
        var machines = 0
        var present = False
        for i in range(len(store.live)):
            if store.live[i].host != name:
                kept.append(store.live[i].copy())
                continue
            if _saturating_sub(self.now, store.live[i].at) > LIVE_WINDOW_SECS:
                continue
            if store.live[i].machine == self.machine_id:
                present = True
                kept.append(LiveMark(name.copy(), self.machine_id.copy(), self.now))
            else:
                kept.append(store.live[i].copy())
            machines += 1
        if not present:
            kept.append(LiveMark(name.copy(), self.machine_id.copy(), self.now))
            machines += 1
        store.live = kept^
        if machines > 1 and not row.pb.duplicate:
            store.records.set_duplicate(row.pb)
            warn["two live daemons report one host id", "hostkeeper_enrollment.store_running"](
                Field("host_id", ArgStr(name)), Field("machines", ArgU64(UInt64(machines)))
            )
            self.duplicate = True
            return
        self.duplicate = row.pb.duplicate


def report_live[
    R: Records
](mut store: EnrollmentStore[R], host: HostId, machine_id: String, now: UInt64) raises StoreError -> Bool:
    """The heartbeat path's report that a daemon on machine `machine_id` speaks for `host` at `now`. When another machine id
    reported the same host within `LIVE_WINDOW_SECS` before, the host is marked duplicate (durably) and a warn event is
    emitted (`two live daemons report one host id`). Returns whether the host is duplicate. Raises `StoreError.NO_HOST` for a host
    id never approved."""
    var body = _ReportLive(host, machine_id, now)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.duplicate


# -- note_heartbeat, note_serving --------------------------------------------------------------------------------------------


def _holds(names: List[String], host: HostId) -> Bool:
    var name = String(host)
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


struct _NoteFirst(Copyable, Decide, Movable):
    var host: HostId
    var now: UInt64
    var serving: Bool
    """Note the first serving heartbeat (else the first heartbeat)."""

    def __init__(out self, host: HostId, now: UInt64, serving: Bool):
        self.host = host
        self.now = now
        self.serving = serving

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        var found = store.load_host(self.host)
        if not found:
            return
        var row = found.take()
        if self.serving:
            if not row.pb.first_serving_unix:
                store.records.set_first_serving(row.pb, self.now)
            store.served.append(String(self.host))
        else:
            if not row.pb.first_heartbeat_unix:
                store.records.set_first_heartbeat(row.pb, self.now)
            store.heard.append(String(self.host))


def note_heartbeat[R: Records](mut store: EnrollmentStore[R], host: HostId, now: UInt64) raises StoreError:
    """The heartbeat path's report that it accepted a heartbeat of `host` at `now`: the first since the host's approval is
    written into its host record, and every later one leaves it as it is. An approval writes the host record without it, so a
    host approved again records its next heartbeat. A host id never approved has no record and nothing is recorded. A host whose
    record is known to hold the time already is answered from memory, without the lock or a read."""
    if _holds(store.heard, host):
        return
    var body = _NoteFirst(host, now, False)
    var failure = decided(store, body)
    if failure:
        raise failure.take()


def note_serving[R: Records](mut store: EnrollmentStore[R], host: HostId, now: UInt64) raises StoreError:
    """The heartbeat path's report that a heartbeat of `host` it accepted at `now` said a service the coordinator manages for
    the host is installed and healthy: the first since the host's approval is written into its host record, and every later one
    leaves it as it is. Decided as `note_heartbeat` is."""
    if _holds(store.served, host):
        return
    var body = _NoteFirst(host, now, True)
    var failure = decided(store, body)
    if failure:
        raise failure.take()


# -- note_running ------------------------------------------------------------------------------------------------------------


struct _NoteRunning(Copyable, Decide, Movable):
    var host: HostId
    var report: RunningReport
    var now: UInt64

    def __init__(out self, host: HostId, report: RunningReport, now: UInt64):
        self.host = host
        self.report = report.copy()
        self.now = now

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        var found = store.load_host(self.host)
        if not found:
            return
        var row = found.take()
        var kept = Optional[RunningReport]()
        if row.pb.running:
            kept = Optional[RunningReport](report_of_record(row.pb.running.value()))
        var said = keeping_installers_of(self.report, kept)
        if not kept or not reports_same(kept.value(), said):
            # The BMC its daemon reported is kept: it is not what the host runs.
            var bmc = Optional[RunningBmc]()
            if row.pb.running:
                bmc = row.pb.running.value().bmc.copy()
            store.records.set_running(row.pb, report_to_record(said, self.now, bmc))
        _remember_running(store, self.host, self.report)


def _remember_running[R: Records](mut store: EnrollmentStore[R], host: HostId, report: RunningReport):
    var name = String(host)
    var kept = List[RunningNote]()
    for i in range(len(store.running)):
        if store.running[i].host != name:
            kept.append(store.running[i].copy())
    kept.append(RunningNote(name^, report.copy()))
    store.running = kept^


def note_running[
    R: Records
](mut store: EnrollmentStore[R], host: HostId, report: RunningReport, now: UInt64) raises StoreError:
    """The heartbeat path's report that a heartbeat of `host` it accepted at `now` said the host runs `report`. The host's
    record is written when `report` differs from what it holds (the daemon or any service, its version, installer or the version
    it was updating to), with `now`; when only the time differs nothing is written. A service whose installer in `report` is
    empty keeps the installer the record holds for the same service. A host id never approved has no record and nothing is
    recorded. Decided as `note_heartbeat` is."""
    var name = String(host)
    for i in range(len(store.running)):
        if store.running[i].host == name and reports_same(store.running[i].report, report):
            return
    var body = _NoteRunning(host, report, now)
    var failure = decided(store, body)
    if failure:
        raise failure.take()


# -- note_bmc ----------------------------------------------------------------------------------------------------------------


struct _NoteBmc(Copyable, Decide, Movable):
    var host: HostId
    var ip: String
    var mac: String
    var now: UInt64

    def __init__(out self, host: HostId, ip: String, mac: String, now: UInt64):
        self.host = host
        self.ip = ip.copy()
        self.mac = mac.copy()
        self.now = now

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        var found = store.load_host(self.host)
        if not found:
            return
        var row = found.take()
        if not row.pb.running:
            return
        var kept = Optional[RunningBmc]()
        if row.pb.running.value().bmc:
            kept = kept_bmc(row.pb.running.value().bmc.value())
        if not kept or kept.value().ip != self.ip or kept.value().mac != self.mac:
            var record = row.pb.running.value().copy()
            record.bmc = Optional[RunningBmc](RunningBmc(self.ip.copy(), self.mac.copy(), self.now))
            store.records.set_running(row.pb, record^)
        var name = String(self.host)
        var notes = List[BmcNote]()
        for i in range(len(store.bmcs)):
            if store.bmcs[i].host != name:
                notes.append(store.bmcs[i].copy())
        notes.append(BmcNote(name^, self.ip.copy(), self.mac.copy(), self.now))
        store.bmcs = notes^


def note_bmc[
    R: Records
](mut store: EnrollmentStore[R], host: HostId, bmc: Optional[RunningBmc], now: UInt64) raises StoreError:
    """The heartbeat path's report that a heartbeat of `host` it accepted at `now` carried the host's BMC `bmc` (none: it
    carried none, and nothing is recorded). It is written into the record of what the host runs when it differs from the BMC that
    record holds, with `now`; when only the time differs nothing is written. A host with no record of what it runs yet and a host
    id never approved record nothing: the next heartbeat's report tries again. A host whose record this store wrote or read with
    `bmc` less than `BMC_REMEMBERED_SECS` before `now` is answered from memory, without the lock or a read."""
    if not bmc:
        return
    var ip = canonical_ip(bmc.value().ip)
    if not ip:
        return
    var mac: String
    try:
        mac = String(MacAddress.parse(bmc.value().mac))
    except:
        return
    var name = String(host)
    for i in range(len(store.bmcs)):
        var held = store.bmcs[i].copy()
        if held.host == name and held.ip == ip.value() and held.mac == mac:
            if now >= held.at and now - held.at < BMC_REMEMBERED_SECS:
                return
    var body = _NoteBmc(host, ip.take(), mac^, now)
    var failure = decided(store, body)
    if failure:
        raise failure.take()


# -- set_membership ----------------------------------------------------------------------------------------------------------


struct _SetMembership(Copyable, Decide, Movable):
    var host: HostId
    var group: String
    var moving_from: Optional[String]
    var before: Optional[Membership]

    def __init__(out self, host: HostId, group: String, moving_from: Optional[String]):
        self.host = host
        self.group = group.copy()
        self.moving_from = moving_from.copy()
        self.before = Optional[Membership]()

    def run[R: Records](mut self, mut store: EnrollmentStore[R]) raises StoreError:
        self.before = Optional[Membership]()
        var seen = List[Seen]()
        var found = store.saw_host(self.host, seen)
        if not found:
            raise StoreError.no_host(String(self.host))
        if store.saw_denied(self.host, seen):
            raise StoreError.no_host(String(self.host))
        var row = found.take()
        var before = Membership(row.pb.host_group.copy(), row.pb.moving_from.copy())
        var pb = row.pb.copy()
        pb.host_group = self.group.copy()
        pb.moving_from = self.moving_from.copy()
        var writes = List[Record]()
        writes.append(Record.of_host(self.host, pb^))
        store.commit(seen, writes)
        self.before = Optional[Membership](before^)


def set_membership[
    R: Records
](
    mut store: EnrollmentStore[R], host: HostId, group: String, moving_from: Optional[String]
) raises StoreError -> Optional[Membership]:
    """Puts `host` in the group `group`, moving from the group `moving_from` names or not moving, and answers what the host's
    record held before, so that a caller whose other write fails can write it back. One commit of the host's record, which lands
    only on the host record and deny row as read. Raises `StoreError.NO_HOST` for a host id never approved, or denied."""
    var body = _SetMembership(host, group, moving_from)
    var failure = decided(store, body)
    if failure:
        raise failure.take()
    return body.before.copy()
