# =============================================================================
# decide_maintenance.mojo -- which host starts its turn of a maintenance run, and when.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/decide_maintenance.rs (docs/design/maintenance-updates.md, section 5.1) but for the
# readings of a daemon's report (`folded`, `refused`, `baked`), which are decide_maintenance_fold.mojo: maintenance's own rules of
# the rollout gate, decided per heartbeat with the packages', in the same transaction under the gate.
#
# One rule is shared with packages: one thing at a time on a host. A host in its turn (from the order that starts it until it is
# done, deferred, or put back) is given no package order, and a host with a package update running, or a package order outstanding
# (`Fleet.is_busy_besides`), is not started. The other rules are maintenance's own, checked for a host whose turn waits or deferred,
# in a run that has not ended, in this order:
#
# 1. Quiet start and window (`Hold.QUIET`, `Hold.WINDOW`): no host starts while the coordinator is in its quiet start, nor before
#    the run's window opens or once it has ended. A host already started finishes.
# 2. Halt (`Hold.HALTED`): once a host of the run halted or is not back in a group, no further host of that group starts.
# 3. Backoff (`Hold.BACKOFF`): a host that deferred its turn waits its group's `defer_backoff` since, the n-th deferral longer than
#    the one before.
# 4. The host itself (`eligible`): it is live (`NOT_LIVE`), its daemon announces `maintenance-v1` (`NO_FEATURE`), no hold stands on
#    it and it is excluded from no package (`HELD`, `EXCLUDED`), its group is still the one the run took it in (`GROUP_CHANGED`),
#    and it runs no package update and has no package order outstanding (`IN_PACKAGE_UPDATE`); a turn of `probe` also needs the
#    host's last report to list `probe` on demand (`NO_PROBE`).
# 5. Batch (`Hold.BATCH`): at most `batch` hosts of a group hold a place, over every run; a host holds its place in its turn and,
#    once done, until it has sent its group's `bake_beats` healthy heartbeats in a row; a deferred host holds none.
# 6. Order of hosts (`Hold.NOT_NEXT`): first the hosts that wait, by node id, then the deferred ones, the fewest offers first, then
#    by node id.
# 7. Serving count (`Hold.SERVING`): a host is not taken while fewer than `min_serving + 1` hosts of its group are serving; in a run
#    that may take a group's last host the count needed is at most the number of the group's hosts the coordinator has heard.
#
# A host that passes every rule and whose turn holds `macos` is then read against its last kept report (`macos_skip`): when it may
# not be ordered `macos` it is sent no `maintain` (`Verdict.SKIP`). A host that passes every rule is sent a `maintain` with the
# action `RUN`, the order id of its offer and try 1 (`Ordered`); the order's kinds go in the order they are applied, and an order
# with `xcode` carries what the Xcode store and the group's table make of the host's last kept report (`Plan.order`); while the
# store cannot be read a turn that holds `xcode` is neither started (`Hold.XCODE_STORE`) nor sent its `RUN` again; an operator's
# `RETRY` or `PUT_BACK` is still sent, with no Xcode. The order of a turn of `probe` alone in a run that names an archive to check
# carries that archive's entry alone, or none when the store no longer holds it.
#
# A repair run is one host's turn of the one kind `repair`, and the rules ask less of it: of rule 4 only that the host is live,
# announces `maintenance-v1`, its last kept report lists `repair` on demand (`NO_REPAIR`) and it runs no package update; it holds
# no batch place (`places_of`), goes before the host's turns of other runs, and keeps the host from being offered another run's turn
# while it holds it (`CORDONED_FOR_REPAIR`).
#
# Differences from the Rust:
# - The decision's node has no `maintenance` report: the reports are read from `KeptReports`, which each function takes beside the
#   fleet, and `turn` and `turn_group` read only them (the Rust asks the fleet's node for the same report).
# - `View` carries what is the group's or the clock's (the groups by host, the table, `bake_beats`, `defer_backoff`, the clocks, the
#   Xcode store as it was read); the ops state, the fleet and the kept reports are arguments of `decide`, which borrows them: no
#   pointer is held.
# - `Verdict` is one struct with a kind (`FREE`, `IN_TURN`, `WAITS`, `START`, `SKIP`) where the Rust has an enum with data.
# - The clocks are whole seconds (the `now` of `View`, the fleet's), as the decision package's are.
# Not here: the readings of a daemon's report, `folded`, `refused` and `baked` (decide_maintenance_fold.mojo), and the engine that
# stores a verdict (service_maintain.mojo).
# =============================================================================

from hostkeeper_proto.agent_maintenance import LinuxScope as AgentScope
from hostkeeper_proto.agent_maintenance import (
    InstalledXcode,
    MacosPath,
    Maintain,
    MaintainAction,
    MaintenanceKind,
    XcodeEntry,
)

from hostkeeper_wire import Health, HostId, Platform

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Node
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.settings import DeferBackoff

from hostkeeper_coordinator_fleet.bridge import run_is_repair, step_in_turn

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Run, RunHost, Skip, Step
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.policy_maintenance import LinuxScope, Maintenance

from hostkeeper_coordinator_xcode.xcode_store import Archive

from hostkeeper_coordinator_maintenance.maintenance import FEATURE, Kept, KeptReports, lists_probe, lists_repair
from hostkeeper_coordinator_maintenance.maintenance_effective import effective_of
from hostkeeper_coordinator_maintenance.maintenance_mac import macos_skip
from hostkeeper_coordinator_maintenance.maintenance_runs import (
    MAX_OFFERED_AGAIN,
    act_proto,
    bakes,
    ended_at,
    halted_groups,
    holds_for_repair,
    kind_proto,
    next_order_id,
    order_id,
    window_ended,
)
from hostkeeper_coordinator_maintenance.maintenance_xcode import XcodeOrder, check_order, plan


@fieldwise_init
struct Hold(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a host whose turn waits is not started at this heartbeat. Nothing of it is stored: the host is asked again at its next
    heartbeat."""

    var _index: Int

    comptime QUIET = Hold(0)
    """The coordinator is in its quiet start."""
    comptime WINDOW = Hold(1)
    """The run's window has not opened, or has ended."""
    comptime HALTED = Hold(2)
    """A host of the run halted or is not back in the host's group."""
    comptime BACKOFF = Hold(3)
    """The host deferred its turn, and its group's `defer_backoff` since has not passed."""
    comptime NO_FEATURE = Hold(4)
    """The host's daemon does not announce `maintenance-v1`."""
    comptime HELD = Hold(5)
    """A hold stands on the host for a package."""
    comptime EXCLUDED = Hold(6)
    """The host is excluded from a package."""
    comptime GROUP_CHANGED = Hold(7)
    """The host's group is not the one the run took it in."""
    comptime IN_PACKAGE_UPDATE = Hold(8)
    """A package update of the host runs, or a package order of it is outstanding."""
    comptime NOT_LIVE = Hold(9)
    """The coordinator has not heard the host within its liveness bound."""
    comptime BATCH = Hold(10)
    """As many hosts of its group are in their turn as the batch lets."""
    comptime NOT_NEXT = Hold(11)
    """Hosts of its group with a lower node id take the free places."""
    comptime SERVING = Hold(12)
    """Fewer than `min_serving + 1` hosts of its group are serving."""
    comptime XCODE_STORE = Hold(13)
    """The host's turn holds `xcode` and the Xcode store cannot be read."""
    comptime NO_PROBE = Hold(14)
    """The host's turn holds `probe` and its last report does not list `probe` on demand."""
    comptime NO_REPAIR = Hold(15)
    """The host's turn is a repair and its last kept report does not list `repair` on demand."""
    comptime CORDONED_FOR_REPAIR = Hold(16)
    """The host's turn is of another run, and a repair run holds the host."""

    def as_str(self) -> String:
        """The hold as the Rust's `Debug` writes its variant."""
        var names: List[String] = [
            "Quiet",
            "Window",
            "Halted",
            "Backoff",
            "NoFeature",
            "Held",
            "Excluded",
            "GroupChanged",
            "InPackageUpdate",
            "NotLive",
            "Batch",
            "NotNext",
            "Serving",
            "XcodeStore",
            "NoProbe",
            "NoRepair",
            "CordonedForRepair",
        ]
        return names[self._index].copy()

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Skipping(Copyable, Movable):
    """The `macos` of a host's turn left out at a heartbeat, and why."""

    var run_id: String
    """The run's id."""
    var host_group: String
    """The group the run took the host in; empty: none."""
    var why: Skip
    """Why."""

    def __init__(out self, var run_id: String, var host_group: String, why: Skip):
        self.run_id = run_id^
        self.host_group = host_group^
        self.why = why


struct Ordered(Copyable, Movable):
    """A `maintain` decided for a host, with where its turn is held."""

    var run_id: String
    """The run's id."""
    var host_group: String
    """The group the run took the host in; empty: none."""
    var order_id: String
    """The order's id (`order_id`)."""
    var order_try: UInt64
    """The try: 1 for the `RUN` that starts a turn, and for the `RUN` sent again; the try an operator's act was queued under for a
    halted turn's `RETRY` or `PUT_BACK`."""
    var maintain: Maintain
    """The arguments."""

    def __init__(
        out self,
        var run_id: String,
        var host_group: String,
        var order_id: String,
        order_try: UInt64,
        var maintain: Maintain,
    ):
        self.run_id = run_id^
        self.host_group = host_group^
        self.order_id = order_id^
        self.order_try = order_try
        self.maintain = maintain^


struct Verdict(Copyable, Movable):
    """What the rules make of one host at one heartbeat."""

    comptime FREE = 0
    """No run holds a turn of the host that is open: packages are decided as ever."""
    comptime IN_TURN = 1
    """The host is in its turn: it is given no package order, and `resend`, when its daemon has not reported the order, is sent
    again."""
    comptime WAITS = 2
    """The host waits in a run, held back by `hold`; packages are decided as ever."""
    comptime START = 3
    """Start the host's turn: send it `ordered` and store its step as staging."""
    comptime SKIP = 4
    """The host's turn holds `macos`, which its report says it may not be ordered: send it no `maintain`, and store `skipping` on
    its turn; packages are decided as ever."""

    var kind: Int
    """Which of the above."""
    var resend: Optional[Ordered]
    """For `IN_TURN`: the order to send again; none when its daemon has reported it."""
    var hold: Hold
    """For `WAITS`: the rule that holds the host back."""
    var ordered: Optional[Ordered]
    """For `START`: the order."""
    var skipping: Optional[Skipping]
    """For `SKIP`: what is left out, and why."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.resend = Optional[Ordered]()
        self.hold = Hold.QUIET
        self.ordered = Optional[Ordered]()
        self.skipping = Optional[Skipping]()

    @staticmethod
    def free() -> Self:
        """No turn of the host is open."""
        return Self(Self.FREE)

    @staticmethod
    def in_turn(var resend: Optional[Ordered]) -> Self:
        """The host is in its turn; `resend` is the order it has not reported, if any."""
        var out = Self(Self.IN_TURN)
        out.resend = resend^
        return out^

    @staticmethod
    def waits(hold: Hold) -> Self:
        """The host waits, held back by `hold`."""
        var out = Self(Self.WAITS)
        out.hold = hold
        return out^

    @staticmethod
    def start(var ordered: Ordered) -> Self:
        """Start the host's turn with `ordered`."""
        var out = Self(Self.START)
        out.ordered = Optional[Ordered](ordered^)
        return out^

    @staticmethod
    def skip(var skipping: Skipping) -> Self:
        """Leave the `macos` of the host's turn out, and say why."""
        var out = Self(Self.SKIP)
        out.skipping = Optional[Skipping](skipping^)
        return out^


struct View(Copyable, Movable):
    """What the rules read of the group and the clocks; the ops state, the fleet and the kept reports are read beside it."""

    var groups: SMap[String]
    """The group of each enrolled host now, by node id (a host not named is in none)."""
    var policy: Maintenance
    """The maintenance table of the group the host's turn is in (`turn_group`): the group's, or every default for a host in none."""
    var bake_beats: UInt32
    """That group's `bake_beats`: the healthy heartbeats a done host holds its batch place for (0 for a host in none)."""
    var defer_backoff: DeferBackoff
    """That group's `defer_backoff`: how long a deferred host waits before it is offered again."""
    var unix_now: UInt64
    """The ops store's clock, in unix seconds: what the runs' windows are read against."""
    var now: Int
    """The coordinator's clock, in seconds: what the fleet's liveness and orders are read against."""
    var xcode_store: Optional[List[Archive]]
    """What the Xcode store holds, in any order (empty without a store); none when it cannot be read."""

    def __init__(
        out self,
        var groups: SMap[String],
        var policy: Maintenance,
        bake_beats: UInt32,
        var defer_backoff: DeferBackoff,
        unix_now: UInt64,
        now: Int,
        var xcode_store: Optional[List[Archive]],
    ):
        self.groups = groups^
        self.policy = policy^
        self.bake_beats = bake_beats
        self.defer_backoff = defer_backoff^
        self.unix_now = unix_now
        self.now = now
        self.xcode_store = xcode_store^

    def group_of(self, id: String) -> String:
        """The group of the host `id` now; empty: none."""
        var found = self.groups.get(id)
        if found:
            return found.take()
        return String()


# =============================================================================
# Where a host stands in the runs.
# =============================================================================


struct Turn(Copyable, Movable):
    """`turn`'s answer: indices into the ops state's runs and the run's hosts."""

    comptime NONE = 0
    """In no open turn."""
    comptime IN = 1
    """In its turn; `unreported` while its order was sent and its daemon has not named it, or while the turn is halted with an
    operator's act queued, which is sent at each heartbeat until the daemon reports the turn at another step."""
    comptime WAITING = 2
    """Waiting, or deferred, in a run that has not ended."""

    var kind: Int
    var run: Int
    var host: Int
    var unreported: Bool

    def __init__(out self, kind: Int, run: Int = 0, host: Int = 0, unreported: Bool = False):
        self.kind = kind
        self.run = run
        self.host = host
        self.unreported = unreported


def _position(run: Run, id: String) -> Int:
    """The index of the first host of `run` that is `id`; -1 for none."""
    for h in range(len(run.hosts)):
        if run.hosts[h].host_id == id:
            return h
    return -1


def offered(host: RunHost) -> Bool:
    """Whether `host` has not started and may be offered its turn: it waits, or it deferred and has not been offered again
    `MAX_OFFERED_AGAIN` times."""
    if host.step == Step.WAITING:
        return True
    if host.step == Step.DEFERRED:
        return host.offered_again < MAX_OFFERED_AGAIN
    return False


def _reported_run(kept: Optional[Kept], run: Run, host: RunHost) -> Bool:
    """Whether the host's last kept report carries a run record of `run` taken by the order of `host`'s turn."""
    if not kept or not kept.value().report.run:
        return False
    var said = kept.value().report.run.value().copy()
    return said.run_id == run.id and said.order_id == order_id(host, run.id)


def _waiting(runs: List[Run], id: String, unix_now: UInt64, repair: Bool) -> Optional[Turn]:
    for r in range(len(runs)):
        if run_is_repair(runs[r]) != repair or ended_at(runs[r], unix_now):
            continue
        for h in range(len(runs[r].hosts)):
            if runs[r].hosts[h].host_id == id and offered(runs[r].hosts[h]):
                return Optional[Turn](Turn(Turn.WAITING, r, h))
    return Optional[Turn]()


def turn(runs: List[Run], kept: KeptReports, id: HostId, unix_now: UInt64) -> Turn:
    """Where the host `id` stands in `runs`, without reading its group: in its turn (and whether its order is to be sent again),
    waiting in a run whose window may be open, or in none."""
    var who = id.as_str()
    for r in range(len(runs)):
        var h = _position(runs[r], who)
        if h >= 0 and step_in_turn(runs[r].hosts[h].step):
            var unreported = False
            if runs[r].hosts[h].step == Step.STAGING:
                unreported = not _reported_run(kept.get(id), runs[r], runs[r].hosts[h])
            elif runs[r].hosts[h].step == Step.HALTED:
                unreported = Bool(runs[r].hosts[h].queued)
            return Turn(Turn.IN, r, h, unreported)
    # A repair run's turn goes before the host's turns of other runs.
    var repair = _waiting(runs, who, unix_now, True)
    if repair:
        return repair.take()
    var other = _waiting(runs, who, unix_now, False)
    if other:
        return other.take()
    return Turn(Turn.NONE)


struct TurnGroup(Copyable, Movable):
    """The group of a host's open turn, and whether that turn waits."""

    var group: String
    """The group the turn was taken in; empty: none."""
    var waits: Bool
    """Whether the turn waits (or deferred), where false it is in its turn."""

    def __init__(out self, var group: String, waits: Bool):
        self.group = group^
        self.waits = waits


def turn_group(state: OpsState, kept: KeptReports, id: HostId, unix_now: UInt64) -> Optional[TurnGroup]:
    """The group the host `id`'s open turn was taken in (`turn`), and whether that turn waits (or deferred); none when it has
    none: what the caller reads the group's table for before it asks `decide`."""
    var runs = state.maintenance_runs.copy()
    var found = turn(runs, kept, id, unix_now)
    if found.kind == Turn.NONE:
        return Optional[TurnGroup]()
    return Optional[TurnGroup](TurnGroup(runs[found.run].hosts[found.host].host_group.copy(), found.kind == Turn.WAITING))


# =============================================================================
# The verdict.
# =============================================================================


def decide(view: View, state: OpsState, fleet: Fleet, kept: KeptReports, id: HostId) -> Verdict:
    """What the rules make of the host `id` at this heartbeat."""
    var runs = state.maintenance_runs.copy()
    var found = turn(runs, kept, id, view.unix_now)
    if found.kind == Turn.NONE:
        return Verdict.free()
    ref run = runs[found.run]
    ref host = run.hosts[found.host]
    if found.kind == Turn.IN:
        var resend = Optional[Ordered]()
        if found.unreported:
            resend = ordered(view, fleet, kept, run, host, order_id(host, run.id))
        return Verdict.in_turn(resend^)
    var hold = _start(view, state, fleet, kept, run, host)
    if hold:
        return Verdict.waits(hold.value())
    var why = _macos_skip(kept, id, host)
    if why:
        return Verdict.skip(Skipping(run.id.copy(), host.host_group.copy(), why.value()))
    var sent = ordered(view, fleet, kept, run, host, next_order_id(host, run.id))
    if sent:
        return Verdict.start(sent.take())
    return Verdict.waits(Hold.XCODE_STORE)


def _backed_off(view: View, host: RunHost) -> Bool:
    """Whether `host`, when it deferred, has waited its group's `defer_backoff` since: the n-th deferral of its turn waits
    `initial_secs * factor^(n-1)`, capped at `max_secs`. A host that waits has nothing to wait for."""
    if host.step != Step.DEFERRED:
        return True
    var episodes = Int(host.offered_again) + 1
    var wait = view.defer_backoff.wait(episodes, 0)
    return view.unix_now >= host.since_unix + UInt64(wait)


def _macos_skip(kept: KeptReports, id: HostId, host: RunHost) -> Optional[Skip]:
    """Why the host `id`, whose turn is `host`, may not be ordered the `macos` its turn holds, by its last kept report; none when
    its turn holds no `macos`, or it may."""
    var has_macos = False
    for i in range(len(host.kinds)):
        if host.kinds[i] == Kind.MACOS:
            has_macos = True
    if not has_macos:
        return Optional[Skip]()
    return macos_skip(kept.get(id))


def repairs(host: RunHost) -> Bool:
    """Whether `host`'s turn is a repair's: of the one kind `repair`."""
    return len(host.kinds) == 1 and host.kinds[0] == Kind.REPAIR


def package_skip(state: OpsState, id: String, role: String) -> Optional[Skip]:
    """Why the host `id`, whose holds of a role are read for `role`, is left out of a maintenance run by the packages of `state`:
    a hold that covers it, then an exclusion from any package."""
    for i in range(len(state.holds)):
        if state.holds[i].scope.covers(id, role):
            return Optional[Skip](Skip.HELD)
    for i in range(len(state.excluded)):
        if state.excluded[i].node_id == id:
            return Optional[Skip](Skip.EXCLUDED)
    return Optional[Skip]()


def _eligible(
    view: View, state: OpsState, fleet: Fleet, kept: KeptReports, host: RunHost
) -> Optional[Hold]:
    """Whether the waiting `host` may be started at all now, by what it is and does, whatever its group's other hosts do: the
    first rule 4 it fails, if any."""
    var id: HostId
    try:
        id = HostId.parse(host.host_id)
    except _:
        return Optional[Hold](Hold.NOT_LIVE)
    var found = fleet.node(id)
    if not found or not found.value().is_live(view.now):
        return Optional[Hold](Hold.NOT_LIVE)
    var node = found.take()
    if not node.has_feature(String(FEATURE)):
        return Optional[Hold](Hold.NO_FEATURE)
    var report = kept.get(id)
    var probe = False
    var repair = False
    if report:
        probe = lists_probe(report.value().report)
        repair = lists_repair(report.value().report)
    var wants_probe = False
    for i in range(len(host.kinds)):
        if host.kinds[i] == Kind.PROBE:
            wants_probe = True
    if wants_probe and not probe:
        return Optional[Hold](Hold.NO_PROBE)
    var busy = fleet.is_busy_besides("", id, view.now)
    if repairs(host):
        if not repair:
            return Optional[Hold](Hold.NO_REPAIR)
        if busy:
            return Optional[Hold](Hold.IN_PACKAGE_UPDATE)
        return Optional[Hold]()
    for r in range(len(state.maintenance_runs)):
        if holds_for_repair(state.maintenance_runs[r], host.host_id):
            return Optional[Hold](Hold.CORDONED_FOR_REPAIR)
    var group = view.group_of(host.host_id)
    var role = node.role.copy()
    if group.byte_length() > 0:
        role = group.copy()
    var skip = package_skip(state, host.host_id, role)
    if skip:
        if skip.value() == Skip.HELD:
            return Optional[Hold](Hold.HELD)
        return Optional[Hold](Hold.EXCLUDED)
    if group != host.host_group:
        return Optional[Hold](Hold.GROUP_CHANGED)
    # No service is named the empty string, so every service of the host counts.
    if busy:
        return Optional[Hold](Hold.IN_PACKAGE_UPDATE)
    return Optional[Hold]()


def places_of(runs: List[Run], group: String, bake_beats: UInt32) -> Int:
    """How many batch places of `group` are held, over every run of `runs` but repair runs: one by each host in its turn, or done
    and still baking for the group's `bake_beats`, however many runs hold it so. A host cordoned for repair holds none."""
    var holders = List[String]()
    for r in range(len(runs)):
        if run_is_repair(runs[r]):
            continue
        for h in range(len(runs[r].hosts)):
            ref host = runs[r].hosts[h]
            if host.host_group != group:
                continue
            if not (step_in_turn(host.step) or bakes(host, bake_beats)):
                continue
            var at = 0
            while at < len(holders) and holders[at] < host.host_id:
                at += 1
            if at < len(holders) and holders[at] == host.host_id:
                continue
            holders.insert(at, host.host_id.copy())
    return len(holders)


def _hears(view: View, group: String, id: String) -> Bool:
    return view.group_of(id) == group


def _of_group(view: View, fleet: Fleet, group: String) -> Int:
    """How many hosts of `group` the coordinator has heard, live or not."""
    var count = 0
    var nodes = fleet.nodes()
    for n in range(len(nodes)):
        if _hears(view, group, nodes[n].id.as_str()):
            count += 1
    return count


def _serving(view: View, state: OpsState, fleet: Fleet, group: String) -> Int:
    """How many hosts of `group` are serving: heard within the liveness bound, no service of theirs reporting unhealthy, and in
    no turn of any run."""
    var count = 0
    var nodes = fleet.nodes()
    for n in range(len(nodes)):
        var who = nodes[n].id.as_str()
        if not _hears(view, group, who):
            continue
        ref node = nodes[n].node
        if not node.is_live(view.now):
            continue
        var healthy = True
        for s in range(len(node.announced)):
            if node.announced.value_at(s) == Health.UNHEALTHY:
                healthy = False
        if not healthy:
            continue
        var in_turn = False
        for r in range(len(state.maintenance_runs)):
            for h in range(len(state.maintenance_runs[r].hosts)):
                ref other = state.maintenance_runs[r].hosts[h]
                if other.host_id == who and step_in_turn(other.step):
                    in_turn = True
        if not in_turn:
            count += 1
    return count


def _start(
    view: View, state: OpsState, fleet: Fleet, kept: KeptReports, run: Run, host: RunHost
) -> Optional[Hold]:
    """Whether `host`, which waits in `run`, starts now (none), or the first rule that holds it back."""
    if fleet.is_quiet(view.now):
        return Optional[Hold](Hold.QUIET)
    if view.unix_now < run.window_start_unix or window_ended(run, view.unix_now):
        return Optional[Hold](Hold.WINDOW)
    var group = host.host_group.copy()
    var halted = halted_groups(run)
    for i in range(len(halted)):
        if halted[i] == group:
            return Optional[Hold](Hold.HALTED)
    if not _backed_off(view, host):
        return Optional[Hold](Hold.BACKOFF)
    var held = _eligible(view, state, fleet, kept, host)
    if held:
        return held^
    if repairs(host):
        return Optional[Hold]()
    var batch = Int(view.policy.batch)
    if run.batch:
        batch = Int(run.batch.value())
    var taken = places_of(state.maintenance_runs, group, view.bake_beats)
    var free = batch - taken
    if free <= 0:
        return Optional[Hold](Hold.BATCH)
    # The hosts that wait go first, by node id; then the deferred ones, the fewest offers first.
    var next = List[Int]()
    for i in range(len(run.hosts)):
        ref other = run.hosts[i]
        if not offered(other) or other.host_group != group:
            continue
        if not _backed_off(view, other):
            continue
        if Bool(_eligible(view, state, fleet, kept, other)):
            continue
        var at = len(next)
        while at > 0 and _goes_before(other, run.hosts[next[at - 1]]):
            at -= 1
        next.insert(at, i)
    var chosen = False
    for i in range(min(free, len(next))):
        if run.hosts[next[i]].host_id == host.host_id:
            chosen = True
    if not chosen:
        return Optional[Hold](Hold.NOT_NEXT)
    var needed = Int(view.policy.min_serving) + 1
    if run.take_last_host:
        needed = min(needed, _of_group(view, fleet, group))
    if _serving(view, state, fleet, group) < needed:
        return Optional[Hold](Hold.SERVING)
    return Optional[Hold]()


def _goes_before(a: RunHost, b: RunHost) -> Bool:
    """Whether `a` is offered before `b`: the hosts that wait before the deferred ones, the fewest offers first, then by node id."""
    var a_deferred = a.step == Step.DEFERRED
    var b_deferred = b.step == Step.DEFERRED
    if a_deferred != b_deferred:
        return b_deferred
    if a.offered_again != b.offered_again:
        return a.offered_again < b.offered_again
    return a.host_id < b.host_id


def ordered(
    view: View, fleet: Fleet, kept: KeptReports, run: Run, host: RunHost, order_id: String
) -> Optional[Ordered]:
    """The `maintain` of `host`'s turn in `run` under the order id `order_id`: its kinds in the order they are applied, the Linux
    scope, `macos_major` and `return_secs` of its group's table (`View.policy`) for the host's platform, the run's drain deadline,
    else the group's, and, for `xcode` on a Mac, what the Xcode store and the table make of its last kept report, and, for a turn of
    `probe` alone in a run that names an archive to check (`Run.xcode_sha256`), that archive's entry alone, with nothing to remove
    and no default (no archive when the store no longer holds it: a plain probe). Its action is `RUN` under try 1, except for a
    halted turn with an operator's act queued: that act under the try it was queued under (`RunHost.order_try`). None for a `RUN`
    of a turn that holds `xcode`, or a probe of an archive, while the store cannot be read; an operator's act is sent then with no
    Xcode, so that a store fault never keeps a halted Mac from being put back."""
    var node = Optional[Node]()
    var found_id = Optional[HostId]()
    try:
        found_id = Optional[HostId](HostId.parse(host.host_id))
    except _:
        pass
    if found_id:
        node = fleet.node(found_id.value())
    var platform = Platform.LINUX_X86_64
    if node:
        platform = node.value().platform
    var action = MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN)
    var order_try: UInt64 = 1
    if host.step == Step.HALTED and host.queued:
        action = act_proto(host.queued.value())
        order_try = host.order_try
    var is_run = action.value == MaintainAction.MAINTAIN_ACTION_RUN
    var has_xcode = False
    for i in range(len(host.kinds)):
        if host.kinds[i] == Kind.XCODE:
            has_xcode = True
    var xcode = Optional[XcodeOrder]()
    if has_xcode:
        var archives = List[Archive]()
        if view.xcode_store:
            archives = view.xcode_store.value().copy()
        elif is_run:
            return Optional[Ordered]()
        var installed = List[InstalledXcode]()
        if found_id:
            var report = kept.get(found_id.value())
            if report:
                installed = report.value().report.xcodes.copy()
        if platform == Platform.DARWIN_ARM64:
            var made = plan(view.policy, archives, installed).order()
            if made:
                xcode = Optional[XcodeOrder](made.take())
    elif len(host.kinds) == 1 and host.kinds[0] == Kind.PROBE and run.xcode_sha256.byte_length() > 0:
        var archives = List[Archive]()
        if view.xcode_store:
            archives = view.xcode_store.value().copy()
        elif is_run:
            return Optional[Ordered]()
        for i in range(len(archives)):
            if archives[i].sha256 == run.xcode_sha256:
                xcode = Optional[XcodeOrder](check_order(archives[i]))
                break
    var effective = effective_of(view.policy, platform)
    var drain = effective.drain_deadline_secs.copy()
    if run.drain_deadline_secs:
        if run.drain_deadline_secs.value() == 0:
            drain = Optional[UInt64]()
        else:
            drain = run.drain_deadline_secs.copy()
    var applied = List[Int]()
    for i in range(len(host.kinds)):
        var value = kind_proto(host.kinds[i]).value
        var at = len(applied)
        while at > 0 and value < applied[at - 1]:
            at -= 1
        applied.insert(at, value)
    var kinds = List[MaintenanceKind]()
    for i in range(len(applied)):
        kinds.append(MaintenanceKind(applied[i]))
    var scope = AgentScope(AgentScope.LINUX_SCOPE_SECURITY)
    if effective.linux_scope == LinuxScope.ALL:
        scope = AgentScope(AgentScope.LINUX_SCOPE_ALL)
    var entries = List[XcodeEntry]()
    var remove = List[String]()
    var default = String()
    if xcode:
        var made = xcode.take()
        entries = made.entries.copy()
        remove = made.remove.copy()
        if made.default:
            default = made.default.value().copy()
    return Optional[Ordered](
        Ordered(
            run.id.copy(),
            host.host_group.copy(),
            order_id.copy(),
            order_try,
            Maintain(
                run.id.copy(),
                action^,
                kinds^,
                scope^,
                drain^,
                MacosPath(MacosPath.MACOS_PATH_INSTALL),
                entries^,
                remove^,
                default^,
                effective.return_secs,
                effective.macos_major,
            ),
        )
    )
