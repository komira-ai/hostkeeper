# =============================================================================
# maintenance.mojo -- the report a host's daemon sends of what is due on its host: what is kept, and what is shown.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance.rs (docs/design/maintenance-updates.md): the report a host's daemon sends of
# what is due on its host, which a daemon that announces `FEATURE` carries in every heartbeat (`HeartbeatRequest.maintenance` over
# gRPC, the key `maintenance` over the JSON route, standard padded base64 of the protobuf encoding). The coordinator advertises the
# feature (`hostkeeper_coordinator_fleet.features.FEATURES`) and sends a `maintain` order only to a daemon that announces it.
#
# What is kept: a report is kept (`Kept`) when it decodes and keeps every bound of `check_report`
# (hostkeeper_daemon_maintenance.report_bounds). `settle_report` reads each heartbeat before it is answered: a heartbeat of a daemon
# that does not announce the feature carries none; a report that does not decode or breaks a bound is counted and logged as a dropped
# fact (`FACT`, `Core.note_extras_dropped`) and the host's last report is kept; a heartbeat that carries none keeps the last one
# too. A report also says which kinds its daemon runs only when named (`on_demand`, `lists_probe`, `lists_repair`): a run of `probe`
# holds, and starts, only a host whose kept report lists it, and a repair turn starts only on a host whose kept report lists
# `repair`.
#
# What is shown: `show_maintenance` fills in `Host.maintenance` of `Hosts.List` and `Hosts.Get` with the report and its age, and
# `maintenance_stale` when its last look is 0, older than `STALE_AFTER_SECS` or more than `AHEAD_SECS` ahead of the coordinator's
# clock: an empty `due` in a stale report does not mean nothing is due.
#
# Differences from the Rust: the decision's node (hostkeeper_decide.host.Node) has no `maintenance` field, so the reports are kept
# here, a `KeptReports` of the host ids, that the caller of `settle_report` holds beside the fleet; `settle_report` also keeps what
# the Rust's fold of the settled heartbeat keeps (the report of the beat as settled, none for a daemon that does not announce the
# feature); it is a function the heartbeat handlers of step H11 call before they answer, as the Rust's `settle_maintenance` is.
# komira's protobuf encoder writes a scalar field at its default, which prost leaves out: the text of a report is another text than
# the Rust's for it and reads as the same report. `Kept` compares by the bytes its report encodes to, as the generated messages have no `==`. The base64 is komira's `encoding`
# (strict about padding and alphabet, as the Rust's `STANDARD`).
# Not here (step H11's): `Hosts.List` and `Hosts.Get` themselves, which call `show_maintenance` on each host they make.
# =============================================================================

from encoding import base64_decode, base64_encode
from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.agent_maintenance import MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator import Host

from hostkeeper_wire import Heartbeat, HostId, Identity

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.consts import MAINTENANCE_FEATURE
from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_daemon_maintenance.report_bounds import check_report

comptime FEATURE: StaticString = MAINTENANCE_FEATURE
"""The feature a daemon announces to report its host's maintenance report (`HeartbeatRequest.maintenance`) and to take the
`maintain` order; the coordinator advertises it."""

comptime FACT: StaticString = "maintenance"
"""The name a maintenance report that cannot be kept is counted under."""

comptime STALE_AFTER_SECS: UInt64 = 7200
"""How many seconds after its last look a report is stale."""

comptime AHEAD_SECS: UInt64 = 300
"""How many seconds a last look may be ahead of the coordinator's clock and not be stale: a daemon whose clock is further ahead
says nothing of how old its look is."""


def same_report(a: MaintenanceReport, b: MaintenanceReport) raises -> Bool:
    """Whether two reports are equal: they encode to the same bytes (the generated messages have no `==`)."""
    return encode_proto(a) == encode_proto(b)


struct Kept(Copyable, Equatable, Movable):
    """A maintenance report the coordinator keeps: one that decoded and kept every bound."""

    var report: MaintenanceReport
    """The report."""

    def __init__(out self, var report: MaintenanceReport):
        self.report = report^

    def is_due(self) -> Bool:
        """Whether something is due: a listed item, or one the daemon found and left out of the list."""
        return len(self.report.due) > 0 or self.report.due_left_out > 0

    def text(self) raises -> String:
        """The report as the heartbeat's JSON key carries it."""
        return text_of(self.report)

    def __eq__(self, other: Self) -> Bool:
        try:
            return same_report(self.report, other.report)
        except:
            return False

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct KeptReports(Copyable, Movable):
    """The report kept of each host: the last one of its heartbeats that was whole, by node id."""

    var _by_host: SMap[Kept]

    def __init__(out self):
        self._by_host = SMap[Kept]()

    def get(self, host: HostId) -> Optional[Kept]:
        """The report kept of `host`, if one is."""
        return self._by_host.get(host.as_str())

    def keep(mut self, host: HostId, var kept: Kept):
        """Keeps `kept` as the report of `host`, in place of the one kept before."""
        self._by_host.put(host.as_str(), kept^)

    def forget(mut self, host: HostId):
        """Keeps no report of `host`."""
        _ = self._by_host.remove(host.as_str())


def lists_probe(report: MaintenanceReport) -> Bool:
    """Whether `report` lists `probe` among the kinds its daemon runs only when an operator names them
    (`MaintenanceReport.on_demand`): the one test of whether a host may be ordered a probe."""
    return _lists(report, MaintenanceKind.MAINTENANCE_KIND_PROBE)


def lists_repair(report: MaintenanceReport) -> Bool:
    """Whether `report` lists `repair` among the kinds its daemon runs only when a run names them (`MaintenanceReport.on_demand`):
    the one test of whether a host may be ordered a repair turn. A daemon that announced `host-health-v1` before it took the kind
    does not list it, and refuses the order `invalid_order`."""
    return _lists(report, MaintenanceKind.MAINTENANCE_KIND_REPAIR)


def _lists(report: MaintenanceReport, kind: Int) -> Bool:
    for i in range(len(report.on_demand)):
        if report.on_demand[i].value == kind:
            return True
    return False


def text_of(report: MaintenanceReport) raises -> String:
    """The standard padded base64 of the protobuf encoding of `report`, the text of the JSON key."""
    return base64_encode(Span(encode_proto(report)))


def _read(text: String) -> Optional[MaintenanceReport]:
    """The report the base64 `text` holds, if it is base64 of a message."""
    try:
        return Optional[MaintenanceReport](decode_proto[MaintenanceReport](base64_decode(text)))
    except:
        return Optional[MaintenanceReport]()


def _whole(report: MaintenanceReport) -> Bool:
    """Whether `report` keeps every bound of `check_report`."""
    try:
        check_report(report)
        return True
    except:
        return False


def decode(text: String) -> Optional[Kept]:
    """The report in `text`, when it is base64 of a report that keeps every bound."""
    var report = _read(text)
    if not report:
        return Optional[Kept]()
    if not _whole(report.value()):
        return Optional[Kept]()
    return Optional[Kept](Kept(report.take()))


def _announces(beat: Heartbeat) -> Bool:
    """Whether `beat` announces `FEATURE`."""
    for i in range(len(beat.agent_features)):
        if beat.agent_features[i] == String(FEATURE):
            return True
    return False


def kept_of(beat: Heartbeat) -> Optional[Kept]:
    """The report `beat` carries, when its agent announces `FEATURE` and the report is one that is kept."""
    if not _announces(beat) or not beat.maintenance:
        return Optional[Kept]()
    return decode(beat.maintenance.value())


def settle_report[
    B: Backend
](core: Core[B], mut kept: KeptReports, who: Identity, mut beat: Heartbeat):
    """Settles the report of `beat`, a heartbeat of `who` as it was read, before it is answered: none when its agent does not
    announce `FEATURE`; as it is when it is a report that is kept; otherwise (none carried, or one that does not decode or breaks a
    bound, which is counted and logged as a dropped fact) the text of the host's last kept report, if `kept` holds one. The report
    `kept` holds of the host is then the one the settled heartbeat carries: none for an agent that does not announce the feature."""
    var host = who.host_id.copy()
    if not _announces(beat):
        beat.maintenance = Optional[String]()
        kept.forget(host)
        return
    if beat.maintenance:
        var read = decode(beat.maintenance.value())
        if read:
            kept.keep(host, read.take())
            return
        var facts: List[String] = [String(FACT)]
        _ = core.note_extras_dropped(who, "the maintenance report breaks a rule", facts)
    var last = kept.get(host)
    beat.maintenance = Optional[String]()
    if last:
        try:
            beat.maintenance = Optional[String](last.value().text())
        except:
            kept.forget(host)


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a - b
    return 0


def show_maintenance(kept: KeptReports, id: HostId, mut host: Host, unix_now: UInt64):
    """Fills in `host`, as `Hosts.List` and `Hosts.Get` made it for the host `id` (`unix_now` is the coordinator's Unix time),
    with the report kept of its daemon (only a daemon that announced `FEATURE` has one, `kept_of`): the report, the seconds since
    its last look (none when the look is 0, 0 when it is ahead of `unix_now`) and whether it is stale: a look of 0, more than
    `STALE_AFTER_SECS` old, or more than `AHEAD_SECS` ahead."""
    var found = kept.get(id)
    if not found:
        return
    var held = found.take()
    var report = held.report.copy()
    var looked = report.looked_unix
    host.maintenance = Optional[MaintenanceReport](report^)
    host.maintenance_look_age_secs = Optional[UInt64]()
    if looked != 0:
        host.maintenance_look_age_secs = Optional[UInt64](_saturating_sub(unix_now, looked))
    host.maintenance_stale = (
        looked == 0
        or _saturating_sub(unix_now, looked) > STALE_AFTER_SECS
        or _saturating_sub(looked, unix_now) > AHEAD_SECS
    )
