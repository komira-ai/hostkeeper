# =============================================================================
# testing_calls.mojo -- the rig the tests of the `Maintenance` calls share.
# =============================================================================
#
# The counterpart of the helpers of crates/hostkeeper-coordinator/src/maintenance_calls_tests.rs (`alpha`, `fleet`, `member`, `hear`,
# `schedule`, `get`, `cancel`, `list`, `host_at`, `waiting`, `skipped`, `run_of`, `seed_runs`, `edit_runs`, `kept`) and of
# decide_maintenance_tests.rs's `tell`, written over the groups' world: a coordinator over an in-memory store with an enrollment of
# in-memory records, an Xcode with a store in a scratch directory (`Farm` of the Xcode package), the reports the package keeps
# of the hosts heard (`KeptReports`), and a hardware log that records the notes a put back writes (`RecordingNotes`).
#
# A host is heard by a real heartbeat of the fleet's (`hear_report`): the report it carries is settled into the kept reports first,
# as the heartbeat handler of step H11 does. A heartbeat "that is answered" (`tell`) is then decided by the maintenance rules
# (`Basis`) over the state the coordinator holds, and what the engine stores of it (a started turn, a step the daemon reported, a
# baked beat) is written back to the store, with no audit entry: the engine that audits it is service_maintain.mojo. A public module, since a
# test cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.agent_maintenance import (
    DueItem,
    InstalledXcode,
    MacUpdateFacts,
    MaintenanceKind,
    MaintenanceReport,
)
from hostkeeper_proto.hostgroups import MaintenancePolicy, RolloutPolicy
from hostkeeper_proto.hostgroups import LinuxScope as ProtoLinuxScope
from hostkeeper_proto.operator_maintenance import (
    CancelMaintenanceRunRequest,
    CancelMaintenanceRunResponse,
    GetMaintenanceRunRequest,
    GetMaintenanceRunResponse,
    ListMaintenanceRunsRequest,
    MaintenanceRefusal,
    MaintenanceRun,
    MaintenanceState,
    PutBackMaintenanceHostRequest,
    PutBackMaintenanceHostResponse,
    RetryMaintenanceHostRequest,
    RetryMaintenanceHostResponse,
    ScheduleMaintenanceRequest,
    ScheduleMaintenanceResponse,
)

from proto_codec import Serializable, encode_proto

from hostkeeper_proto.operator import HoldRequest, HoldScope as ProtoScope, WholeFleet
from hostkeeper_wire import HostId, Platform, ServiceBeat

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Skip, Step
from hostkeeper_coordinator_store.holds import HoldMark, HoldScope
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.heartbeat import heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, who
from hostkeeper_coordinator_fleet.testing import runs as beat_runs
from hostkeeper_coordinator_fleet.testing import web_db_services

from hostkeeper_coordinator_groups.operator_holds import hold
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import REASON, SELF, Snapshot, World, empty_policy, hear_installers, packages_of

from hostkeeper_coordinator_xcode.testing_service import Farm

from hostkeeper_daemon_maintenance.collect_proto import new_report

from hostkeeper_coordinator_maintenance.decide_maintenance import Verdict
from hostkeeper_coordinator_maintenance.maintenance import FEATURE, KeptReports, settle_report, text_of
from hostkeeper_coordinator_maintenance.maintenance_operator import (
    HardwareNotes,
    NoteFailed,
    PutBackNote,
    maintenance_put_back,
    maintenance_retry_host,
)
from hostkeeper_coordinator_maintenance.maintenance_service import (
    MaintenanceRefused,
    maintenance_cancel,
    maintenance_get,
    maintenance_list,
)
from hostkeeper_coordinator_maintenance.maintenance_schedule import maintenance_schedule
from hostkeeper_coordinator_maintenance.maintenance_tables import group_policies, policy_of
from hostkeeper_coordinator_maintenance.maintenance_xcode import xcode_archives
from hostkeeper_coordinator_maintenance.testing import clean_mac
from hostkeeper_coordinator_maintenance.testing_decide import Basis

comptime GROUP = "alpha"
"""The group the fleets of the tests are in."""

comptime UNIX: UInt64 = 1_900_000_000
"""What the ops store's clock reads."""

comptime FIRST = "run-1900000000-1"
"""The id of the first run a rig stores."""

comptime MAC = "m1"
"""The Mac of the tests of Xcode and of the Mac's rules."""


def kinds(*values: Int) -> List[MaintenanceKind]:
    """The kinds `values` (`MaintenanceKind` numbers)."""
    var out = List[MaintenanceKind]()
    for v in values:
        out.append(MaintenanceKind(v))
    return out^


def none() -> List[MaintenanceKind]:
    """Nothing due."""
    return List[MaintenanceKind]()


def macos() -> List[MaintenanceKind]:
    """A macOS update due."""
    return kinds(MaintenanceKind.MAINTENANCE_KIND_MACOS)


def linux() -> List[MaintenanceKind]:
    """A Linux update due."""
    return kinds(MaintenanceKind.MAINTENANCE_KIND_LINUX)


def linux_reboot() -> List[MaintenanceKind]:
    """A Linux update and a reboot due."""
    return kinds(MaintenanceKind.MAINTENANCE_KIND_LINUX, MaintenanceKind.MAINTENANCE_KIND_REBOOT)


def macos_linux() -> List[MaintenanceKind]:
    """A macOS and a Linux update due."""
    return kinds(MaintenanceKind.MAINTENANCE_KIND_MACOS, MaintenanceKind.MAINTENANCE_KIND_LINUX)


struct HostDue(Copyable, Movable):
    """A host of a fleet and what its report lists as due."""

    var host: String
    var due: List[MaintenanceKind]

    def __init__(out self, host: String, var due: List[MaintenanceKind]):
        self.host = host.copy()
        self.due = due^


def hosts(*pairs: HostDue) -> List[HostDue]:
    """The fleet `pairs`."""
    var out = List[HostDue]()
    for p in pairs:
        out.append(p.copy())
    return out^


def mac_of(due: List[MaintenanceKind]) -> Optional[MacUpdateFacts]:
    """`clean_mac` when `due` holds `macos`, as a Mac's report carries; none otherwise."""
    for i in range(len(due)):
        if due[i].value == MaintenanceKind.MAINTENANCE_KIND_MACOS:
            return Optional[MacUpdateFacts](clean_mac())
    return Optional[MacUpdateFacts]()


def due_item(kind: MaintenanceKind) -> DueItem:
    """A due item of `kind`, labelled `pkg`."""
    return DueItem(kind, String(), String(), False, String("pkg"), False)


def report_of(due: List[MaintenanceKind]) -> MaintenanceReport:
    """The report of a host that lists one due item for each of `due` (with `mac_of`)."""
    var out = new_report()
    for i in range(len(due)):
        out.due.append(due_item(due[i]))
    out.mac = mac_of(due)
    return out^


def batch_policy(batch: UInt32, min_serving: UInt32 = 0, keep: UInt32 = 0, xcode_default: Optional[String] = None, macos_major: Bool = False) -> RolloutPolicy:
    """A policy whose maintenance table has the batch `batch`, `min_serving`, and the Xcode settings `keep` and `xcode_default`."""
    var table = MaintenancePolicy(
        keep,
        xcode_default.copy(),
        macos_major,
        ProtoLinuxScope(0),
        Optional[UInt32](batch),
        Optional[UInt32](min_serving),
        0,
        0,
    )
    var policy = empty_policy()
    policy.maintenance = Optional[MaintenancePolicy](table^)
    return policy^


def group_request(group: String) -> ScheduleMaintenanceRequest:
    """A `Schedule` of the group `group`, confirmed, with the test reason."""
    return ScheduleMaintenanceRequest(
        List[MaintenanceKind](),
        List[String](),
        group.copy(),
        0,
        0,
        Optional[UInt32](),
        Optional[UInt64](),
        String(REASON),
        False,
        True,
        String(),
    )


def hosts_request(ids: List[String]) -> ScheduleMaintenanceRequest:
    """A `Schedule` of the hosts `ids`, confirmed, with the test reason."""
    var out = group_request("")
    out.host_ids = ids.copy()
    return out^


def ids(*names: String) -> List[String]:
    """The host ids `names`."""
    var out = List[String]()
    for n in names:
        out.append(String(n))
    return out^


def asking(var request: ScheduleMaintenanceRequest) -> ScheduleMaintenanceRequest:
    """`request` that is only asked about: not confirmed."""
    request.confirm = False
    return request^


def naming(var request: ScheduleMaintenanceRequest, named: List[MaintenanceKind]) -> ScheduleMaintenanceRequest:
    """`request` with its kinds set to `named`."""
    request.kinds = named.copy()
    return request^


def taking_last(var request: ScheduleMaintenanceRequest) -> ScheduleMaintenanceRequest:
    """`request` that may take a group's last host."""
    request.take_last_host = True
    return request^


def host_at(id: String, group: String, step: Step, since: UInt64, host_kinds: List[Kind]) -> RunHost:
    """A host row at `step` since `since`, in the group `group` (empty: none), with `host_kinds`."""
    var out = RunHost(id.copy(), step, since)
    out.host_group = group.copy()
    out.kinds = host_kinds.copy()
    return out^


def waiting(id: String, group: String, host_kinds: List[Kind]) -> RunHost:
    """A host row that waits, as a `Schedule` makes it."""
    return host_at(id, group, Step.WAITING, 0, host_kinds)


def skipped(id: String, group: String, host_kinds: List[Kind], why: Skip) -> RunHost:
    """A host row left out for `why`, as a `Schedule` makes it."""
    var out = host_at(id, group, Step.SKIPPED, 0, host_kinds)
    out.skipped_because = Optional[Skip](why)
    return out^


def of_kinds(*values: Kind) -> List[Kind]:
    """The run kinds `values`."""
    var out = List[Kind]()
    for v in values:
        out.append(v)
    return out^


def run_of(id: String, var run_hosts: List[RunHost]) -> Run:
    """A run named `id`, scheduled at `UNIX` by the operator on the group `GROUP`, with `run_hosts`."""
    var out = Run(id.copy(), String(REASON), "operator", UNIX)
    out.host_group = String(GROUP)
    out.hosts = run_hosts^
    return out^


def one_host(host: RunHost) -> List[RunHost]:
    """The hosts `host` alone."""
    var out = List[RunHost]()
    out.append(host.copy())
    return out^


def same_runs(a: List[Run], b: List[Run]) -> Bool:
    """Whether two lists of runs are equal."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if not (a[i] == b[i]):
            return False
    return True


struct RecordingNotes(HardwareNotes):
    """A hardware log that keeps the notes written to it, once for each host and event id, and can be told to refuse them."""

    var written: List[PutBackNote]
    """The notes the log holds, oldest first."""
    var boots: SMap[String]
    """The boot each host's health names."""
    var down: Bool
    """Whether the log refuses its writes."""

    def __init__(out self):
        self.written = List[PutBackNote]()
        self.boots = SMap[String]()
        self.down = False

    def boot_id_of(self, host: HostId) -> String:
        var found = self.boots.get(host.as_str())
        if found:
            return found.take()
        return String()

    def write_note(mut self, host: HostId, var note: PutBackNote) raises NoteFailed:
        if self.down:
            raise NoteFailed("the log is down")
        for i in range(len(self.written)):
            if self.written[i].host_id == note.host_id and self.written[i].event_id == note.event_id:
                return
        self.written.append(note^)

    def of(self, host: String) -> List[PutBackNote]:
        """The notes of `host`'s log, oldest first."""
        var out = List[PutBackNote]()
        for i in range(len(self.written)):
            if self.written[i].host_id == host:
                out.append(self.written[i].copy())
        return out^


struct Unchanged(Movable):
    """What a refused call must leave as it was: the state the fake holds and the length of the audit."""

    var state: Snapshot
    var audited: Int

    def __init__(out self, var state: Snapshot, audited: Int):
        self.state = state^
        self.audited = audited

    def same(self, other: Self) -> Bool:
        """Whether nothing differs between the two."""
        return self.state.same(other.state) and self.audited == other.audited


struct MaintRig(Movable):
    """A coordinator with groups, an enrollment, an Xcode store and the reports kept of the hosts heard."""

    var farm: Farm
    """The groups' world and the Xcode of the coordinator."""
    var kept: KeptReports
    """The report kept of each host."""
    var notes: RecordingNotes
    """The hardware log the put backs write to."""

    def __init__(out self) raises:
        self.farm = Farm()
        self.farm.world.rig.unix.set(UNIX)
        self.kept = KeptReports()
        self.notes = RecordingNotes()
        var services = web_db_services()
        swap(self.farm.world.rig.c.core.services, services)

    # ---- the world ---------------------------------------------------------------------------

    def put_group(mut self, group: String, var policy: RolloutPolicy) raises:
        """Puts the group `group` listing `SELF`, with `policy`, in place of the one it has."""
        var generation = Optional[UInt64]()
        var held = self.farm.world.rig.c.core.desired.held_copy().host_groups.groups.get(group)
        if held:
            generation = Optional[UInt64](held.value().generation)
        _ = self.farm.world.put_with(group, packages_of(String(SELF)), Optional[RolloutPolicy](policy^), generation)

    def member(mut self, group: String, host: String) raises:
        """The host `host` enrolled and moved into the group `group`, not heard."""
        self.farm.world.enroll(host)
        _ = self.farm.world.move_to(host, group)

    def hear_report(
        mut self, host: String, announces: Bool, var report: MaintenanceReport, platform: Platform = Platform.LINUX_X86_64
    ) raises:
        """A heartbeat of `host` that lists one service and, when its daemon `announces` `maintenance-v1`, carries `report`: the
        report is settled into the kept reports, and the fleet hears the host."""
        var identity = who(host, "storage")
        var features = new_daemon()
        features.append(String("install-v1"))
        features.append(String(FORCE_ROLLBACK_FEATURE))
        if announces:
            features.append(String(FEATURE))
        var listed = List[ServiceBeat]()
        listed.append(beat_runs(String(SELF), "1.0"))
        listed.append(beat_runs("web", "1.0"))
        var names = List[String]()
        for i in range(len(listed)):
            names.append(listed[i].name.copy())
        ref core = self.farm.world.rig.c.core
        hear_installers(core, identity, names, features.copy())
        var made = beat_of(features, listed^)
        made.platform = platform
        if announces:
            made.maintenance = Optional[String](text_of(report))
        settle_report(core, self.kept, identity, made)
        var seams = self.farm.world.group_seams()
        _ = heartbeat_with_orders(core, seams, identity.copy(), made^, TrustedRootSaid())

    def hear(mut self, host: String, announces: Bool, due: List[MaintenanceKind]) raises:
        """A heartbeat of `host` that, when its daemon `announces` `maintenance-v1`, lists one due item for each of `due`."""
        self.hear_report(host, announces, report_of(due))

    def fleet(mut self, group: String, held: List[HostDue]) raises:
        """The group `group` put, with the hosts `held` in it, each heard to announce `maintenance-v1` and report what is due."""
        self.put_group(group, batch_policy(3))
        for i in range(len(held)):
            self.member(group, held[i].host)
            self.hear(held[i].host, True, held[i].due)

    def alpha(mut self, held: List[HostDue]) raises:
        """The group `GROUP` and its hosts (`fleet`)."""
        self.fleet(String(GROUP), held)

    # ---- the calls ---------------------------------------------------------------------------

    def schedule(mut self, var request: ScheduleMaintenanceRequest) raises MaintenanceRefused -> ScheduleMaintenanceResponse:
        """`request` made by the operator."""
        return maintenance_schedule(
            self.farm.world.rig.c, self.farm.world.enrolled, self.farm.xcode, self.kept, caller(), request
        )

    def schedule_as(
        mut self, who_calls: Caller, var request: ScheduleMaintenanceRequest
    ) raises MaintenanceRefused -> ScheduleMaintenanceResponse:
        """`request` made by `who_calls`."""
        return maintenance_schedule(
            self.farm.world.rig.c, self.farm.world.enrolled, self.farm.xcode, self.kept, who_calls, request
        )

    def get(self, id: String) raises MaintenanceRefused -> GetMaintenanceRunResponse:
        """`Get` of the run `id` by the operator."""
        return maintenance_get(self.farm.world.rig.c, caller(), GetMaintenanceRunRequest(id.copy()))

    def cancel(self, id: String, reason: String) raises MaintenanceRefused -> CancelMaintenanceRunResponse:
        """`Cancel` of the run `id`, with `reason`, by the operator."""
        return maintenance_cancel(self.farm.world.rig.c, caller(), CancelMaintenanceRunRequest(id.copy(), reason.copy()))

    def list(self, states: List[Int], limit: UInt32) raises MaintenanceRefused -> List[MaintenanceRun]:
        """`List` by the operator of the runs in `states` (`MaintenanceState` numbers), at most `limit`."""
        var asked = List[MaintenanceState]()
        for i in range(len(states)):
            asked.append(MaintenanceState(states[i]))
        return maintenance_list(self.farm.world.rig.c, caller(), ListMaintenanceRunsRequest(asked^, limit)).runs.copy()

    def retry(
        self, run: String, host: String, reason: String
    ) raises MaintenanceRefused -> RetryMaintenanceHostResponse:
        """`RetryHost` of `host` in the run `run`, with `reason`, by the operator."""
        return maintenance_retry_host(
            self.farm.world.rig.c, caller(), RetryMaintenanceHostRequest(run.copy(), host.copy(), reason.copy())
        )

    def retry_as(self, who_calls: Caller, run: String, host: String, reason: String) raises -> Int:
        """The number of the refusal of a `RetryHost` made by `who_calls`, or `NONE`."""
        try:
            _ = maintenance_retry_host(
                self.farm.world.rig.c, who_calls, RetryMaintenanceHostRequest(run.copy(), host.copy(), reason.copy())
            )
        except refused:
            return refused.number
        return NONE

    def put_back_as(mut self, who_calls: Caller, run: String, host: String, reason: String) raises -> Int:
        """The number of the refusal of a `PutBack` made by `who_calls`, or `NONE`."""
        try:
            _ = maintenance_put_back(
                self.farm.world.rig.c,
                self.notes,
                who_calls,
                PutBackMaintenanceHostRequest(run.copy(), host.copy(), reason.copy()),
            )
        except refused:
            return refused.number
        return NONE

    def put_back(
        mut self, run: String, host: String, reason: String
    ) raises MaintenanceRefused -> PutBackMaintenanceHostResponse:
        """`PutBack` of `host` in the run `run`, with `reason`, by the operator."""
        return maintenance_put_back(
            self.farm.world.rig.c,
            self.notes,
            caller(),
            PutBackMaintenanceHostRequest(run.copy(), host.copy(), reason.copy()),
        )

    # ---- what the coordinator holds ----------------------------------------------------------

    def ops(self) -> OpsState:
        """The operations state."""
        return self.farm.world.ops()

    def runs(self) -> List[Run]:
        """The maintenance runs the store holds."""
        return self.farm.world.ops().maintenance_runs.copy()

    def audit(self) raises -> List[AuditEntry]:
        """Every audit entry, oldest first."""
        return self.farm.world.audit()

    def snapshot(self) raises -> Unchanged:
        """The state a refused call leaves, with the length of the audit (`kept`)."""
        return Unchanged(self.farm.world.state(), len(self.farm.world.audit()))

    def seed_runs(mut self, var more: List[Run]) raises:
        """Appends `more` to the runs the store holds, as a later release's decisions leave them."""
        var open = self.farm.world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        for i in range(len(more)):
            open.state.maintenance_runs.append(more[i].copy())
        _ = self.farm.world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def store_runs(mut self, var held: List[Run]) raises:
        """Makes the runs the store holds `held`."""
        var open = self.farm.world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
        open.state.maintenance_runs = held^
        _ = self.farm.world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))

    def state_of_host(self, id: String) -> Optional[RunHost]:
        """The turn of the host `id` in the first run the store holds."""
        var held = self.runs()
        if len(held) == 0:
            return Optional[RunHost]()
        for h in range(len(held[0].hosts)):
            if held[0].hosts[h].host_id == id:
                return Optional[RunHost](held[0].hosts[h].copy())
        return Optional[RunHost]()

    def turn_of(self, id: String) raises -> RunHost:
        """The turn of the host `id` in the first run the store holds."""
        var found = self.state_of_host(id)
        if not found:
            raise Error("the run holds no host " + id)
        return found.take()

    # ---- the heartbeat the decision answers --------------------------------------------------

    def basis_of(mut self, host: String) raises -> Basis:
        """What the decision reads for the host `host` now: the state, the fleet, the reports kept, the groups of the hosts, the
        group's table, and the Xcode store as it is read."""
        var basis = Basis()
        ref core = self.farm.world.rig.c.core
        basis.state = core.ops.state()
        basis.fleet = core.fleet_state().fleet.copy()
        basis.kept = self.kept.copy()
        var enrolled = self.farm.world.enrolled.enrolled_hosts()
        var group = String()
        for i in range(len(enrolled)):
            basis.enroll(enrolled[i].node_id, enrolled[i].host_group)
            if enrolled[i].node_id == host:
                group = enrolled[i].host_group.copy()
        var policy = policy_of(group_policies(core), group)
        basis.policy = policy.maintenance.copy()
        basis.bake_beats = policy.bake_beats
        basis.unix_now = core.ops.unix_now()
        basis.now = core.now()
        basis.archives = xcode_archives(self.farm.xcode)
        return basis^

    def decide(mut self, host: String) raises -> Verdict:
        """What a heartbeat of the host `host`, already heard, is decided: its report read as the engine reads it, the rules asked,
        a start stored."""
        var basis = self.basis_of(host)
        var before = basis.state.maintenance_runs.copy()
        var verdict = basis.heard(host)
        if not same_runs(before, basis.state.maintenance_runs):
            self.store_runs(basis.state.maintenance_runs.copy())
        return verdict^

    def tell_report(
        mut self, host: String, var report: MaintenanceReport, platform: Platform = Platform.LINUX_X86_64
    ) raises -> Verdict:
        """A heartbeat of `host` that carries `report`: heard, then decided."""
        self.hear_report(host, True, report^, platform)
        return self.decide(host)

    def tell(mut self, host: String, var report: MaintenanceReport, platform: Platform = Platform.LINUX_X86_64) raises -> Optional[Order]:
        """The order the coordinator answers a heartbeat of `host` with, if any."""
        return order_of(self.tell_report(host, report^, platform))


def order_of(verdict: Verdict) -> Optional[Order]:
    """The `maintain` a verdict sends, if it sends one: a started turn's, or a turn's that its daemon has not reported."""
    if verdict.kind == Verdict.START:
        ref ordered = verdict.ordered.value()
        return Optional[Order](Order.maintain_of(ordered.maintain.copy(), ordered.order_id.copy(), ordered.order_try))
    if verdict.kind == Verdict.IN_TURN and verdict.resend:
        ref ordered = verdict.resend.value()
        return Optional[Order](Order.maintain_of(ordered.maintain.copy(), ordered.order_id.copy(), ordered.order_try))
    return Optional[Order]()


comptime NONE: Int = -1
"""What the `*_refusal` helpers answer for a call that was not refused."""


def same_proto[T: Serializable](a: T, b: T) raises -> Bool:
    """Whether two generated messages are equal: they encode to the same bytes (the messages have no `==`)."""
    return encode_proto(a) == encode_proto(b)


def hold_host(mut rig: MaintRig, service: String, host: String) raises:
    """The operator holds `service` on the host `host`."""
    var scope = ProtoScope(1, Optional[String](host.copy()), Optional[String](), Optional[WholeFleet]())
    _ = hold(
        rig.farm.world.rig.c,
        rig.farm.world.seams,
        caller(),
        HoldRequest(Optional[ProtoScope](scope^), service.copy(), String("looking")),
    )


def seed_hold(mut rig: MaintRig, service: String, var scope: HoldScope) raises:
    """A hold of `service` on `scope`, as another release's decisions leave it."""
    var open = rig.farm.world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.holds.append(HoldMark(service.copy(), scope^, String("looking"), String("operator"), UNIX))
    _ = rig.farm.world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


def seed_exclusion(mut rig: MaintRig, service: String, node: String) raises:
    """The host `node` excluded from `service`."""
    var open = rig.farm.world.rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    open.state.excluded.append(Exclusion(service.copy(), node.copy(), String("broken")))
    _ = rig.farm.world.rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))


def schedule_refusal(mut rig: MaintRig, var request: ScheduleMaintenanceRequest) raises -> Int:
    """The number of the refusal of a `Schedule` of `request` by the operator, or `NONE`."""
    try:
        _ = rig.schedule(request^)
    except refused:
        return refused.number
    return NONE


def schedule_refusal_as(mut rig: MaintRig, who_calls: Caller, var request: ScheduleMaintenanceRequest) raises -> Int:
    """The number of the refusal of a `Schedule` of `request` by `who_calls`, or `NONE`."""
    try:
        _ = rig.schedule_as(who_calls, request^)
    except refused:
        return refused.number
    return NONE


def cancel_refusal(mut rig: MaintRig, id: String, reason: String) raises -> Int:
    """The number of the refusal of a `Cancel` of the run `id`, or `NONE`."""
    try:
        _ = rig.cancel(id, reason)
    except refused:
        return refused.number
    return NONE


def get_refusal(rig: MaintRig, id: String) raises -> Int:
    """The number of the refusal of a `Get` of the run `id`, or `NONE`."""
    try:
        _ = rig.get(id)
    except refused:
        return refused.number
    return NONE


def list_refusal(rig: MaintRig, states: List[Int], limit: UInt32) raises -> Int:
    """The number of the refusal of a `List`, or `NONE`."""
    try:
        _ = rig.list(states, limit)
    except refused:
        return refused.number
    return NONE


def retry_refusal(rig: MaintRig, run: String, host: String, reason: String) raises -> Int:
    """The number of the refusal of a `RetryHost`, or `NONE`."""
    try:
        _ = rig.retry(run, host, reason)
    except refused:
        return refused.number
    return NONE


def put_back_refusal(mut rig: MaintRig, run: String, host: String, reason: String) raises -> Int:
    """The number of the refusal of a `PutBack`, or `NONE`."""
    try:
        _ = rig.put_back(run, host, reason)
    except refused:
        return refused.number
    return NONE


def refused_as(mut rig: MaintRig, who_calls: Caller, call: String) raises -> Int:
    """The number of the refusal of a `Cancel`, `List` or `Get` (`call`) of the run `run-2-3` made by `who_calls`, or `NONE`."""
    ref c = rig.farm.world.rig.c
    try:
        if call == "cancel":
            _ = maintenance_cancel(c, who_calls, CancelMaintenanceRunRequest(String("run-2-3"), String(REASON)))
        elif call == "get":
            _ = maintenance_get(c, who_calls, GetMaintenanceRunRequest(String("run-2-3")))
        else:
            _ = maintenance_list(c, who_calls, ListMaintenanceRunsRequest(List[MaintenanceState](), 0))
    except refused:
        return refused.number
    return NONE
