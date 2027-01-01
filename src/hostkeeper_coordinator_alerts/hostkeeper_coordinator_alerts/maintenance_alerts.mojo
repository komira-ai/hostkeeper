# =============================================================================
# maintenance_alerts.mojo -- the alerts of the maintenance runs: `maintenance_halted` and `maintenance_not_back`, the host a turn is
# silent for, which `silent_host` leaves to them, and the coordinator's note that a rebooting host did not come back.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_maintenance.rs (docs/design/maintenance-updates.md, sections 5.4 and 5.7): `halted`,
# `not_back`, `silent_hosts`, `note_not_back` (with `turns_at`, `place`, `away` and `not_back_entry`). `in_turn` is turns.mojo's, which
# the alerts of host health read.
#
# Both alerts are derived from the ops state's runs alone, so every coordinator over one database derives the same, the book logs each
# once, and each clears when the stored step moves on: a halted turn when its daemon reports another step (after an operator's
# `RetryHost` or `PutBack`), a turn not back when the host reports again.
#
# Differences from the Rust:
# - `note_not_back` is a function of the coordinator's `Core`: it is split in `not_back_gone` (what is read: the turns stored
#   rebooting whose host was silent for its group's `return_secs`) and `mark_not_back` (the one change that stores them), so a test can
#   make the change over a read that is out of date; the Rust's `decide_changes` closure is `open_change`, an edit of the open state and
#   `land_many` (or `abandon` when nothing was changed).
# - The fleet is the decision's `Fleet` of the fleet state (`Core.fleet_state`); the silence of a host is on the coordinator's clock in
#   whole seconds.
#
# Not here (the observation's): the call of `note_not_back` at the start of each observation (observe.mojo).
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_config import debug_str
from hostkeeper_wire import HostId, Platform

from hostkeeper_decide.fleet import Fleet

from hostkeeper_coordinator_fleet.bridge import run_is_repair
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_STEP
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.maintenance_runs import Act, Run, RunHost, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_maintenance.maintenance_effective import effective_of
from hostkeeper_coordinator_maintenance.service_maintain import group_policy

from hostkeeper_coordinator_alerts.alerts import Alert, Said, Subject
from hostkeeper_coordinator_alerts.kind import Kind

comptime _MODULE = "hostkeeper_coordinator_alerts.maintenance_alerts"


def _place(host: RunHost) -> String:
    """Where the run took the host of the turn `host`, in the words of an alert."""
    if host.host_group == "":
        return "in no host group"
    return "in host group " + host.host_group


def halted(ops: OpsState) -> List[Alert]:
    """`maintenance_halted`: each host whose turn is stored halted, with the run, the group and the reason its daemon gave, and the
    act queued for it, if one is. A host held halted by a repair run (`held_for_repair`, or a drain that failed) is told cordoned for
    repair, which only a put back with notes ends: a repair run is neither retried nor cancelled."""
    var out = List[Alert]()
    for r in range(len(ops.maintenance_runs)):
        ref run = ops.maintenance_runs[r]
        for h in range(len(run.hosts)):
            ref turn = run.hosts[h]
            if turn.step != Step.HALTED:
                continue
            var host = turn.host_id.copy()
            var said = String("its daemon gave no reason")
            if turn.reason != "":
                said = "its daemon said " + debug_str(turn.reason)
            var queued = String()
            if turn.queued:
                if turn.queued.value() == Act.RETRY:
                    queued = "; a retry is sent to its daemon"
                else:
                    queued = "; a put back is sent to its daemon"
            var message: String
            if run_is_repair(run):
                message = (
                    host
                    + " is cordoned for repair by maintenance run "
                    + run.id
                    + ", "
                    + _place(turn)
                    + ": "
                    + said
                    + "; it stays drained and cordoned, and is ordered nothing, until an operator repairs it and puts it back with"
                    " Maintenance.PutBack, with notes on what was done"
                    + queued
                )
            else:
                message = (
                    host
                    + " halted in its turn of maintenance run "
                    + run.id
                    + ", "
                    + _place(turn)
                    + ": "
                    + said
                    + "; the host stays cordoned and no further host of its group starts in the run until an operator acts with"
                    " Maintenance.RetryHost or Maintenance.PutBack (Maintenance.Cancel ends the run but leaves the host halted)"
                    + queued
                )
            out.append(
                Alert(
                    Subject.of(Kind.MAINTENANCE_HALTED, host=host, group=turn.host_group),
                    message^,
                    Said(),
                )
            )
    return out^


def not_back(ops: OpsState) -> List[Alert]:
    """`maintenance_not_back`: each host whose turn is stored not back, with the run, the group and since when."""
    var out = List[Alert]()
    for r in range(len(ops.maintenance_runs)):
        ref run = ops.maintenance_runs[r]
        for h in range(len(run.hosts)):
            ref turn = run.hosts[h]
            if turn.step != Step.NOT_BACK:
                continue
            var host = turn.host_id.copy()
            out.append(
                Alert(
                    Subject.of(Kind.MAINTENANCE_NOT_BACK, host=host, group=turn.host_group),
                    (
                        host
                        + " did not come back in its turn of maintenance run "
                        + run.id
                        + ", "
                        + _place(turn)
                        + ": it was rebooting and stayed silent past its group's return_secs, as noted at unix "
                        + String(turn.since_unix)
                        + "; it stays cordoned (its hold file keeps it so), no further host of its group starts in the run, and its"
                        " turn goes on when it reports again"
                    ),
                    Said(),
                )
            )
    return out^


def _away(ops: OpsState, host: String) -> Bool:
    """Whether the host `host` has a turn of any run stored rebooting or not back."""
    for r in range(len(ops.maintenance_runs)):
        ref run = ops.maintenance_runs[r]
        for h in range(len(run.hosts)):
            ref turn = run.hosts[h]
            if turn.host_id == host and (turn.step == Step.REBOOTING or turn.step == Step.NOT_BACK):
                return True
    return False


def silent_hosts(fleet: Fleet, ops: OpsState, now: Int, silent_after: Int) -> List[Alert]:
    """`silent_host`: each host heard since the start whose last heartbeat is `silent_after` seconds old or older at `now`, but a
    host whose turn of a run is stored rebooting or not back: its silence is its reboot, which `maintenance_not_back` follows once it
    lasts past its group's `return_secs`."""
    var out = List[Alert]()
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        var id = nodes[i].id.as_str()
        if _away(ops, id):
            continue
        var silent = 0
        if now > nodes[i].node.seen:
            silent = now - nodes[i].node.seen
        if silent >= silent_after:
            out.append(
                Alert(
                    Subject.of(Kind.SILENT_HOST, host=id),
                    id + " has not heartbeated for " + String(silent) + " s (the threshold is " + String(silent_after) + " s)",
                    Said(),
                )
            )
    return out^


def _not_back_entry(host: String, group: String, run_id: String) -> AuditEntry:
    """An audit entry of the coordinator's, `maintenance_step`, about the host `host`'s turn of the run `run_id` in the group `group`
    (empty: none), as `service_maintain` words one."""
    var entry = AuditEntry.new(String(COORDINATOR), String(MAINTENANCE_STEP))
    entry.node_id = Optional[String](host.copy())
    if group != "":
        entry.host_group = Optional[String](group.copy())
    entry.reason = Optional[String]("run " + run_id + " " + Step.NOT_BACK.as_str())
    return entry^


struct Rebooting(Copyable, Movable):
    """A turn stored rebooting: its run's id, its host's id and its group."""

    var run_id: String
    var host: String
    var group: String

    def __init__(out self, var run_id: String, var host: String, var group: String):
        self.run_id = run_id^
        self.host = host^
        self.group = group^


def rebooting_turns(ops: OpsState) -> List[Rebooting]:
    """The turns of `ops` stored rebooting, each with its run and group."""
    var out = List[Rebooting]()
    for r in range(len(ops.maintenance_runs)):
        ref run = ops.maintenance_runs[r]
        for h in range(len(run.hosts)):
            if run.hosts[h].step == Step.REBOOTING:
                out.append(Rebooting(run.id.copy(), run.hosts[h].host_id.copy(), run.hosts[h].host_group.copy()))
    return out^


def not_back_gone[B: Backend](core: Core[B]) -> List[Rebooting]:
    """The turns stored rebooting whose host has been silent for its group's `return_secs`. A host's silence is read on the
    coordinator's clock: from its last heartbeat when the fleet holds it, else from the fleet's start, since a coordinator that has
    not heard a host since it started knows nothing later of it. A host whose platform is unknown (not in the fleet) is taken for the
    platform with the larger `return_secs`, so it is never marked early."""
    var rebooting = rebooting_turns(core.ops.state())
    var gone = List[Rebooting]()
    if len(rebooting) == 0:
        return gone^
    var now = core.now()
    var fleet = core.fleet_state().fleet.copy()
    for i in range(len(rebooting)):
        var node = Optional[Tuple[Int, Platform]]()
        try:
            var found = fleet.node(HostId.parse(rebooting[i].host))
            if found:
                node = Optional[Tuple[Int, Platform]]((found.value().seen, found.value().platform))
        except _:
            pass
        var table = group_policy(core, rebooting[i].group).maintenance.copy()
        var since: Int
        var return_secs: UInt64
        if node:
            since = node.value()[0]
            return_secs = effective_of(table, node.value()[1]).return_secs
        else:
            since = fleet.started()
            return_secs = max(
                effective_of(table, Platform.LINUX_X86_64).return_secs, effective_of(table, Platform.DARWIN_ARM64).return_secs
            )
        var silent = 0
        if now > since:
            silent = now - since
        if UInt64(silent) >= return_secs:
            gone.append(rebooting[i].copy())
    return gone^


def mark_not_back[B: Backend](core: Core[B], gone: List[Rebooting]):
    """Stores each turn of `gone` still stored rebooting as not back, with the time now, audited `maintenance_step` by the
    coordinator, all in one change; a turn that is no longer rebooting by the time the change is made is left alone. A change the
    store refuses is logged, and the next observation makes it again."""
    if len(gone) == 0:
        return
    var unix = core.ops.unix_now()
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        var audit = List[AuditEntry]()
        for i in range(len(gone)):
            for r in range(len(open.state.maintenance_runs)):
                if open.state.maintenance_runs[r].id != gone[i].run_id:
                    continue
                for h in range(len(open.state.maintenance_runs[r].hosts)):
                    if open.state.maintenance_runs[r].hosts[h].host_id != gone[i].host:
                        continue
                    if open.state.maintenance_runs[r].hosts[h].step != Step.REBOOTING:
                        break
                    open.state.maintenance_runs[r].hosts[h].step = Step.NOT_BACK
                    open.state.maintenance_runs[r].hosts[h].since_unix = unix
                    audit.append(_not_back_entry(gone[i].host, gone[i].group, gone[i].run_id))
                    break
                break
        if len(audit) == 0:
            core.ops.abandon(open^)
            return
        _ = core.ops.land_many(open^, audit^)
    except why:
        warn[
            "a host not back in its maintenance turn could not be stored: the next observation notes it again", _MODULE
        ](Field("why", ArgStr(String(why))))


def note_not_back[B: Backend](core: Core[B]):
    """Stores each turn stored rebooting whose host has been silent for its group's `return_secs` as not back (`not_back_gone`,
    `mark_not_back`); each observation of the alerts makes it first, so a turn is marked within one observation of `return_secs`
    passing."""
    mark_not_back(core, not_back_gone(core))
