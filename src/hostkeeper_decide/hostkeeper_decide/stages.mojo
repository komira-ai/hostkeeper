# =============================================================================
# stages.mojo -- the plan of a service for its desired version, over the fleet at a moment.
# =============================================================================
#
# The port of `View` and the functions around it of crates/hostkeeper-coordinator/src/stages.rs. A `View` is the
# stages over the eligible hosts there are, how far the plan has entered, every eligible host in the order the stages
# take them, the pause and the hosts recorded done. An eligible host is live, assigned the service, neither excluded nor
# held, not ordered by a standing force, with no failure of the desired version an operator acknowledged, and could be
# ordered the desired version. A host has started when it is updating, under an order, at the desired version, or
# failed an update or install to it; the started hosts count against the current stage, whose free places go to the
# eligible hosts that have not started. A stage is done when as many hosts are up at the desired version and have baked
# as it holds and no failed host holds it (`failed_hosts.mojo`).
#
# `View.of` reads the plan at the position kept, `View.effective` having entered every stage it may enter by itself
# (`reach`), `View`'s `at` at a position it is given; `current` is `View.effective` at the position the fleet's marks keep
# (the Rust `plan_memo::current` without its cache, here because the modules above need it). `below_min_up`, `no_slot`
# and `slots_full` are private to `stages.rs`; they are public here because `gate` (`stage_gate.mojo`), which needs the
# live rollouts of the other services, sits above this module. The `gate` and `uninstall_gate` are `stage_gate.mojo`'s;
# `is_live` is `live.mojo`'s; `Plan`, `Advance` and `first_entered` are `plan.mojo`'s; `HostState`, `Member` and `Wait`
# are `stage_types.mojo`'s.
# =============================================================================

from hostkeeper_wire import Health, HostId, Outcome, Version

from hostkeeper_decide.consider import heard
from hostkeeper_decide.consts import HEARTBEAT_V2, INSTALL_FEATURE, sat_sub
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.failed_hosts import (
    at_ceiling,
    ceiling,
    continues,
    failed_count,
    failed_holds,
    in_canary,
    retrying,
)
from hostkeeper_decide.fleet import Fleet, id_of
from hostkeeper_decide.host import Host, refused_as_update
from hostkeeper_decide.ordered import SSet
from hostkeeper_decide.picks import picked, unpicked
from hostkeeper_decide.plan import Advance, PlanStage, first_entered
from hostkeeper_decide.rollouts import Pause, Rollout
from hostkeeper_decide.services import ServiceDef
from hostkeeper_decide.stage_types import HostState, Member, Wait


struct View(Copyable, Movable):
    """The plan of a service for its desired version, over the fleet at a moment."""

    var version: Version
    """The desired version."""
    var stages: List[PlanStage]
    """The stages over the eligible hosts there are, collapsed."""
    var entered: Int
    """How far the plan has entered: one past the first stage of the rollout file of the last stage it entered. A stage
    of the rollout file folded into that one is entered with it only while it adds no host: one that comes apart from
    it as hosts join is entered on its own, by an operator when it is manual."""
    var current: Int
    """How many of `stages` it has entered: it is in stage `current` of `len(stages)`, from 1; 0 before a manual first
    stage is entered."""
    var members: List[Member]
    """Every eligible host, in the order the stages take them."""
    var paused: Optional[Pause]
    """The pause, if an operator paused the plan."""
    var done: SSet
    """The hosts recorded done for the desired version, by node id."""
    var ceiling: Optional[Int]
    """How many failed hosts stop the plan when it goes on past them; none when one holds its stage."""
    var retrying: Int
    """How many of the failed hosts failed for a reason they can clear by itself, which the coordinator retries: they
    count for no ceiling."""

    def __init__(
        out self,
        var version: Version,
        var stages: List[PlanStage],
        entered: Int,
        current: Int,
        var members: List[Member],
        var paused: Optional[Pause],
        var done: SSet,
        var ceiling: Optional[Int],
        retrying: Int,
    ):
        self.version = version^
        self.stages = stages^
        self.entered = entered
        self.current = current
        self.members = members^
        self.paused = paused^
        self.done = done^
        self.ceiling = ceiling^
        self.retrying = retrying

    @staticmethod
    def of(def_: ServiceDef, want: Desired, kept: Optional[Rollout], fleet: Fleet, now: Int) -> Self:
        """The plan of `def_` for `want` at `now`, at the position `kept` (the ops store's, which counts only when it is
        for `want`'s version)."""
        var entered = first_entered(def_.plan)
        var done = SSet()
        if kept:
            entered = kept.value().entered_for(def_.plan, want.version)
            if kept.value().version and kept.value().version.value() == want.version:
                done = kept.value().done.copy()
        var view = Self.at(def_, want, entered, done^, fleet, now)
        if kept:
            view.paused = kept.value().paused.copy()
        return view^

    @staticmethod
    def effective(def_: ServiceDef, want: Desired, kept: Optional[Rollout], fleet: Fleet, now: Int) -> Self:
        """The plan of `def_` for `want` at `now` from the position `kept`, having entered every stage it may enter by
        itself (`reach`): where the decision and the status read it. It enters none while the plan is paused, a halt
        holds every host of the service at its version or its version is marked bad, or the coordinator is quiet."""
        var view = Self.of(def_, want, kept, fleet, now)
        if view.paused or fleet.is_stopped_in(def_, want.version) or fleet.is_quiet(now):
            return view^
        var reached = reach(def_, want, view.copy(), False, fleet, now)
        if reached:
            return reached.take()
        return view^

    @staticmethod
    def at(def_: ServiceDef, want: Desired, entered: Int, var done: SSet, fleet: Fleet, now: Int) -> Self:
        """The plan of `def_` for `want` at `now`, having entered `entered` stages of the rollout file with the hosts
        `done` recorded done."""
        var members = List[Member]()
        var found = _eligible(def_, want, fleet, now)
        for i in range(len(found)):
            ref id = found[i].id
            ref host = found[i].host
            var state = _state_of(def_, want, done, fleet, id, host, now)
            # A host admitted to its move at this version holds a place of the plan before it is ordered.
            if state == HostState.WAITING:
                var admitted = fleet.admitted_at(def_, id)
                if admitted and admitted.value() == want.version:
                    state = HostState.UPDATING
            # A host in its turn of a maintenance run keeps a failure, and a place it took at the desired version as
            # done (its drain holds no stage open); else it is no member until its turn ends.
            if fleet.in_maintenance(id) and state != HostState.FAILED:
                var at_version = (
                    Bool(host) and host.value().beat.health != Health.ABSENT and host.value().beat.version == want.version
                )
                if not at_version:
                    continue
                state = HostState.DONE
            var deferring = state == HostState.WAITING and _is_deferring(def_, want, fleet, id, now)
            # The hosts that started fill the stages first, the done ones first; then the hosts left to order, in
            # node-id order, the deferring ones last.
            var member = Member(id.copy(), fleet.role_in(def_.name, id), state, 0, deferring)
            var low = 0
            var high = len(members)
            while low < high:
                var mid = (low + high) // 2
                if _sorts_before(members[mid], member):
                    low = mid + 1
                else:
                    high = mid
            members.insert(low, member^)
        var stages = def_.plan.stages(len(members))
        var stage = 0
        for i in range(len(members)):
            while stage < len(stages) and stages[stage].hosts <= i:
                stage += 1
            members[i].stage = stage + 1
        var current = 0
        for i in range(len(stages)):
            if stages[i].first < entered:
                current += 1
        var limit = ceiling(def_, len(members))
        var clearing = retrying(def_, fleet, members)
        return Self(
            want.version.copy(),
            stages^,
            entered,
            current,
            members^,
            Optional[Pause](),
            done^,
            limit^,
            clearing,
        )

    def size(self) -> Int:
        """How many hosts the current stage holds: none before the first is entered."""
        if self.current >= 1 and self.current - 1 < len(self.stages):
            return self.stages[self.current - 1].hosts
        return 0

    def started_count(self) -> Int:
        """How many members have started: every one that is not waiting."""
        var count = 0
        for i in range(len(self.members)):
            if self.members[i].state != HostState.WAITING:
                count += 1
        return count

    def free(self) -> Int:
        """How many places of the current stage no host has taken: an eligible host that has not started takes one when
        it is ordered, the first to ask first."""
        return sat_sub(self.size(), self.started_count())

    def failed(self) -> Int:
        """How many of the plan's hosts failed the desired version."""
        return failed_count(self.members)

    def in_canary(self) -> Bool:
        """Whether the current stage is the canary."""
        return in_canary(self.current, self.stages)

    def at_ceiling(self) -> Bool:
        """Whether the plan goes on past its failed hosts and as many have failed as its ceiling, those the
        coordinator retries left out: no host is ordered that was not."""
        return at_ceiling(self.ceiling, self.failed(), self.retrying)

    def failed_holds(self) -> Bool:
        """Whether the plan's failed hosts hold it, as an operator must resolve them."""
        return failed_holds(self.ceiling, self.failed(), self.retrying, self.in_canary())

    def stage_done(self) -> Bool:
        """Whether the current stage is done: it is entered, no failed host holds it, and as many hosts are done, or
        failed, as it holds. The hosts are in the order the stages take them, the done ones first, so these are the
        stage's own: a host the next stage already ordered does not undo it."""
        if self.current == 0 or self.failed_holds():
            return False
        var count = 0
        for i in range(len(self.members)):
            if self.members[i].state == HostState.DONE or self.members[i].state == HostState.FAILED:
                count += 1
        return count >= self.size()

    def next(self) -> Optional[PlanStage]:
        """The stage after the current one, if there is one."""
        if self.current < len(self.stages):
            return Optional[PlanStage](self.stages[self.current].copy())
        return Optional[PlanStage]()

    def finished(self) -> Bool:
        """Whether every eligible host is done, and there is one: there is nothing left to roll. A plan with no
        eligible host (every host down, say) has rolled nothing."""
        if len(self.members) == 0:
            return False
        for i in range(len(self.members)):
            if self.members[i].state != HostState.DONE:
                return False
        return True

    def under_way(self) -> Bool:
        """Whether the plan has started a host and has one left to order: the rollout is under way. A host that is
        deferring is not counted as left."""
        if self.started_count() == 0:
            return False
        for i in range(len(self.members)):
            if self.members[i].state == HostState.WAITING and not self.members[i].deferring:
                return True
        return False

    def wait(self, def_: ServiceDef, want: Desired, fleet: Fleet, now: Int) -> Optional[Wait]:
        """Why the plan orders no new host, from what it holds alone (the caller adds a halt, the quiet start and the
        other services' rollouts): none when it has a free place to order, or nothing is left to roll."""
        if self.finished():
            return Optional[Wait]()
        if self.paused:
            return Optional[Wait](Wait.PAUSED)
        if len(self.members) == 0:
            return Optional[Wait]()
        if self.current == 0:
            return Optional[Wait](Wait.MANUAL_ADVANCE)
        if self.stage_done():
            if self.next():
                return Optional[Wait](Wait.MANUAL_ADVANCE)
            return Optional[Wait]()
        if self.failed_holds():
            return Optional[Wait](Wait.FAILED_HOST)
        var next = -1
        for i in range(len(self.members)):
            if self.members[i].state == HostState.WAITING and not self.members[i].deferring:
                next = i
                break
        if next >= 0 and self.free() > 0:
            if below_min_up(def_, want, fleet, self.members[next].id, now):
                return Optional[Wait](Wait.BELOW_MIN_UP)
            return Optional[Wait]()
        for i in range(len(self.members)):
            if self.members[i].state == HostState.UPDATING:
                return Optional[Wait](Wait.UPDATING)
        if self.started_count() < self.size():
            return Optional[Wait](Wait.DEFERRING)
        return Optional[Wait](Wait.BAKING)


struct Eligible(Copyable, Movable):
    """An eligible host of a plan and what the service heard of it: one item of `eligible`."""

    var id: HostId
    """The host."""
    var host: Optional[Host]
    """What the service heard of it, none for a host it has no word of."""

    def __init__(out self, var id: HostId, var host: Optional[Host]):
        self.id = id^
        self.host = host^


def current(def_: ServiceDef, want: Desired, fleet: Fleet, now: Int) -> View:
    """The plan of `def_` at its desired version `want` as the decision reads it (`View.effective`, at the position the
    fleet's marks keep for `def_`). No plan is kept between calls."""
    return View.effective(def_, want, fleet.rollout_in(def_), fleet, now)


def _sorts_before(a: Member, b: Member) -> Bool:
    """Whether `a` is taken before `b`: by state, the hosts not deferring before those that are, then by node id."""
    if a.state != b.state:
        return a.state < b.state
    if a.deferring != b.deferring:
        return not a.deferring
    return a.id < b.id


def _eligible(def_: ServiceDef, want: Desired, fleet: Fleet, now: Int) -> List[Eligible]:
    """The eligible hosts of `def_` at `now`, by node id, each with what the service heard of it."""
    var service = def_.name
    var ids = SSet()
    var node_ids = fleet.node_ids()
    for i in range(len(node_ids)):
        _ = ids.add(node_ids[i].as_str())
    var counted = fleet.hosts_of(service)
    for i in range(len(counted)):
        _ = ids.add(counted[i].id.as_str())
    var out = List[Eligible]()
    for i in range(len(ids)):
        var id = id_of(ids.key_at(i))
        # What the fleet kept of a service the host's last heartbeat no longer lists is no word of it, as the decision
        # reads it.
        var host = heard(fleet, service, id)
        var live = False
        if host:
            live = host.value().is_live(now)
        else:
            var node = fleet.node(id)
            live = Bool(node) and node.value().is_live(now)
        var installed = Bool(host) and host.value().beat.health != Health.ABSENT
        var installable = (
            (Bool(host) or fleet.announced(id, String(HEARTBEAT_V2)))
            and fleet.announced(id, String(INSTALL_FEATURE))
            and picked(fleet, service, want.version, id)
        )
        # A failure of the desired version an operator acknowledged (a cleared halt, a version set by hand) is
        # resolved: the host leaves the plan, as a held one does.
        var resolved = False
        if host and host.value().beat.last_update:
            ref report = host.value().beat.last_update.value()
            resolved = (
                report.outcome == Outcome.FAILED
                and report.target == want.version
                and fleet.is_acked(service, id, want.version)
            )
        # A host the desired version is below the minimum of is never ordered it.
        var below = False
        var floor = fleet.min_version(def_, id)
        if floor:
            below = not want.version.at_least(floor.value())
        var ok = (
            live
            and not resolved
            and not below
            and fleet.is_assigned(def_, id)
            and not fleet.is_excluded(service, id)
            and not fleet.is_held(service, id)
            and not fleet.is_forced_in(def_, id)
            and not unpicked(fleet, service, want.version, id)
            and (installed or installable)
        )
        if ok:
            out.append(Eligible(id^, host^))
    return out^


def _state_of(
    def_: ServiceDef, want: Desired, done: SSet, fleet: Fleet, id: HostId, host: Optional[Host], now: Int
) -> HostState:
    """Where the host `id` stands in the plan of `def_` for `want`."""
    var service = def_.name
    var ordered = fleet.is_ordered(service, id, now)
    if not host:
        if ordered:
            return HostState.UPDATING
        return HostState.WAITING
    ref beat = host.value().beat
    var at = beat.health != Health.ABSENT and beat.version == want.version
    var failed = False
    if beat.last_update:
        ref report = beat.last_update.value()
        failed = (
            report.outcome == Outcome.FAILED
            and report.target == want.version
            and not refused_as_update(report, beat.version)
        )
    var idle = not ordered and not beat.updating
    # A halted update or install leaves the version in place without a rollback: the host reports it, unhealthy (a
    # first install: installed, never started), and is failed, not updating, until it beats healthy.
    if at and failed and idle and beat.health != Health.HEALTHY:
        return HostState.FAILED
    if at and idle:
        if not fleet.is_up(service, id, host.value(), now):
            return HostState.UPDATING
        var baked = (
            done.contains(id.as_str()) or fleet.bake_beats(service, id, want.version) >= def_.bake_beats
        )
        if baked:
            return HostState.DONE
        return HostState.BAKING
    if ordered or beat.updating or at:
        return HostState.UPDATING
    if failed:
        return HostState.FAILED
    return HostState.WAITING


def _is_deferring(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether the host declined the update to `want`'s version and its wait is not over."""
    var until = fleet.deferred_until(def_.name, id, want.version, def_.defer_backoff)
    return Bool(until) and now < until.value()


def below_min_up(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether ordering the host `id` would leave fewer live hosts of its role up for `def_` than the desired state's
    `min_up` of the role. Every live host of the role that runs the service and is not excluded counts, held ones
    included: `min_up` is about what stays serving. A host in its turn of a maintenance run counts as down. A host
    that is not up now takes nothing away by its order."""
    var service = def_.name
    var role = fleet.role_in(service, id)
    var least = want.min_up.min_up_of(role)
    var here = fleet.get_in(service, id)
    var up_now = Bool(here) and fleet.is_up(service, id, here.value(), now)
    if least == 0 or not up_now:
        return False
    # Up after the order: every other live host of the role that is up now.
    var up = 0
    var hosts = fleet.hosts_of(service)
    for i in range(len(hosts)):
        ref other = hosts[i]
        if (
            other.id != id
            and other.host.role_name() == role
            and other.host.beat.health != Health.ABSENT
            and not fleet.is_excluded(service, other.id)
            and not fleet.in_maintenance(other.id)
            and fleet.is_up(service, other.id, other.host, now)
        ):
            up += 1
    return up < least


def no_slot(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether as many hosts of the role of `id` hold an update slot of `def_` as the desired state's `max_updating` of
    the role lets: `id` itself left out, the pairs a standing force orders left out, a held pair counted only while it
    runs an update or has an order outstanding."""
    var cap = want.max_updating.max_updating_of(fleet.role_in(def_.name, id))
    return slots_full(def_, cap, fleet, id, now)


def slots_full(def_: ServiceDef, cap: Int, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether `cap` hosts of the role of `id` hold a slot of `def_`, the host `id` not counted. A plan that goes on
    past its failed hosts counts no host for its failure alone, only one that runs something or is ordered. A host
    silent for `SILENT_UPDATE_AFTER` or more runs nothing that counts."""
    var service = def_.name
    var goes_on = continues(def_)
    var role = fleet.role_in(service, id)
    var occupying = 0
    var occupants = fleet.occupants_in(def_)
    for i in range(len(occupants)):
        ref other = occupants[i]
        if not _counts_with(def_, fleet, id, role, other.id):
            continue
        if fleet.is_held(service, other.id):
            if other.host.is_updating(now) or fleet.is_ordered(service, other.id, now):
                occupying += 1
        elif goes_on:
            if (
                other.host.is_updating(now)
                or other.host.is_promoting(now)
                or fleet.is_ordered(service, other.id, now)
            ):
                occupying += 1
        elif fleet.holds_slot(service, other.id, other.host, now):
            occupying += 1
    var unseen = 0
    var unseen_ids = fleet.ordered_unseen_in(def_, now)
    for i in range(len(unseen_ids)):
        if _counts_with(def_, fleet, id, role, unseen_ids[i]):
            unseen += 1
    return occupying + unseen >= cap


def _counts_with(def_: ServiceDef, fleet: Fleet, id: HostId, role: String, other: HostId) -> Bool:
    """Whether the host `other` is one of the hosts that share the slots of `def_` with the host `id` of role `role`:
    another host, of the same role, that no standing force orders."""
    return other != id and not fleet.is_forced_in(def_, other) and fleet.role_in(def_.name, other) == role


def reach(def_: ServiceDef, want: Desired, var view: View, granted: Bool, fleet: Fleet, now: Int) -> Optional[View]:
    """The position the plan of `def_` reaches from `view` when it enters every stage it may now: each stage whose
    stage before is done and that enters by itself, and, with `granted`, the first that waits for an operator. None
    when it enters none."""
    var allowed = granted
    var moved = False
    while True:
        var next = Optional[PlanStage]()
        if view.current == 0:
            if len(view.stages) > 0:
                next = Optional[PlanStage](view.stages[0].copy())
        elif view.stage_done():
            next = view.next()
        if not next:
            break
        var stage = next.take()
        if stage.advance == Advance.MANUAL:
            if not allowed:
                break
            allowed = False
        var done = view.done.copy()
        for i in range(len(view.members)):
            if view.members[i].state == HostState.DONE:
                _ = done.add(view.members[i].id.as_str())
        var paused = view.paused.copy()
        view = View.at(def_, want, stage.first + 1, done^, fleet, now)
        view.paused = paused^
        moved = True
    if moved:
        return Optional[View](view^)
    return Optional[View]()
