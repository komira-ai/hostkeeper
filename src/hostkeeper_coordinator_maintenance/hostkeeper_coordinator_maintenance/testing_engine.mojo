# =============================================================================
# testing_engine.mojo -- what the tests of the engine of a heartbeat's maintenance share: real heartbeats through `MaintainSeams`.
# =============================================================================
#
# The counterpart of the helpers of crates/hostkeeper-coordinator/src/decide_maintenance_tests.rs (`beat`, `at_step`, `tell`, `starts`,
# `steps`, `in_turn`, `table`, `group_with`, `scheduled`, `maintain_id`) and of service_maintain_tests.rs (`farm`, `farm_beat`,
# `record`, `mac_report`, `two_macs`, `restarted`), over the rig of the operator's calls (`MaintRig`): a heartbeat is answered by the
# fleet's, through `MaintainSeams` over the groups' seams, the rig's enrollment and a snapshot of the Xcode store's archives, so that
# what is stored, audited and answered is the engine's. A public module, since a test cannot import a sibling test file.
#
# The rig holds its `Core` by value: for the length of a heartbeat the `Core` is lent to a `SharedCore` (`swap`), which the seams
# hold a copy of, and taken back after.
# =============================================================================

from hostkeeper_proto.agent_maintenance import (
    DueItem,
    LinuxScope,
    MacosPath,
    Maintain,
    MaintainAction,
    MaintenanceKind,
    MaintenanceReport,
    MaintenanceRunState,
    MaintenanceStep,
    XcodeEntry,
)
from hostkeeper_proto.hostgroups import RolloutPolicy

from hostkeeper_wire import Health, Heartbeat, HostId, Platform, ServiceBeat, ServiceReply

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.verdict_store import VerdictFile

from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.bridge import step_in_turn
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.heartbeat import Answered
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import beat_of, new_daemon, who
from hostkeeper_coordinator_fleet.testing import runs as beat_runs
from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE

from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_groups.testing_host_groups import SELF, hear_installers

from hostkeeper_daemon_maintenance.collect_proto import new_report

from hostkeeper_coordinator_maintenance.decide_maintenance import Ordered
from hostkeeper_coordinator_maintenance.maintenance import FEATURE, KeptReports, settle_report, text_of
from hostkeeper_coordinator_maintenance.maintenance_seams import MaintainSeams, SharedCore
from hostkeeper_coordinator_maintenance.maintenance_xcode import xcode_archives
from hostkeeper_coordinator_maintenance.service_maintain import FixedArchives
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MaintRig,
    UNIX,
    batch_policy,
    group_request,
    linux,
    linux_reboot,
    report_of,
)

comptime RUN: StaticString = "run-1900000000-1"
"""The id of the first run a rig stores."""

comptime ORDER: StaticString = "maintain-run-1900000000-1"
"""The order id of `RUN`'s `maintain`."""

comptime ORDER_2: StaticString = "maintain-run-1900000000-1-2"
"""The order id of `RUN`'s second offer to a host, after it deferred once."""

comptime ORDER_3: StaticString = "maintain-run-1900000000-1-3"
"""The order id of `RUN`'s third offer to a host, after it deferred twice."""


def stand_in() raises -> Core[Fake]:
    """A `Core` over a store of its own, to hold the place of the rig's while the rig's is lent."""
    var fake = Fake()
    var ops = OpsStore[Fake].over(fake.copy(), fake.ops())
    var desired = DesiredStore[Fake].over(fake.copy(), fake.desired())
    var verdicts = VerdictFile[Fake].over(fake.copy(), fake.verdicts())
    return Core[Fake](ops^, desired^, verdicts^, Time.manual(0))


def at_record(
    var report: MaintenanceReport, run_id: String, order_id: String, step: Int, applied: List[MaintenanceKind] = List[MaintenanceKind](), reason: String = String()
) -> MaintenanceReport:
    """`report` with the run record of `run_id` taken by `order_id`, at `step` (a `MaintenanceStep` number), with `applied` and `reason`."""
    report.run = Optional[MaintenanceRunState](
        MaintenanceRunState(run_id, order_id, MaintenanceStep(step), applied.copy(), reason)
    )
    return report^


def linux_report() -> MaintenanceReport:
    """The report of a host that lists a Linux update due and names no run."""
    return report_of(linux())


def at_step(step: Int) -> MaintenanceReport:
    """`linux_report` with the run record of `RUN` taken by `ORDER` at `step`."""
    return at_record(linux_report(), String(RUN), String(ORDER), step)


def report_at(order_id: String, step: Int, reason: String = String()) -> MaintenanceReport:
    """`linux_report` with the run record of `RUN` taken by `order_id` at `step`, with `reason`."""
    return at_record(linux_report(), String(RUN), order_id, step, List[MaintenanceKind](), reason)


def beat_with(
    mut rig: MaintRig,
    host: String,
    var listed: List[ServiceBeat],
    announces: Bool,
    report: Optional[MaintenanceReport],
    platform: Platform = Platform.LINUX_X86_64,
    orders: Bool = True,
) raises -> Answered:
    """The answer to a heartbeat of `host` that lists `listed`, carries `report` (settled into the kept reports as the heartbeat handler
    does), and announces `maintenance-v1` when `announces`, through the engine; over the JSON route (`orders` false) no typed order is
    carried."""
    var identity = who(host, "storage")
    var features = new_daemon()
    features.append(String("install-v1"))
    features.append(String(FORCE_ROLLBACK_FEATURE))
    if announces:
        features.append(String(FEATURE))
    var names = List[String]()
    for i in range(len(listed)):
        names.append(listed[i].name.copy())
    hear_installers(rig.farm.world.rig.c.core, identity, names, features.copy())
    var made = beat_of(features, listed^)
    made.platform = platform
    if announces and report:
        made.maintenance = Optional[String](text_of(report.value()))
    settle_report(rig.farm.world.rig.c.core, rig.kept, identity, made)
    var group = rig.farm.world.group_seams()
    var hosts = rig.farm.world.enrolled.copy()
    var archives = FixedArchives(xcode_archives(rig.farm.xcode))
    var lent = stand_in()
    swap(lent, rig.farm.world.rig.c.core)
    var shared = SharedCore[Fake](lent^)
    var seams = MaintainSeams[type_of(group), Fake, FakeEnrolled, FixedArchives](
        group^, shared.copy(), rig.kept.copy(), hosts^, archives^
    )
    var answered: Answered
    try:
        if orders:
            answered = shared.heartbeat_with_orders(seams, identity.copy(), made^, TrustedRootSaid())
        else:
            answered = Answered(shared.heartbeat_over_json(seams, identity.copy(), made^), Optional[Order]())
    except why:
        shared.swap_with(rig.farm.world.rig.c.core)
        raise why^
    shared.swap_with(rig.farm.world.rig.c.core)
    return answered^


def services_of(web: ServiceBeat) raises -> List[ServiceBeat]:
    """The services a heartbeat of the farm lists: `hostkeeper` at 1.0 and `web` as given."""
    var out = List[ServiceBeat]()
    out.append(beat_runs(String(SELF), "1.0"))
    out.append(web.copy())
    return out^


def tell_as(
    mut rig: MaintRig,
    host: String,
    var report: MaintenanceReport,
    healthy: Bool = True,
    announces: Bool = True,
    platform: Platform = Platform.LINUX_X86_64,
    orders: Bool = True,
) raises -> Answered:
    """The answer to a heartbeat of `host` that lists `hostkeeper` and `web` at 1.0 (`web` unhealthy unless `healthy`) and carries
    `report`."""
    var web = beat_runs("web", "1.0")
    if not healthy:
        web.health = Health.UNHEALTHY
    return beat_with(rig, host, services_of(web), announces, Optional[MaintenanceReport](report^), platform, orders)


def tell(mut rig: MaintRig, host: String, var report: MaintenanceReport) raises -> Optional[Order]:
    """The typed order the coordinator answers a heartbeat of `host` that carries `report` with, if any."""
    return tell_as(rig, host, report^).order.copy()


def maintain_id(order: Optional[Order]) -> Optional[String]:
    """The order id of `order` when it is a `maintain`."""
    if order and order.value().kind == Order.MAINTAIN:
        return Optional[String](order.value().order_id.copy())
    return Optional[String]()


def ordered(mut rig: MaintRig, host: String, var report: MaintenanceReport) raises -> Optional[String]:
    """The order id of the `maintain` a heartbeat of `host` that carries `report` is answered with, if any."""
    return maintain_id(tell(rig, host, report^))


def starts(mut rig: MaintRig, host: String) raises -> Bool:
    """Whether a heartbeat of `host` that reports a Linux update due and no run is answered with `RUN`'s `maintain`."""
    var id = ordered(rig, host, linux_report())
    if id:
        if id.value() != String(ORDER):
            raise Error("the order id of the first run: " + id.value())
        return True
    return False


def steps(rig: MaintRig) -> List[String]:
    """Each host of the first run with its step, as `<id>:<step>`."""
    var out = List[String]()
    ref run = rig.runs()[0]
    for h in range(len(run.hosts)):
        out.append(run.hosts[h].host_id + ":" + run.hosts[h].step.as_str())
    return out^


def in_turn(rig: MaintRig) raises -> List[String]:
    """The hosts of the first run in their turn."""
    var out = List[String]()
    var held = rig.runs()
    for h in range(len(held[0].hosts)):
        if step_in_turn(held[0].hosts[h].step):
            out.append(held[0].hosts[h].host_id.copy())
    return out^


def group_with(mut rig: MaintRig, group: String, var policy: RolloutPolicy, hosts: List[String]) raises:
    """The group `group` put with `policy` and the hosts `hosts` in it, each heard to report a Linux update due."""
    rig.put_group(group, policy^)
    for i in range(len(hosts)):
        rig.member(group, hosts[i])
        if starts(rig, hosts[i]):
            raise Error("no run yet: nothing is ordered")


def scheduled(
    var policy: RolloutPolicy, hosts: List[String], window_start: UInt64 = 0, window_end: UInt64 = 0, batch: Optional[UInt32] = Optional[UInt32]()
) raises -> MaintRig:
    """A rig with the group `GROUP` of the policy `policy` and `hosts`, and a run of the group scheduled now that may take its last host."""
    var rig = MaintRig()
    group_with(rig, String(GROUP), policy^, hosts)
    var asked = group_request(String(GROUP))
    asked.take_last_host = True
    asked.window_start_unix = window_start
    asked.window_end_unix = window_end
    asked.batch = batch
    var made = rig.schedule(asked^)
    if made.run.value().id != String(RUN):
        raise Error("the first run: " + made.run.value().id)
    return rig^


def linux_reboot_report() -> MaintenanceReport:
    """The report of a host that lists a Linux update and a reboot due and names no run."""
    return report_of(linux_reboot())


def updates(answered: Answered) -> String:
    """What a heartbeat's answer says of the packages: `update <service>` when it orders one (as the reply or as the typed order),
    else `nothing`."""
    if answered.answer.reply.is_update():
        return String("update ", answered.answer.reply.service().value())
    if answered.order and answered.order.value().kind == Order.UPDATE:
        return String("update ", answered.order.value().service)
    if answered.order and answered.order.value().kind == Order.UNINSTALL:
        return String("uninstall ", answered.order.value().service)
    return String("nothing")


def said(entry: AuditEntry) -> String:
    """What the tests compare of an audit entry: who, the action, the host, the group and the reason."""
    return (
        entry.by
        + "|"
        + entry.action
        + "|"
        + entry.node_id.or_else(String("-"))
        + "|"
        + entry.host_group.or_else(String("-"))
        + "|"
        + entry.reason.or_else(String("-"))
    )


def coordinator_said(action: String, host: String, reason: String) -> String:
    """`said` of an entry of the coordinator's, `action`, about `host` of `GROUP`, with `reason`."""
    return "coordinator|" + action + "|" + host + "|" + String(GROUP) + "|" + reason


def maintenance_audit(rig: MaintRig) raises -> List[String]:
    """The maintenance entries of the coordinator's audit, as `said` says them."""
    var out = List[String]()
    var all = rig.audit()
    for i in range(len(all)):
        if all[i].action.startswith("maintenance_") and all[i].by == "coordinator":
            out.append(said(all[i]))
    return out^


def turn_of(rig: MaintRig, host: String) raises -> RunHost:
    """The turn of `host` in the first run the store holds."""
    return rig.turn_of(host)


def restart(mut rig: MaintRig) raises:
    """A coordinator that starts again over what the fake holds (its enrollment, its store and its Xcode store), which has heard no
    host yet: the reports kept of the hosts are forgotten with the fleet."""
    rig.farm.world.rig.restart()
    var services = web_db_services()
    swap(rig.farm.world.rig.c.core.services, services)
    rig.kept = KeptReports()


def plain_ordered(order_id: String) -> Ordered:
    """A `maintain` of `RUN` decided for a host of `GROUP` under the order id `order_id`: a Linux update, try 1."""
    var kinds: List[MaintenanceKind] = [MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX)]
    var maintain = Maintain(
        String(RUN),
        MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN),
        kinds^,
        LinuxScope(LinuxScope.LINUX_SCOPE_SECURITY),
        Optional[UInt64](),
        MacosPath(MacosPath.MACOS_PATH_INSTALL),
        List[XcodeEntry](),
        List[String](),
        String(),
        1200,
        False,
    )
    return Ordered(String(RUN), String(GROUP), order_id, 1, maintain^)


def since(mut rig: MaintRig, host: String, unix: UInt64) raises:
    """Sets when the turn of `host` in the first run entered its step."""
    var held = rig.runs()
    for h in range(len(held[0].hosts)):
        if held[0].hosts[h].host_id == host:
            held[0].hosts[h].since_unix = unix
    rig.store_runs(held^)


def steps_audited(rig: MaintRig, host: String) raises -> List[String]:
    """The `maintenance_step` entries of the coordinator's audit about `host`, by their reason."""
    var out = List[String]()
    var all = rig.audit()
    for i in range(len(all)):
        if all[i].action == "maintenance_step" and all[i].by == "coordinator" and all[i].node_id.or_else(String()) == host:
            out.append(all[i].reason.or_else(String()))
    return out^
