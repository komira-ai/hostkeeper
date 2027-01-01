# =============================================================================
# testing_decide.mojo -- what the tests of the maintenance decision share.
# =============================================================================
#
# The counterpart of the helpers of crates/hostkeeper-coordinator/src/decide_maintenance_tests.rs (`beat`, `tell`, `starts`,
# `steps`, `in_turn`, `table`, `group_with`, `scheduled`), which drive each rule through the coordinator's heartbeat. Here a `Basis`
# holds what a decision reads (the ops state, the fleet, the kept reports, the groups of the hosts, the group's table and the clocks)
# and stands in for the heartbeat of the engine that calls the decision (service_maintain.mojo): `tell` hears a host (its node in the fleet and
# its report kept), reads the report as the heartbeat does (`folded`, `refused`, `baked`, stored in the runs) and decides; a verdict
# `START` is stored as the engine stores it (the turn at staging). A public module, since a test cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.agent_maintenance import (
    DueItem,
    InstalledXcode,
    MacUpdateFacts,
    MaintainRefusal,
    MaintenanceKind,
    MaintenanceReport,
    MaintenanceRunState,
    MaintenanceStep,
)

from hostkeeper_wire import Health, HostId, Platform

from hostkeeper_coordinator_fleet.bridge import step_in_turn

from hostkeeper_decide.fleet import Fleet, id_of
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.settings import DeferBackoff

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.policy_maintenance import Maintenance

from hostkeeper_coordinator_xcode.xcode_store import Archive

from hostkeeper_daemon_maintenance.collect_proto import new_due, new_report

from hostkeeper_coordinator_maintenance.decide_maintenance import Hold, Ordered, Verdict, View, decide
from hostkeeper_coordinator_maintenance.decide_maintenance_fold import baked, folded, refused
from hostkeeper_coordinator_maintenance.maintenance import FEATURE, Kept, KeptReports
from hostkeeper_coordinator_maintenance.maintenance_runs import next_order_id
from hostkeeper_coordinator_maintenance.testing import clean_mac

comptime RUN: StaticString = "run-1900000000-1"
"""The id of the first run a test stores."""

comptime ORDER: StaticString = "maintain-run-1900000000-1"
"""The order id of `RUN`'s `maintain`."""

comptime GROUP: StaticString = "web"
"""The group of the tests' hosts."""

comptime UNIX: UInt64 = 1_900_000_000
"""What the ops store's clock reads."""

comptime NOW: Int = 1000
"""What the coordinator's clock reads."""


def linux_due() -> List[DueItem]:
    """The due items of a host with a Linux update due."""
    var out = List[DueItem]()
    out.append(new_due(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX), "", "", False, "pkg", False))
    return out^


def report_of(var due: List[DueItem]) -> MaintenanceReport:
    """A report of a daemon that lists `due`."""
    var out = new_report()
    out.due = due^
    return out^


def linux_report() -> MaintenanceReport:
    """A report of a host with a Linux update due and no run record."""
    return report_of(linux_due())


def with_run(var report: MaintenanceReport, run_id: String, order_id: String, step: Int) -> MaintenanceReport:
    """`report` with the run record of `run_id` taken by `order_id`, at `step` (a `MaintenanceStep` value)."""
    report.run = Optional[MaintenanceRunState](
        MaintenanceRunState(run_id, order_id, MaintenanceStep(step), List[MaintenanceKind](), String())
    )
    return report^


def at_step(step: Int) -> MaintenanceReport:
    """A report of a host with a Linux update due and the run record of `RUN` taken by `ORDER` at `step`."""
    return with_run(linux_report(), RUN, ORDER, step)


def table(batch: UInt32, min_serving: UInt32) -> Maintenance:
    """The maintenance table of a group with `batch` and `min_serving`."""
    var out = Maintenance()
    out.batch = batch
    out.min_serving = min_serving
    return out^


def waiting(id: String, group: String, kind: Kind) -> RunHost:
    """A host that waits in a run, of `group`, its turn of the kind `kind`."""
    var out = RunHost(id.copy(), Step.WAITING, 0)
    out.host_group = group.copy()
    out.kinds.append(kind)
    return out^


struct Basis(Movable):
    """What a decision reads, and what a heartbeat of the engine does with it."""

    var state: OpsState
    """The ops state: the runs, the holds and the exclusions."""
    var fleet: Fleet
    """The hosts heard."""
    var kept: KeptReports
    """The report kept of each host."""
    var groups: SMap[String]
    """The group of each enrolled host."""
    var policy: Maintenance
    """The maintenance table of the group the decided host is in."""
    var bake_beats: UInt32
    """That group's `bake_beats`."""
    var backoff: DeferBackoff
    """That group's `defer_backoff`."""
    var unix_now: UInt64
    """The ops store's clock."""
    var now: Int
    """The coordinator's clock."""
    var archives: Optional[List[Archive]]
    """What the Xcode store holds; none: it cannot be read."""

    def __init__(out self):
        self.state = OpsState()
        self.fleet = Fleet(0, 0)
        self.kept = KeptReports()
        self.groups = SMap[String]()
        self.policy = Maintenance()
        self.bake_beats = 0
        self.backoff = DeferBackoff.default()
        self.unix_now = UNIX
        self.now = NOW
        self.archives = Optional[List[Archive]](List[Archive]())

    def enroll(mut self, id: String, group: String):
        """Enrolls the host `id` in `group` (empty: none)."""
        if group.byte_length() > 0:
            self.groups.put(id, group.copy())

    def hear(
        mut self,
        id: String,
        var report: MaintenanceReport,
        platform: Platform = Platform.LINUX_X86_64,
        announces: Bool = True,
        healthy: Bool = True,
        seen: Int = -1,
    ) raises:
        """Hears a heartbeat of the host `id` on `platform`: its node (announcing `maintenance-v1` when `announces`, its service
        `web` healthy or not, heard at `seen`) and its report kept."""
        var node = Node("storage", platform, self.now if seen < 0 else seen)
        if announces:
            node.features.append(String(FEATURE))
        if healthy:
            node.announced.put("web", Health.HEALTHY)
        else:
            node.announced.put("web", Health.UNHEALTHY)
        self.fleet.note_node(id_of(id), node^)
        self.kept.keep(HostId.parse(id), Kept(report^))

    def view(self) -> View:
        """What the decision of the host's group reads."""
        return View(
            self.groups.copy(),
            self.policy.copy(),
            self.bake_beats,
            self.backoff.copy(),
            self.unix_now,
            self.now,
            self.archives.copy(),
        )

    def verdict(self, id: String) raises -> Verdict:
        """What the rules make of the host `id` now."""
        return decide(self.view(), self.state, self.fleet, self.kept, HostId.parse(id))

    def add_run(mut self, var run: Run):
        """Stores `run`."""
        self.state.maintenance_runs.append(run^)

    def settle(mut self, id: String) raises:
        """Reads the host's last kept report as its heartbeat does: its turn as the daemon says it, its refusal, its bake."""
        var who = HostId.parse(id)
        var said = folded(self.state.maintenance_runs, self.kept.get(who), who, self.unix_now)
        if said:
            self.state.maintenance_runs[said.value().run].hosts[said.value().host] = said.value().turn.copy()
        var refusal = refused(self.state.maintenance_runs, self.kept.get(who), who, self.unix_now)
        if refusal:
            self.state.maintenance_runs[refusal.value().run].hosts[refusal.value().host] = refusal.value().turn.copy()
        var beats = baked(
            self.state.maintenance_runs, self.fleet.node(who), who, SMap[UInt32](), self.bake_beats
        )
        for i in range(len(beats)):
            self.state.maintenance_runs[beats[i].run].hosts[beats[i].host].baked_beats = beats[i].beats

    def store_start(mut self, id: String, ordered: Ordered):
        """Stores the start of the turn `ordered` as the engine does: staging since now, offered once more after a deferral."""
        for r in range(len(self.state.maintenance_runs)):
            if self.state.maintenance_runs[r].id != ordered.run_id:
                continue
            for h in range(len(self.state.maintenance_runs[r].hosts)):
                ref host = self.state.maintenance_runs[r].hosts[h]
                if host.host_id != id or next_order_id(host, ordered.run_id) != ordered.order_id:
                    continue
                if host.step == Step.DEFERRED:
                    host.offered_again += 1
                    host.reason = String()
                    host.applied = List[Kind]()
                host.step = Step.STAGING
                host.since_unix = self.unix_now
                host.baked_beats = 0
                host.order_try = 0
                host.queued = Optional[Act]()
                return

    def tell(mut self, id: String, var report: MaintenanceReport) raises -> Verdict:
        """A heartbeat of the host `id` with `report`: heard, read, decided, and a start stored."""
        self.hear(id, report^)
        return self.heard(id)

    def heard(mut self, id: String) raises -> Verdict:
        """What the heartbeat of a host already heard does: its report read, the rules asked, a start stored."""
        self.settle(id)
        var out = self.verdict(id)
        if out.kind == Verdict.START:
            self.store_start(id, out.ordered.value())
        return out^

    def starts(mut self, id: String) raises -> Bool:
        """Whether a heartbeat of `id` that reports a Linux update due and no run is answered with `RUN`'s `maintain`."""
        var out = self.tell(id, linux_report())
        if out.kind == Verdict.START:
            return out.ordered.value().order_id == String(ORDER)
        if out.kind == Verdict.IN_TURN and out.resend:
            return out.resend.value().order_id == String(ORDER)
        return False

    def steps(self) -> List[String]:
        """Each host of the first run with its step, as `<id>:<step>`."""
        var out = List[String]()
        ref run = self.state.maintenance_runs[0]
        for h in range(len(run.hosts)):
            out.append(run.hosts[h].host_id + ":" + run.hosts[h].step.as_str())
        return out^

    def in_turn(self) -> List[String]:
        """The hosts of the first run in their turn."""
        var out = List[String]()
        ref run = self.state.maintenance_runs[0]
        for h in range(len(run.hosts)):
            if step_in_turn(run.hosts[h].step):
                out.append(run.hosts[h].host_id.copy())
        return out^


def scheduled(mut basis: Basis, hosts: List[String], group: String, kinds: List[Kind], take_last_host: Bool = True) raises:
    """Stores the first run over `hosts` of `group`, each waiting for `kinds` and heard to report a Linux update due, that may take
    its group's last host when `take_last_host`."""
    var run = Run(String(RUN), "why", "who", UNIX)
    run.take_last_host = take_last_host
    for i in range(len(hosts)):
        basis.enroll(hosts[i], group)
        basis.hear(hosts[i], linux_report())
        var turn = RunHost(hosts[i].copy(), Step.WAITING, 0)
        turn.host_group = group.copy()
        turn.kinds = kinds.copy()
        run.hosts.append(turn^)
    basis.add_run(run^)


def ids(*names: String) -> List[String]:
    """The host ids `names`."""
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i].copy())
    return out^


def linux_only() -> List[Kind]:
    """The kinds of a run of Linux updates."""
    var out = List[Kind]()
    out.append(Kind.LINUX)
    return out^


def mac_report(xcodes: List[InstalledXcode], looks_clean: Bool = True) -> MaintenanceReport:
    """A report of a Mac that reports the Xcodes `xcodes` installed, with the facts of a Mac that may be ordered `macos`."""
    var out = new_report()
    out.xcodes = xcodes.copy()
    if looks_clean:
        out.mac = Optional[MacUpdateFacts](clean_mac())
    return out^


def join(mut basis: Basis, hosts: List[String], group: String, kinds: List[Kind]) raises:
    """Adds to the first run `hosts` of `group`, each waiting for `kinds` and heard to report a Linux update due."""
    for i in range(len(hosts)):
        basis.enroll(hosts[i], group)
        basis.hear(hosts[i], linux_report())
        var turn = RunHost(hosts[i].copy(), Step.WAITING, 0)
        turn.host_group = group.copy()
        turn.kinds = kinds.copy()
        basis.state.maintenance_runs[0].hosts.append(turn^)


def joined(items: List[String]) -> String:
    """`items` separated by a space."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += items[i]
    return out^
