# =============================================================================
# decide_maintenance_fold.mojo -- the readings of a daemon's report: the turn it says, the refusal it says, the bake it proves.
# =============================================================================
#
# Ports `step_of`, `kind_of`, `folded`, `refused`, `cut` and `baked` of crates/hostkeeper-coordinator/src/decide_maintenance.rs,
# which the heartbeat's settling of a host's maintenance (`fold_maintenance`, `bake_maintenance`) calls with the runs of the ops
# state and the report the host's last heartbeat kept. Each answers what differs from what the runs hold, as indices into the runs
# and the hosts of a run; the caller stores it.
#
# - `folded`: the host's turn as its daemon's report says it now: the step (a daemon's `WAITING`, ordered and not started, is
#   staging), the kinds applied and the reason the report gives (the step's time is `unix_now` when the step changed). None when the
#   host reports no run, a run of none of `runs`, a run taken by another order than the one of the host's turn, a step it does not
#   name, or what is held already; and none for a turn that ended without the host (skipped, not reached) or is done, but for a
#   repair turn an operator put back before it drained, whose daemon took the order after all. A turn folded from halted to another
#   step, or to done, has its queued act cleared (its try is kept).
# - `refused`: the staging turn's refusal its daemon's report says (`MaintenanceReport.refused`): the refusal's token and words
#   (`<token>: <detail>`, cut to 256 bytes at a character's boundary) as the turn's reason, which shows it refused.
# - `baked`: for each turn of the host that is done and still bakes, the healthy heartbeats in a row it has sent since it was done:
#   one more for a heartbeat in which every service it lists is healthy, none after any other; only the turns whose count changes.
#   Nothing while the host is in a turn of any run.
#
# Differences from the Rust: the kept report is given beside the node (the decision's node has none); `baked` takes the group's
# `bake_beats` as a table by the group's name and the value of a group it does not name (`bake_beats_of` is a closure in the Rust);
# each answer is a `Folded` (the two indices and the turn).
# =============================================================================

from hostkeeper_proto.agent_maintenance import MaintenanceStep

from hostkeeper_wire import Health, HostId

from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.bridge import step_in_turn

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Step

from hostkeeper_observe.limits import cut_text

from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.maintenance_runs import (
    bakes,
    kind_from_proto,
    order_id,
    put_back_before_drain,
)
from hostkeeper_coordinator_maintenance.maintenance_runs import refused as host_refused

comptime MAX_REASON: Int = 256
"""The most bytes of a turn's reason, as the operator API gives it (`MaintenanceHost.reason`)."""


struct Folded(Copyable, Movable):
    """A turn that differs from what the runs hold: where it is and what it is now."""

    var run: Int
    """The index of the run in the ops state's runs."""
    var host: Int
    """The index of the host in the run's hosts."""
    var turn: RunHost
    """The host's turn as it is now."""

    def __init__(out self, run: Int, host: Int, var turn: RunHost):
        self.run = run
        self.host = host
        self.turn = turn^


struct Bake(Copyable, Movable):
    """The healthy heartbeats in a row a done host has sent since it was done, when that changed."""

    var run: Int
    """The index of the run in the ops state's runs."""
    var host: Int
    """The index of the host in the run's hosts."""
    var beats: UInt32
    """The count now."""

    def __init__(out self, run: Int, host: Int, beats: UInt32):
        self.run = run
        self.host = host
        self.beats = beats


def step_of(step: MaintenanceStep) -> Optional[Step]:
    """The step a daemon's `step` stands for in a host's turn: its waiting (ordered, not started) is staging, which holds the
    batch place the order took; none for one it did not name."""
    var value = step.value
    if value == MaintenanceStep.MAINTENANCE_STEP_WAITING or value == MaintenanceStep.MAINTENANCE_STEP_STAGING:
        return Optional[Step](Step.STAGING)
    if value == MaintenanceStep.MAINTENANCE_STEP_DRAINING:
        return Optional[Step](Step.DRAINING)
    if value == MaintenanceStep.MAINTENANCE_STEP_APPLYING:
        return Optional[Step](Step.APPLYING)
    if value == MaintenanceStep.MAINTENANCE_STEP_REBOOTING:
        return Optional[Step](Step.REBOOTING)
    if value == MaintenanceStep.MAINTENANCE_STEP_CHECKING:
        return Optional[Step](Step.CHECKING)
    if value == MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK:
        return Optional[Step](Step.PUTTING_BACK)
    if value == MaintenanceStep.MAINTENANCE_STEP_DONE:
        return Optional[Step](Step.DONE)
    if value == MaintenanceStep.MAINTENANCE_STEP_DEFERRED:
        return Optional[Step](Step.DEFERRED)
    if value == MaintenanceStep.MAINTENANCE_STEP_HALTED:
        return Optional[Step](Step.HALTED)
    return Optional[Step]()


def _locate(runs: List[Run], run_id: String, id: HostId) -> Optional[Tuple[Int, Int]]:
    """Where the host `id` is in the run `run_id`: the run's index and the host's."""
    for r in range(len(runs)):
        if runs[r].id != run_id:
            continue
        for h in range(len(runs[r].hosts)):
            if runs[r].hosts[h].host_id == id.as_str():
                return Optional[Tuple[Int, Int]]((r, h))
        return Optional[Tuple[Int, Int]]()
    return Optional[Tuple[Int, Int]]()


def folded(runs: List[Run], kept: Optional[Kept], id: HostId, unix_now: UInt64) -> Optional[Folded]:
    """The host's turn as its daemon's report says it now, when that differs from what `runs` hold (see the module)."""
    if not kept or not kept.value().report.run:
        return Optional[Folded]()
    var said = kept.value().report.run.value().copy()
    var at = _locate(runs, said.run_id, id)
    if not at:
        return Optional[Folded]()
    var r = at.value()[0]
    var h = at.value()[1]
    ref held = runs[r].hosts[h]
    if said.order_id != order_id(held, said.run_id):
        return Optional[Folded]()
    if held.step == Step.SKIPPED or held.step == Step.NOT_REACHED:
        return Optional[Folded]()
    if held.step == Step.DONE and not put_back_before_drain(held):
        return Optional[Folded]()
    var step = step_of(said.step)
    if not step:
        return Optional[Folded]()
    var applied = List[Kind]()
    for i in range(len(said.applied)):
        var kind = kind_from_proto(said.applied[i])
        if kind:
            applied.append(kind.value())
    var turn = held.copy()
    if turn.step != step.value():
        turn.step = step.value()
        turn.since_unix = unix_now
    turn.applied = applied^
    turn.reason = said.halted_reason.copy()
    if host_refused(held) and not host_refused(turn):
        turn.since_unix = unix_now
    if (held.step == Step.HALTED and turn.step != Step.HALTED) or turn.step == Step.DONE:
        turn.queued = Optional[Act]()
    if turn == held:
        return Optional[Folded]()
    return Optional[Folded](Folded(r, h, turn^))


def refused(runs: List[Run], kept: Optional[Kept], id: HostId, unix_now: UInt64) -> Optional[Folded]:
    """The host's staging turn its daemon's report says it refuses (`MaintenanceReport.refused`), when that differs from what
    `runs` hold (see the module)."""
    if not kept or not kept.value().report.refused:
        return Optional[Folded]()
    var report = kept.value().report.copy()
    var said = report.refused.value().copy()
    var at = _locate(runs, said.run_id, id)
    if not at:
        return Optional[Folded]()
    var r = at.value()[0]
    var h = at.value()[1]
    ref held = runs[r].hosts[h]
    var wanted = order_id(held, said.run_id)
    var recorded = False
    if report.run:
        recorded = report.run.value().run_id == said.run_id and report.run.value().order_id == wanted
    if held.step != Step.STAGING or said.order_id != wanted or recorded:
        return Optional[Folded]()
    var turn = held.copy()
    if not host_refused(held):
        turn.since_unix = unix_now
    turn.reason = cut_text(said.refusal + ": " + said.detail, MAX_REASON)
    if turn == held:
        return Optional[Folded]()
    return Optional[Folded](Folded(r, h, turn^))


def baked(
    runs: List[Run],
    node: Optional[Node],
    id: HostId,
    bake_beats: SMap[UInt32],
    default_beats: UInt32,
) -> List[Bake]:
    """The bake of the host `id` after its heartbeat, kept as `node`: for each turn of `runs` that is done and still bakes for its
    group's `bake_beats` (`bake_beats` by the turn's group, `default_beats` for a group it does not name), the index of the run and
    of the host and the healthy heartbeats in a row it has sent since it was done: one more for a heartbeat in which every service
    it lists is healthy, none after any other; only the turns whose count changes. Nothing while the host is in a turn of any run:
    its heartbeats then prove that turn, not the one it is done with."""
    var out = List[Bake]()
    var who = id.as_str()
    for r in range(len(runs)):
        for h in range(len(runs[r].hosts)):
            if runs[r].hosts[h].host_id == who and step_in_turn(runs[r].hosts[h].step):
                return out^
    var healthy = False
    if node:
        healthy = True
        for s in range(len(node.value().announced)):
            if node.value().announced.value_at(s) != Health.HEALTHY:
                healthy = False
    for r in range(len(runs)):
        for h in range(len(runs[r].hosts)):
            ref host = runs[r].hosts[h]
            if host.host_id != who:
                continue
            var need = default_beats
            var named = bake_beats.get(host.host_group)
            if named:
                need = named.value()
            if not bakes(host, need):
                continue
            var held = host.baked_beats
            var beats: UInt32 = 0
            if healthy:
                # `bakes` holds only while `held` is below the group's `bake_beats`, so it cannot overflow.
                beats = held + 1
            if beats != held:
                out.append(Bake(r, h, beats))
    return out^
