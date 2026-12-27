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
# (`reach`), `View.at` at a position it is given; `current` is `View.effective` at the position the fleet's marks keep
# (the Rust `plan_memo::current` without its cache, here because the modules above need it). `below_min_up`, `no_slot`
# and `slots_full` are private to `stages.rs`; they are public here because `gate` (`stage_gate.mojo`), which needs the
# live rollouts of the other services, sits above this module. The `gate` and `uninstall_gate` are `stage_gate.mojo`'s;
# `is_live` is `live.mojo`'s; `Plan`, `Advance` and `first_entered` are `plan.mojo`'s; `HostState`, `Member` and `Wait`
# are `stage_types.mojo`'s.
#
# This module holds no decision logic yet: the bodies are placeholders until the port.
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.failed_hosts import at_ceiling, failed_count, failed_holds, in_canary
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.host import Host
from hostkeeper_decide.ordered import SSet
from hostkeeper_decide.plan import PlanStage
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
        # placeholder until the port
        return Self.at(def_, want, 0, SSet(), fleet, now)

    @staticmethod
    def effective(def_: ServiceDef, want: Desired, kept: Optional[Rollout], fleet: Fleet, now: Int) -> Self:
        """The plan of `def_` for `want` at `now` from the position `kept`, having entered every stage it may enter by
        itself (`reach`): where the decision and the status read it. It enters none while the plan is paused, a halt
        holds every host of the service at its version or its version is marked bad, or the coordinator is quiet."""
        # placeholder until the port
        return Self.at(def_, want, 0, SSet(), fleet, now)

    @staticmethod
    def at(def_: ServiceDef, want: Desired, entered: Int, var done: SSet, fleet: Fleet, now: Int) -> Self:
        """The plan of `def_` for `want` at `now`, having entered `entered` stages of the rollout file with the hosts
        `done` recorded done."""
        # placeholder until the port
        return Self(
            want.version.copy(),
            List[PlanStage](),
            entered,
            0,
            List[Member](),
            Optional[Pause](),
            done^,
            Optional[Int](),
            0,
        )

    def size(self) -> Int:
        """How many hosts the current stage holds: none before the first is entered."""
        # placeholder until the port
        return 0

    def started_count(self) -> Int:
        """How many members have started: every one that is not waiting."""
        # placeholder until the port
        return 0

    def free(self) -> Int:
        """How many places of the current stage no host has taken: an eligible host that has not started takes one when
        it is ordered, the first to ask first."""
        # placeholder until the port
        return 0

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
        # placeholder until the port
        return False

    def next(self) -> Optional[PlanStage]:
        """The stage after the current one, if there is one."""
        # placeholder until the port
        return Optional[PlanStage]()

    def finished(self) -> Bool:
        """Whether every eligible host is done, and there is one: there is nothing left to roll. A plan with no
        eligible host (every host down, say) has rolled nothing."""
        # placeholder until the port
        return False

    def under_way(self) -> Bool:
        """Whether the plan has started a host and has one left to order: the rollout is under way. A host that is
        deferring is not counted as left."""
        # placeholder until the port
        return False

    def wait(self, def_: ServiceDef, want: Desired, fleet: Fleet, now: Int) -> Optional[Wait]:
        """Why the plan orders no new host, from what it holds alone (the caller adds a halt, the quiet start and the
        other services' rollouts): none when it has a free place to order, or nothing is left to roll."""
        # placeholder until the port
        return Optional[Wait]()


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


def _eligible(def_: ServiceDef, want: Desired, fleet: Fleet, now: Int) -> List[Eligible]:
    """The eligible hosts of `def_` at `now`, by node id, each with what the service heard of it."""
    # placeholder until the port
    return List[Eligible]()


def _state_of(
    def_: ServiceDef, want: Desired, done: SSet, fleet: Fleet, id: HostId, host: Optional[Host], now: Int
) -> HostState:
    """Where the host `id` stands in the plan of `def_` for `want`."""
    # placeholder until the port
    return HostState.WAITING


def _is_deferring(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether the host declined the update to `want`'s version and its wait is not over."""
    # placeholder until the port
    return False


def below_min_up(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether ordering the host `id` would leave fewer live hosts of its role up for `def_` than the desired state's
    `min_up` of the role. Every live host of the role that runs the service and is not excluded counts, held ones
    included: `min_up` is about what stays serving. A host in its turn of a maintenance run counts as down. A host
    that is not up now takes nothing away by its order."""
    # placeholder until the port
    return False


def no_slot(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether as many hosts of the role of `id` hold an update slot of `def_` as the desired state's `max_updating` of
    the role lets: `id` itself left out, the pairs a standing force orders left out, a held pair counted only while it
    runs an update or has an order outstanding."""
    # placeholder until the port
    return False


def slots_full(def_: ServiceDef, cap: Int, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether `cap` hosts of the role of `id` hold a slot of `def_`, the host `id` not counted. A plan that goes on
    past its failed hosts counts no host for its failure alone, only one that runs something or is ordered. A host
    silent for `SILENT_UPDATE_AFTER` or more runs nothing that counts."""
    # placeholder until the port
    return False


def reach(def_: ServiceDef, want: Desired, var view: View, granted: Bool, fleet: Fleet, now: Int) -> Optional[View]:
    """The position the plan of `def_` reaches from `view` when it enters every stage it may now: each stage whose
    stage before is done and that enters by itself, and, with `granted`, the first that waits for an operator. None
    when it enters none."""
    # placeholder until the port
    return Optional[View]()
