# =============================================================================
# heartbeat_decision.mojo -- how a heartbeat is decided: over memory, not at this beat, or in the backend's transaction.
# =============================================================================
#
# The port of `Mode`, `Deciding`, `open_decision`, `take_in_hosts`, `take_in_host` and `end_decision` of
# crates/hostkeeper-coordinator/src/service_decide.rs (docs/design/coordinator-multi-instance.md, sections 5.2 and 5.3). Over a
# store other coordinators share, a heartbeat's decision is the backend's deciding transaction. Under the gate it takes into
# memory each part another coordinator changed, then the fleet's rows: the orders, bakes, tries and quiet time become the
# fleet's, and each host's beat another coordinator heard is noted as this coordinator notes its own. The heartbeat is then
# decided by the code that always decided it; at its end the orders that differ from the rows are written, each conditional on
# the row it read, and the decision commits. What is not decided gives no order: a gate held (the host asks again at its next
# beat), a store lost or a change pending in memory, a decision whose writes or commit failed. A decision that did not land
# puts the stores' memory back as it was before it, so nothing it made is answered or read.
#
# Differences from the Rust:
# - the Rust's order of locks is the fleet's lock (taken by the heartbeat before the host's group is read, so a move of the
#   host never leaves it decided over a group it left), then the desired store's writers' lock, then the operations store's
#   (the order every change takes them in, so two changes never wait on each other), then the gate, the writers' locks held
#   until the decision has committed. The writers' locks before the gate keep a decision that holds the gate from waiting
#   for a writers' lock held by a change that waits for the gate. The Mojo heartbeat keeps the fleet's lock (heartbeat.mojo)
#   but the decision does not take the writers' locks: the Mojo stores name the holder of a change by a number each change
#   makes up (writers.mojo), so a store's change inside the decision would wait for a lock the decision holds. Step H9 runs
#   no threads, so the wait cannot happen yet; komira-ai/hostkeeper#728 ports the order, and blocks the Mojo coordinator
#   from serving until it does;
# - the decision is generic over the backend's transaction, and `begin_decision` takes the opened decision, which a test hands
#   it, where `open_decision` asks the backend: the fake backend always opens `Alone`.
# =============================================================================

from json import JsonValue
from log import ArgStr, Field, debug, warn

from hostkeeper_wire import Heartbeat, HostId, ServiceBeat

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.decision import Decision, HostRow, OpenDecision, Opened, OrderRow, Rows
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.ops_store import Checkpoint
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.agent_service import own_beat
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.heartbeat_fold import Hearing, fold, node_of
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import Seams


struct Deciding[O: OpenDecision](Movable):
    """A heartbeat's decision under way, with what it puts back if it does not land."""

    var decision: Optional[Decision[Self.O]]
    var read: List[OrderRow]
    """The orders it read and took in (a row this build cannot read is never written over)."""
    var sent: SMap[UInt64]
    """The tries no longer outstanding when it took the rows in."""
    var desired: DesiredHeld
    var ops: Checkpoint
    var verdicts: VerdictsHeld

    def __init__(
        out self,
        var decision: Decision[Self.O],
        var read: List[OrderRow],
        var sent: SMap[UInt64],
        var desired: DesiredHeld,
        var ops: Checkpoint,
        var verdicts: VerdictsHeld,
    ):
        self.decision = Optional[Decision[Self.O]](decision^)
        self.read = read^
        self.sent = sent^
        self.desired = desired^
        self.ops = ops^
        self.verdicts = verdicts^


struct Mode[O: OpenDecision](Movable):
    """How a heartbeat is decided."""

    comptime ALONE = 0
    """Over memory: the store is one process's own."""
    comptime SKIP = 1
    """Not at this beat: nothing new is ordered."""
    comptime DECIDING = 2
    """In the decision's transaction."""

    var kind: Int
    var deciding: Optional[Deciding[Self.O]]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.deciding = Optional[Deciding[Self.O]]()

    @staticmethod
    def with_deciding(var deciding: Deciding[Self.O]) -> Self:
        var out = Self(Self.DECIDING)
        out.deciding = Optional[Deciding[Self.O]](deciding^)
        return out^


def open_decision[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, mut state: FleetState, now: Int) -> Mode[B.Deciding]:
    """Opens the heartbeat's decision, at the coordinator's time `now`, with the fleet locked: over a shared store, its
    transaction under the gate, the parts it read afresh taken into memory and the fleet's rows into `state`."""
    try:
        var opened = c.ops.decide()
        return begin_decision(c, seams, state, opened^, now)
    except why:
        debug["a heartbeat is not decided: the store cannot decide now", "hostkeeper_coordinator_fleet.heartbeat_decision"](
            Field("why", ArgStr(String(why)))
        )
        return Mode[B.Deciding](Mode[B.Deciding].SKIP)


def begin_decision[
    B: Backend, S: Seams, O: OpenDecision
](c: Core[B], mut seams: S, mut state: FleetState, var opened: Opened[O], now: Int) -> Mode[O]:
    """The decision `opened`, begun: what it read afresh is in memory and its fleet's rows are in `state`."""
    if opened.kind == Opened[O].ALONE:
        return Mode[O](Mode[O].ALONE)
    if opened.kind == Opened[O].BUSY:
        return Mode[O](Mode[O].SKIP)
    var taken = opened.take_decision()
    if not taken:
        return Mode[O](Mode[O].SKIP)
    var decision = taken.take()
    if c.ops.halt_unwritten():
        # A change stands in memory and not in the rows (its commit failed, and the retry at this heartbeat too): nothing is
        # decided until it lands.
        return Mode[O](Mode[O].SKIP)
    var desired = decision.take_desired()
    if desired:
        c.desired.take_decided(desired.take())
    var ops = decision.take_ops()
    if ops:
        var fresh = ops.take()
        c.ops.take_decided(fresh.state.copy(), fresh.facts.copy())
    var verdicts = decision.take_verdicts()
    if verdicts:
        c.verdicts.take_decided(verdicts.take())
    c.refresh_marks(seams, state)
    var rows = decision.rows()
    var read = state.take_rows(rows, now)
    take_in_hosts(c, seams, state, rows, now)
    return Mode[O].with_deciding(
        Deciding[O](decision^, read^, state.sent_tries(), c.desired.held_copy(), c.ops.checkpoint(), c.verdicts.copy())
    )


def take_in_hosts[B: Backend, S: Seams](c: Core[B], mut seams: S, mut state: FleetState, rows: Rows, now: Int):
    """Notes in `state` the beat of each host of `rows` that another coordinator heard and whose row changed since `state`
    took it in, placed at its time on this coordinator's clock."""
    var ops = c.ops.state()
    for i in range(len(rows.hosts)):
        ref row = rows.hosts[i]
        if state.row_is_new(row.host_id, row.seen_unix, row.sent_unix, row.instance):
            take_in_host(c, seams, state, ops, row, rows.now_unix, now)


def take_in_host[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, mut state: FleetState, ops: OpsState, row: HostRow, now_unix: Int64, now: Int):
    """Notes the beat of `row` in `state`; a row that does not read is left out, and the host's next beat replaces it."""
    var host: HostId
    var beat: Heartbeat
    try:
        host = HostId.parse(row.host_id)
    except:
        _left_out(row)
        return
    var document: JsonValue
    try:
        document = parse_document(String(unsafe_from_utf8=Span(row.beat)))
    except:
        _left_out(row)
        return
    try:
        beat = Heartbeat.from_json(document)
    except:
        _left_out(row)
        return
    var age = Int(now_unix - row.seen_unix) if now_unix > row.seen_unix else 0
    var seen = now - age if now > age else 0
    var basis = seams.basis_of(host, c.services.copy(), c.in_group_mode())
    var own = own_beat(basis.services, beat)
    var legacy = c.legacy_for(beat)
    var node = node_of(row.role, legacy, beat, seen)
    var announced = beat.services.copy().or_else(List[ServiceBeat]())
    var cert = beat.copy()
    fold(state, basis, ops, Hearing(host.copy(), row.role.copy(), legacy^, node.copy(), beat^, announced^, own^), seen)
    state.fleet.note_node(host.copy(), node^)
    state.note_cert(host, cert, TrustedRootSaid(), c.ops.unix_now())


def _left_out(row: HostRow):
    warn["a host's row does not read: left out", "hostkeeper_coordinator_fleet.heartbeat_decision"](
        Field("node_id", ArgStr(row.host_id.copy()))
    )


def end_decision[B: Backend, O: OpenDecision](c: Core[B], state: FleetState, var deciding: Deciding[O], now: Int) -> Bool:
    """Ends `deciding`, the decision of a heartbeat answered from `state` at `now`: writes the orders that differ from the
    rows it read and commits. True when it landed; otherwise the stores' memory is put back as it was before it, and nothing
    it decided is answered."""
    var now_unix = deciding.decision.value().rows().now_unix
    var writes = state.writes_since(deciding.read, deciding.sent, now, now_unix)
    var decision = deciding.decision.take()
    try:
        decision^.finish(writes)
        return True
    except why:
        warn["a heartbeat's decision did not land: it is ordered nothing", "hostkeeper_coordinator_fleet.heartbeat_decision"](
            Field("why", ArgStr(String(why)))
        )
        c.desired.rewind(deciding.desired.copy())
        c.ops.rewind(deciding.ops.copy())
        c.verdicts.take_decided(deciding.verdicts.copy())
        return False
