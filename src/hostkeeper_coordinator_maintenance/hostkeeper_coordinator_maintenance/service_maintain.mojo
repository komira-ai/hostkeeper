# =============================================================================
# service_maintain.mojo -- a heartbeat's maintenance: the turn a daemon reports, the bake of a done turn, the `maintain` a host is sent.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/service_maintain.rs: the host's turn of a run as its daemon reports it (`fold_maintenance`:
# its run record, else its refusal of the turn's order, stored before anything is decided), the bake of a host whose turn is done,
# counted from the heartbeat before its report is read (`bake_maintenance`), then the `maintain` the host is sent or the package orders it
# is not given (`maintenance_next`), with its two stores: a start (`start_turn`) and the `macos` a host's report leaves out (`skip_macos`).
#
# Each is a change of the ops state made under the fleet's lock and, over a shared store, in the heartbeat's decision transaction. A step,
# a start and a skip are audited by `coordinator` (`maintenance_step`, `maintenance_start`); a bake's count is stored at each heartbeat
# with no entry of its own, and the heartbeat that ends it is audited `maintenance_step` (`baked`). A start is stored before the order is
# answered (storage first): a start that cannot be stored sends no order, and the host is asked again at its next heartbeat. A start,
# fresh or after a deferral, resets the turn's try and queued act of an operator (the order is `RUN`, try 1); a halted host with an
# operator's act queued is sent it at each heartbeat as a resend, under the try it was queued with, and its report that moves the turn
# from halted clears it (`folded`).
#
# Differences from the Rust:
# - The functions take the fleet's `Core`, the reports kept of the hosts (`KeptReports`, which the decision's node does not hold),
#   the fleet's state and, for `maintenance_next`, the enrollment (the hosts' groups) and the Xcode store's archives (`ArchiveSource`):
#   the Rust reads them from the `Coordinator` it is a method of. `maintenance_seams.mojo` is the `Seams` that calls them.
# - The Rust closure of a change is the two calls `open_change` and `land`; a change that finds its turn gone is `abandon`ed.
# - The group policy is read from the desired state once per call (`group_policy`).
#
# Not here (step H14's): the flags, and the wiring of the engine into the program.
# =============================================================================

from log import ArgStr, Field, debug, warn

from hostkeeper_wire import HostId

from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.settings import DeferBackoff

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import MAINTENANCE_START, MAINTENANCE_STEP
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, Skip, Step
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import MaintainNext

from hostkeeper_coordinator_groups.seams import EnrolledHosts

from hostkeeper_coordinator_xcode.xcode_store import Archive

from hostkeeper_coordinator_maintenance.decide_maintenance import Ordered, Skipping, Verdict, View, decide, turn_group
from hostkeeper_coordinator_maintenance.decide_maintenance_fold import Bake, baked, folded, refused
from hostkeeper_coordinator_maintenance.maintenance import FEATURE, KeptReports
from hostkeeper_coordinator_maintenance.maintenance_runs import next_order_id, shown_step, step_may_start
from hostkeeper_coordinator_maintenance.maintenance_tables import group_policies, policy_of

trait ArchiveSource(Deinitable, Movable):
    """Where the engine reads the Xcode store's archives: a turn of a group that keeps Xcode is decided over them."""

    def archives(mut self) -> Optional[List[Archive]]:
        """What the Xcode store holds, in any order (empty without a store); none when it cannot be read."""
        ...


struct FixedArchives(ArchiveSource, Copyable, Movable):
    """The archives as they were read when it was made (`xcode_archives`): what a heartbeat is decided over does not change under it."""

    var held: Optional[List[Archive]]
    """What the store held; none: it could not be read."""

    def __init__(out self, var held: Optional[List[Archive]]):
        self.held = held^

    @staticmethod
    def none_held() -> Self:
        """A coordinator with no Xcode store: it holds no archive."""
        return Self(Optional[List[Archive]](List[Archive]()))

    def archives(mut self) -> Optional[List[Archive]]:
        return self.held.copy()


def entry(action: String, id: HostId, group: String, run_id: String, then: String) -> AuditEntry:
    """An audit entry of the coordinator's, `action`, about the host `id`'s turn of the run `run_id` in the group `group` (empty: none),
    with `then` after the run in its reason."""
    var out = AuditEntry.new(String(COORDINATOR), action)
    out.node_id = Optional[String](id.as_str())
    if group.byte_length() > 0:
        out.host_group = Optional[String](group.copy())
    out.reason = Optional[String]("run " + run_id + then)
    return out^


def group_policy[B: Backend](core: Core[B], group: String) -> Policy:
    """The group policy of the group named `group` (empty: none), or every default."""
    return policy_of(group_policies(core), group)


def fold_maintenance[
    B: Backend
](core: Core[B], kept: KeptReports, mut state: FleetState, id: HostId):
    """Stores the host `id`'s turn as its daemon's last kept report says it, when that differs from what the run holds: by its run
    record (`folded`), else by its refusal of the turn's order (`refused`), audited `maintenance_step` with the step as it is shown
    (`refused` for a refusal), and refreshes the marks of `state`'s fleet from it, so the packages of this heartbeat are decided over the
    turn as stored: a host whose turn ended here takes its place in its plans again at once. A change that cannot be stored is logged,
    and the next heartbeat's report folds it again."""
    var unix_now = core.ops.unix_now()
    var runs = core.ops.state().maintenance_runs.copy()
    var found = folded(runs, kept.get(id), id, unix_now)
    if not found:
        found = refused(runs, kept.get(id), id, unix_now)
    if not found:
        return
    var at = found.take()
    var run_id = runs[at.run].id.copy()
    var audit = entry(String(MAINTENANCE_STEP), id, at.turn.host_group, run_id, " " + shown_step(at.turn))
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        if at.run < len(open.state.maintenance_runs) and open.state.maintenance_runs[at.run].id == run_id:
            if at.host < len(open.state.maintenance_runs[at.run].hosts):
                open.state.maintenance_runs[at.run].hosts[at.host] = at.turn.copy()
        _ = core.ops.land(open^, audit^)
        state.fleet.set_marks(marks_of(core.ops.state()))
    except why:
        warn[
            "a host's maintenance step could not be stored: its next heartbeat reports it again",
            "hostkeeper_coordinator_maintenance.service_maintain",
        ](Field("why", ArgStr(String(why))), Field("node_id", ArgStr(id.as_str())), Field("run", ArgStr(run_id)))


def bake_maintenance[B: Backend](core: Core[B], state: FleetState, id: HostId):
    """Counts the host `id`'s heartbeat toward the bake of a done turn of it (`baked`): the count is stored with no audit entry of its
    own, and the heartbeat that completes the bake, which frees the host's batch place, is audited `maintenance_step` with `baked` after
    the run. A count that cannot be stored is logged; the next healthy heartbeat counts again from what is held."""
    var policies = group_policies(core)
    var need = SMap[UInt32]()
    for i in range(len(policies)):
        need.put(policies.key_at(i), policies.value_at(i).bake_beats)
    var runs = core.ops.state().maintenance_runs.copy()
    var counts = baked(runs, state.fleet.node(id), id, need, Policy().bake_beats)
    if len(counts) == 0:
        return
    store_bakes(core, id, runs, counts, policies)


def store_bakes[
    B: Backend
](core: Core[B], id: HostId, runs: List[Run], counts: List[Bake], policies: SMap[Policy]):
    """Stores the counts `counts`, decided over `runs` as they were read: a count is stored only on the host that is still at the place
    it was read at, in a run of the same id, and still done; nothing else is written."""
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        var audit = List[AuditEntry]()
        for i in range(len(counts)):
            var r = counts[i].run
            var h = counts[i].host
            var run_id = runs[r].id.copy()
            var group = runs[r].hosts[h].host_group.copy()
            var done = counts[i].beats >= policy_of(policies, group).bake_beats
            if r >= len(open.state.maintenance_runs) or open.state.maintenance_runs[r].id != run_id:
                continue
            if h >= len(open.state.maintenance_runs[r].hosts):
                continue
            ref held = open.state.maintenance_runs[r].hosts[h]
            if held.step != Step.DONE:
                continue
            held.baked_beats = counts[i].beats
            if done:
                audit.append(entry(String(MAINTENANCE_STEP), id, group, run_id, " baked"))
        _ = core.ops.land_many(open^, audit^)
    except why:
        warn[
            "a host's maintenance bake could not be stored: its next healthy heartbeat counts again",
            "hostkeeper_coordinator_maintenance.service_maintain",
        ](Field("why", ArgStr(String(why))), Field("node_id", ArgStr(id.as_str())))


def settle_maintenance[
    B: Backend
](core: Core[B], kept: KeptReports, mut state: FleetState, id: HostId):
    """What a heartbeat does with a turn before anything is decided: the bake counts the heartbeats after the one that reports a turn done,
    then the turn the daemon reports is stored."""
    bake_maintenance(core, state, id)
    fold_maintenance(core, kept, state, id)


def order_of(ordered: Ordered) -> Order:
    """The typed order of `ordered`, under the try it was decided with: 1 for a `RUN`, which a resend keeps, a newer one for an
    operator's act queued on a halted turn."""
    return Order.maintain_of(ordered.maintain.copy(), ordered.order_id.copy(), ordered.order_try)


def maintenance_next[
    B: Backend, E: EnrolledHosts, A: ArchiveSource
](
    core: Core[B],
    kept: KeptReports,
    enrolled: E,
    mut archives: A,
    state: FleetState,
    id: HostId,
    orders: Bool,
    now: Int,
) -> MaintainNext:
    """The maintenance of the heartbeat of the host `id` at `now`, decided over `state`'s fleet: a `maintain` only over a transport that
    carries typed orders (`orders`) to a daemon that announced `maintenance-v1` (a lost store is a quiet start, which starts no turn)."""
    var unix_now = core.ops.unix_now()
    var found = turn_group(core.ops.state(), kept, id, unix_now)
    if not found:
        return MaintainNext.free()
    var group = found.value().group.copy()
    var policy = group_policy(core, group)
    var groups = SMap[String]()
    if found.value().waits:
        try:
            var all = enrolled.enrolled_hosts()
            for i in range(len(all)):
                groups.put(all[i].node_id, all[i].host_group.copy())
        except _:
            warn[
                "the hosts' groups cannot be read: no maintenance turn starts at this heartbeat",
                "hostkeeper_coordinator_maintenance.service_maintain",
            ](Field("node_id", ArgStr(id.as_str())))
            return MaintainNext.free()
    # The store is read only for a group that keeps Xcode: with an `xcode_keep` of 0 no order carries any.
    var held = Optional[List[Archive]](List[Archive]())
    if policy.maintenance.xcode_keep != 0:
        held = archives.archives()
    var view = View(groups^, policy.maintenance.copy(), policy.bake_beats, DeferBackoff(Int(policy.defer_backoff.initial_secs), Int(policy.defer_backoff.factor), Int(policy.defer_backoff.max_secs)), unix_now, now, held^)
    var verdict = decide(view, core.ops.state(), state.fleet, kept, id)
    var sends = orders and state.fleet.announced(id, String(FEATURE))
    if verdict.kind == Verdict.FREE:
        return MaintainNext.free()
    if verdict.kind == Verdict.WAITS:
        debug["a host's maintenance turn waits", "hostkeeper_coordinator_maintenance.service_maintain"](
            Field("node_id", ArgStr(id.as_str())), Field("hold", ArgStr(String(verdict.hold)))
        )
        return MaintainNext.free()
    if verdict.kind == Verdict.IN_TURN:
        if verdict.resend and sends:
            return MaintainNext.ordering(order_of(verdict.resend.value()))
        return MaintainNext.busy()
    if verdict.kind == Verdict.START:
        if sends:
            return start_turn(core, id, verdict.ordered.value(), unix_now)
        return MaintainNext.free()
    skip_macos(core, id, verdict.skipping.value(), unix_now)
    return MaintainNext.free()


def skip_macos[B: Backend](core: Core[B], id: HostId, skipping: Skipping, unix_now: UInt64):
    """Stores the `macos` of the host `id`'s turn that waits, or deferred and is offered again, left out at `unix_now`, with why
    (`Verdict.SKIP`), audited `maintenance_step`: the turn goes on without `macos` at its step, or, when `macos` was all it held, ends
    `skipped` with its kinds as they were. Nothing is stored when the turn no longer waits, or is deferred, with `macos` in a run that is
    not cancelled (an operator's `Cancel` in between); a change the store refuses is logged, and the host's next heartbeat decides it
    again."""
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        var r = -1
        var h = -1
        for i in range(len(open.state.maintenance_runs)):
            if open.state.maintenance_runs[i].id != skipping.run_id or Bool(open.state.maintenance_runs[i].cancelled_unix):
                continue
            for j in range(len(open.state.maintenance_runs[i].hosts)):
                ref host = open.state.maintenance_runs[i].hosts[j]
                if host.host_id == id.as_str() and step_may_start(host.step) and _holds_macos(host.kinds):
                    r = i
                    h = j
                    break
            if r >= 0:
                break
        if r < 0:
            core.ops.abandon(open^)
            return
        ref held = open.state.maintenance_runs[r].hosts[h]
        held.skipped_because = Optional[Skip](skipping.why)
        if len(held.kinds) == 1 and held.kinds[0] == Kind.MACOS:
            held.step = Step.SKIPPED
            held.since_unix = unix_now
        else:
            var rest = List[Kind]()
            for k in range(len(held.kinds)):
                if held.kinds[k] != Kind.MACOS:
                    rest.append(held.kinds[k])
            held.kinds = rest^
        var then = " " + held.step.as_str() + " " + skipping.why.as_str()
        var audit = entry(String(MAINTENANCE_STEP), id, skipping.host_group, skipping.run_id, then)
        _ = core.ops.land(open^, audit^)
    except why:
        warn[
            "a host's macOS skip could not be stored: its next heartbeat decides it again",
            "hostkeeper_coordinator_maintenance.service_maintain",
        ](Field("why", ArgStr(String(why))), Field("node_id", ArgStr(id.as_str())), Field("run", ArgStr(skipping.run_id)))


def _holds_macos(kinds: List[Kind]) -> Bool:
    for i in range(len(kinds)):
        if kinds[i] == Kind.MACOS:
            return True
    return False


def start_turn[B: Backend](core: Core[B], id: HostId, ordered: Ordered, unix_now: UInt64) -> MaintainNext:
    """Stores the start of the host `id`'s turn decided as `ordered` at `unix_now` (its step staging, audited `maintenance_start`; a
    deferred host's offer counted, its reason and the kinds it applied cleared) and answers its order. Nothing is stored or sent when
    the store refuses the change, or when the turn no longer waits, or is deferred, under the order id decided, in a run that is not
    cancelled by the time it is stored (an operator's `Cancel`, or another coordinator's start, in between)."""
    var run_id = ordered.run_id.copy()
    var audit = entry(String(MAINTENANCE_START), id, ordered.host_group, run_id, String())
    try:
        var open = core.ops.open_change(Write.BEFORE_MEMORY)
        var r = -1
        var h = -1
        for i in range(len(open.state.maintenance_runs)):
            if open.state.maintenance_runs[i].id != run_id or Bool(open.state.maintenance_runs[i].cancelled_unix):
                continue
            for j in range(len(open.state.maintenance_runs[i].hosts)):
                ref host = open.state.maintenance_runs[i].hosts[j]
                if (
                    host.host_id == id.as_str()
                    and step_may_start(host.step)
                    and next_order_id(host, run_id) == ordered.order_id
                ):
                    r = i
                    h = j
                    break
            if r >= 0:
                break
        if r < 0:
            core.ops.abandon(open^)
            return MaintainNext.busy()
        ref held = open.state.maintenance_runs[r].hosts[h]
        if held.step == Step.DEFERRED:
            if held.offered_again < 4294967295:
                held.offered_again += 1
            held.reason = String()
            held.applied = List[Kind]()
        held.step = Step.STAGING
        held.since_unix = unix_now
        held.baked_beats = 0
        held.order_try = 0
        held.queued = Optional[Act]()
        _ = core.ops.land(open^, audit^)
        return MaintainNext.ordering(order_of(ordered))
    except why:
        warn[
            "a host's maintenance turn could not be stored: it is not started at this heartbeat",
            "hostkeeper_coordinator_maintenance.service_maintain",
        ](Field("why", ArgStr(String(why))), Field("node_id", ArgStr(id.as_str())), Field("run", ArgStr(run_id)))
        return MaintainNext.busy()
