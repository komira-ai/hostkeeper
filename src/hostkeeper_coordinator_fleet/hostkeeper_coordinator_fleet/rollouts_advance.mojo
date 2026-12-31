# =============================================================================
# rollouts_advance.mojo -- an update plan entering the stages it may enter by itself.
# =============================================================================
#
# The port of `kept`, `entered` and `advance` of crates/hostkeeper-coordinator/src/rollouts.rs (docs/design/host-updates.md,
# section 3.6; the position's own type, `Rollout`, is the store's, and `View` and `reach` are hostkeeper_decide's).
# `advance` writes, for a service at its desired version, the position its plan reaches by itself now (every stage it may
# enter): one write, with one audit entry by the coordinator, claimed on the backend first so that two coordinators that
# reached the same stage enter it once. Nothing is written while a halt holds every host of the service at the desired
# version, its version is marked bad, the plan is paused or the coordinator is quiet, nor when the plan has no host left to
# order. A write that fails is logged, and the next heartbeat tries again; the decision reads the position the plan reaches
# either way.
#
# Differences from the Rust: the fleet is the `FleetState` (the marks the decision reads are put back with
# `Fleet.set_marks`); the closure of `change` is the open and land pair of the ops store.
# =============================================================================

from log import ArgStr, Field, error, info

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.decision import StageClaim
from hostkeeper_coordinator_store.ops_store import OpsStore, Write
from hostkeeper_coordinator_store.ordered import OrderedSet
from hostkeeper_coordinator_store.rollouts import Pause as StorePause, Rollout as StoreRollout

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.rollouts import Rollout
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stages import View, reach

from hostkeeper_coordinator_fleet.acks import audit_entry
from hostkeeper_coordinator_fleet.bridge import group_of, marks_of, rollout_of
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.halt import stops


def kept(view: View) -> StoreRollout:
    """The position `view` holds, to be kept."""
    var done = OrderedSet()
    var names = view.done.keys()
    for i in range(len(names)):
        _ = done.insert(names[i])
    var paused = Optional[StorePause]()
    if view.paused:
        paused = Optional[StorePause](StorePause(view.paused.value().by.copy(), view.paused.value().reason.copy()))
    var entered_count = UInt32.max
    if view.entered < Int(UInt32.max):
        entered_count = UInt32(view.entered)
    return StoreRollout(Optional[Version](view.version.copy()), entered_count, done^, paused^)


def entered(service: String, view: View) -> String:
    """The reason of the audit entry of entering the stage `view` is in."""
    return String(service, " ", view.version, ": stage ", view.current, " of ", len(view.stages), " (", view.size(), " hosts)")


def _rolled(def_: ServiceDef, want: Desired, state: FleetState) -> Bool:
    """Whether every host heard runs the version and none is to install it: nothing is left to order, and the plan is not
    built at all."""
    var counted = state.fleet.hosts_of(def_.name)
    for i in range(len(counted)):
        if def_.scope and counted[i].host.role_name() != def_.scope.value().group.as_str():
            continue
        if counted[i].host.beat.version != want.version or counted[i].host.beat.updating:
            return False
    var nodes = state.fleet.nodes()
    for i in range(len(nodes)):
        if not nodes[i].node.announced.contains(def_.name) and state.fleet.is_assigned(def_, nodes[i].id):
            return False
    return True


def advance[B: Backend](def_: ServiceDef, want: Desired, ops: OpsStore[B], mut state: FleetState, now: Int):
    """Writes the position the plan of `def_` at its desired version `want` reaches by itself now, after a heartbeat and
    under the fleet's lock (the module's header)."""
    var service = def_.name.copy()
    var group = group_of(def_)
    var snapshot = ops.state()
    var marks = snapshot.marks_in(group, service)
    var stopped = stops(marks, want.version)
    for i in range(len(marks.bad)):
        if marks.bad[i] == want.version:
            stopped = True
    if _rolled(def_, want, state) or stopped or state.fleet.is_quiet(now):
        return
    var kept_now = snapshot.rollout_in(group, service)
    var kept_view = Optional[Rollout]()
    if kept_now:
        kept_view = Optional[Rollout](rollout_of(kept_now.value()))
    var view = View.of(def_, want, kept_view, state.fleet, now)
    if view.paused:
        return
    # A plan with nothing left to order (every eligible host had rolled when the coordinator heard it) enters its stages
    # without a word: there is no position worth keeping.
    var reached = reach(def_, want, view^, False, state.fleet, now)
    if not reached or reached.value().finished():
        return
    var view_now = reached.take()
    var record = kept(view_now)
    var audit = audit_entry(String(COORDINATOR), String("rollout_advance"), service, entered(service, view_now))
    var group_text = Optional[String]()
    if group:
        group_text = Optional[String](group.value().as_str())
    audit.host_group = group_text.copy()
    # The compare-and-set of the stage (section 5.3 of the multi-instance design): the plan's row moves on only from the
    # stage this decision read it at, so two coordinators that reached the same stage enter it once, and write one line.
    var from_stage = Optional[UInt64]()
    if kept_now and kept_now.value().version and kept_now.value().version.value() == want.version:
        from_stage = Optional[UInt64](UInt64(kept_now.value().entered))
    var claim = StageClaim(group_text^, service.copy(), want.version.as_str(), from_stage, UInt64(record.entered))
    try:
        if not ops.claim_stage(claim):
            info["another coordinator entered the plan's stage first", "hostkeeper_coordinator_fleet.rollouts_advance"](
                Field("service", ArgStr(service.copy()))
            )
            return
    except why:
        error["the plan's next stage was not claimed", "hostkeeper_coordinator_fleet.rollouts_advance"](
            Field("service", ArgStr(service.copy())), Field("why", ArgStr(String(why)))
        )
        return
    try:
        var open = ops.open_change(Write.BEFORE_MEMORY)
        open.state.set_rollout_in(group, service, record^)
        _ = ops.land(open^, audit^)
        state.fleet.set_marks(marks_of(ops.state()))
    except why:
        error["the plan's next stage was not entered", "hostkeeper_coordinator_fleet.rollouts_advance"](
            Field("service", ArgStr(service.copy())), Field("why", ArgStr(String(why)))
        )
