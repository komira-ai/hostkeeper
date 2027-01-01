# =============================================================================
# maintenance_runs.mojo -- the logic of the maintenance runs the store keeps.
# =============================================================================
#
# Ports what step H8 left of crates/hostkeeper-coordinator/src/maintenance_runs.rs (the data is the store's,
# hostkeeper_coordinator_store.maintenance_runs): the proto value of each enum (`Kind::proto`, `Step::proto`, `Skip::proto`,
# `Act::proto`) and the inverse of the kind's, `Step::may_start`, a host's order ids (`order_id_of`, `RunHost::order_id`,
# `next_order_id`), `queue`, `refused`, `shown_step`, `put_back_undrained`, `put_back_before_drain`, `bakes`, and of a run its
# window (`window_ended`), the state it stands in (`state_at`, `ended_at`, `halted_groups`), the host it holds (`holds_turn`,
# `holds_for_repair`), what it shows of a host (`shown`), its cancel (`cancel`), the pruning of the runs (`prune`) and their ids
# (`new_id`), and the constants `ORDER_PREFIX`, `REFUSED`, `NOT_DRAINED` and `MAX_OFFERED_AGAIN`.
#
# Differences from the Rust: the store's structs cannot gain methods from another package, so each method is a function over the
# struct; `Step::in_turn`, `Run::is_repair` and `Run::cordons_for_repair` are the fleet's (`step_in_turn`, `run_is_repair`,
# `run_cordons_for_repair` of hostkeeper_coordinator_fleet.bridge, which the marks read), and are not written twice; `state_at`
# answers a `RunState` where the Rust answers a pair; a state is the proto's, as the Rust's is.
# Not here: the data, its JSON and its rows (the store's, step H8).
# =============================================================================

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceSkip, MaintenanceState

from hostkeeper_coordinator_fleet.bridge import run_is_repair, step_in_turn

from hostkeeper_coordinator_store.maintenance_runs import MAX_RUNS, Act, Kind, Run, RunHost, Skip, Step

comptime ORDER_PREFIX: StaticString = "maintain-"
"""What an order id of a maintenance turn begins with."""

comptime REFUSED: StaticString = "refused"
"""What a turn shows as its step while its daemon's refusal of its order stands."""

comptime NOT_DRAINED: StaticString = "put back before it drained"
"""The reason of a turn an operator put back before its host drained."""

comptime MAX_OFFERED_AGAIN: UInt32 = 999_999_998
"""How many times a deferred host is offered its turn again at most: the order id keeps within an order id's length bound."""


# =============================================================================
# The enums as the proto says them.
# =============================================================================


def kind_proto(kind: Kind) -> MaintenanceKind:
    """The proto kind `kind` stands for."""
    if kind == Kind.MACOS:
        return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS)
    if kind == Kind.XCODE:
        return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE)
    if kind == Kind.LINUX:
        return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    if kind == Kind.REBOOT:
        return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    if kind == Kind.PROBE:
        return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR)


def kind_from_proto(kind: MaintenanceKind) -> Optional[Kind]:
    """The kind the proto kind `kind` stands for; none for the value the proto leaves unspecified and for one it does not
    define."""
    var all = Kind.all()
    for i in range(len(all)):
        if kind_proto(all[i]) == kind:
            return Optional[Kind](all[i])
    return Optional[Kind]()


def step_proto(step: Step) -> MaintenanceHostStep:
    """The proto step `step` stands for."""
    if step == Step.WAITING:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_WAITING)
    if step == Step.STAGING:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_STAGING)
    if step == Step.DRAINING:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_DRAINING)
    if step == Step.APPLYING:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_APPLYING)
    if step == Step.REBOOTING:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_REBOOTING)
    if step == Step.CHECKING:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_CHECKING)
    if step == Step.PUTTING_BACK:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_PUTTING_BACK)
    if step == Step.DONE:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_DONE)
    if step == Step.DEFERRED:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_DEFERRED)
    if step == Step.HALTED:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_HALTED)
    if step == Step.NOT_BACK:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_BACK)
    if step == Step.NOT_REACHED:
        return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_REACHED)
    return MaintenanceHostStep(MaintenanceHostStep.MAINTENANCE_HOST_STEP_SKIPPED)


def skip_proto(skip: Skip) -> MaintenanceSkip:
    """The proto value `skip` stands for."""
    if skip == Skip.NO_MAINTENANCE_V1:
        return MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_NO_MAINTENANCE_V1)
    if skip == Skip.HELD:
        return MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_HELD)
    if skip == Skip.EXCLUDED:
        return MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_EXCLUDED)
    if skip == Skip.MDM_CONFLICT:
        return MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_MDM_CONFLICT)
    if skip == Skip.NO_UPDATE_ACCOUNT:
        return MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_NO_UPDATE_ACCOUNT)
    return MaintenanceSkip(MaintenanceSkip.MAINTENANCE_SKIP_FILEVAULT_NOT_READY)


def act_proto(act: Act) -> MaintainAction:
    """The proto action `act` stands for."""
    if act == Act.RETRY:
        return MaintainAction(MaintainAction.MAINTAIN_ACTION_RETRY)
    return MaintainAction(MaintainAction.MAINTAIN_ACTION_PUT_BACK)


def step_may_start(step: Step) -> Bool:
    """Whether a host at `step` has not started its turn and may: waiting, or deferred and to be offered again
    (`Step::may_start`)."""
    return step == Step.WAITING or step == Step.DEFERRED


# =============================================================================
# A host's turn.
# =============================================================================


def order_id_of(run_id: String, again: UInt32) -> String:
    """The id of the order of a turn of the run `run_id` offered `again` times again after a deferral: `maintain-<run>` for the
    first offer and `maintain-<run>-<n>` for the n-th."""
    if again == 0:
        return String(ORDER_PREFIX) + run_id
    return String(ORDER_PREFIX) + run_id + "-" + String(UInt64(again) + 1)


def order_id(host: RunHost, run_id: String) -> String:
    """The id of the order of `host`'s turn of the run `run_id`: the offer it is in."""
    return order_id_of(run_id, host.offered_again)


def next_order_id(host: RunHost, run_id: String) -> String:
    """The id of the order `host`'s turn is sent next: the following offer's when it is deferred, else the one it is in."""
    var again = host.offered_again
    if host.step == Step.DEFERRED and again != UInt32.max:
        again += 1
    return order_id_of(run_id, again)


def queue(mut host: RunHost, act: Act):
    """Queues `act` for the host's daemon, as a newer try of its order than any the coordinator made (the first try is 1, so the
    first act is 2); an act already queued is replaced."""
    var last = host.order_try
    if last < 1:
        last = 1
    if last != UInt64.max:
        last += 1
    host.order_try = last
    host.queued = Optional[Act](act)


def refused(host: RunHost) -> Bool:
    """Whether the host's daemon refused its order: the turn stages with a reason, which is the daemon's refusal."""
    return host.step == Step.STAGING and host.reason.byte_length() > 0


def shown_step(host: RunHost) -> String:
    """The step the turn is shown at: `refused` while the refusal of its order stands, else its step's name."""
    if refused(host):
        return String(REFUSED)
    return host.step.as_str()


def put_back_undrained(mut host: RunHost, now: UInt64):
    """Ends the turn of a host an operator put back before it drained (a repair turn still waiting or staging): an act `put_back`
    is queued, the turn is done since `now`, with the reason `NOT_DRAINED`."""
    queue(host, Act.PUT_BACK)
    host.step = Step.DONE
    host.since_unix = now
    host.reason = String(NOT_DRAINED)


def put_back_before_drain(host: RunHost) -> Bool:
    """Whether the turn was put back before it drained, so that the put back is sent once its daemon halts: it is done with a put
    back queued."""
    if host.step != Step.DONE:
        return False
    if not host.queued:
        return False
    return host.queued.value() == Act.PUT_BACK


def bakes(host: RunHost, bake_beats: UInt32) -> Bool:
    """Whether a done host still bakes: it holds its place while its healthy heartbeats since are fewer than its group's
    `bake_beats`."""
    return host.step == Step.DONE and host.baked_beats < bake_beats


# =============================================================================
# A run.
# =============================================================================


def holds_for_repair(run: Run, host_id: String) -> Bool:
    """Whether `run` is a repair run that holds `host_id` for repair: its turn waits, is deferred, or has started and not ended
    (`Run::holds_for_repair`)."""
    if not run_is_repair(run) or Bool(run.cancelled_unix):
        return False
    for i in range(len(run.hosts)):
        if run.hosts[i].host_id == host_id:
            if step_in_turn(run.hosts[i].step) or step_may_start(run.hosts[i].step):
                return True
    return False


def window_ended(run: Run, now: UInt64) -> Bool:
    """Whether the run's window has ended at `now`: it has an end and `now` is at it or past it."""
    return run.window_end_unix != 0 and now >= run.window_end_unix


struct RunState(Copyable, Movable):
    """Where a run stands and since when (the pair `Run::state_at` answers)."""

    var state: MaintenanceState
    """The state."""
    var at: UInt64
    """When it ended, for a run that has; else 0."""

    def __init__(out self, state: Int, at: UInt64):
        self.state = MaintenanceState(state)
        self.at = at


def halted_groups(run: Run) -> List[String]:
    """The groups with a host halted or not back, sorted, each once."""
    var groups = List[String]()
    for i in range(len(run.hosts)):
        if run.hosts[i].step != Step.HALTED and run.hosts[i].step != Step.NOT_BACK:
            continue
        var group = run.hosts[i].host_group.copy()
        var at = 0
        while at < len(groups) and groups[at] < group:
            at += 1
        if at < len(groups) and groups[at] == group:
            continue
        groups.insert(at, group^)
    return groups^


def state_at(run: Run, now: UInt64) -> RunState:
    """The state the run stands in at `now`, and, when it has ended, when: cancelled by an operator; done, when no host can start
    or is in its turn; window-ended, past its window with no host in its turn; halted, when a host halted or is not back; scheduled,
    before its window opens; else running."""
    if run.cancelled_unix:
        return RunState(MaintenanceState.MAINTENANCE_STATE_CANCELLED, run.cancelled_unix.value())
    var open = False
    var in_turn = False
    var last = run.scheduled_unix
    var latest = Optional[UInt64]()
    for i in range(len(run.hosts)):
        var step = run.hosts[i].step
        if step_in_turn(step):
            in_turn = True
            open = True
        elif step_may_start(step):
            open = True
        if not latest or run.hosts[i].since_unix > latest.value():
            latest = Optional[UInt64](run.hosts[i].since_unix)
    if not open:
        if latest:
            last = latest.value()
        return RunState(MaintenanceState.MAINTENANCE_STATE_DONE, last)
    if window_ended(run, now) and not in_turn:
        return RunState(MaintenanceState.MAINTENANCE_STATE_WINDOW_ENDED, run.window_end_unix)
    if len(halted_groups(run)) > 0:
        return RunState(MaintenanceState.MAINTENANCE_STATE_HALTED, 0)
    if now < run.window_start_unix:
        return RunState(MaintenanceState.MAINTENANCE_STATE_SCHEDULED, 0)
    return RunState(MaintenanceState.MAINTENANCE_STATE_RUNNING, 0)


def ended_at(run: Run, now: UInt64) -> Bool:
    """Whether the run has ended at `now`: cancelled, done or window-ended."""
    var state = state_at(run, now).state
    return (
        state.value == MaintenanceState.MAINTENANCE_STATE_CANCELLED
        or state.value == MaintenanceState.MAINTENANCE_STATE_DONE
        or state.value == MaintenanceState.MAINTENANCE_STATE_WINDOW_ENDED
    )


def holds_turn(run: Run, host_id: String, now: UInt64) -> Bool:
    """Whether `host_id` holds a turn of the run at `now`: it is in its turn, or it may still start in a run that has not ended."""
    for i in range(len(run.hosts)):
        if run.hosts[i].host_id != host_id:
            continue
        var step = run.hosts[i].step
        if step_in_turn(step) or (step_may_start(step) and not ended_at(run, now)):
            return True
    return False


def shown(run: Run, host: RunHost, now: UInt64) -> RunHost:
    """`host` as the run shows it at `now`: a host that had not started in a run that was cancelled, or whose window ended, is
    not reached since then; every other host as it is."""
    var out = host.copy()
    var ended = Optional[UInt64]()
    if run.cancelled_unix:
        ended = run.cancelled_unix
    elif window_ended(run, now):
        ended = Optional[UInt64](run.window_end_unix)
    if ended and step_may_start(host.step):
        out.step = Step.NOT_REACHED
        out.since_unix = ended.value()
    return out^


def cancel(mut run: Run, now: UInt64):
    """Cancels the run at `now`: each host that had not started is not reached since now; a host in its turn finishes it."""
    run.cancelled_unix = Optional[UInt64](now)
    for i in range(len(run.hosts)):
        if step_may_start(run.hosts[i].step):
            run.hosts[i].step = Step.NOT_REACHED
            run.hosts[i].since_unix = now


def prune(mut runs: List[Run], now: UInt64):
    """Drops the oldest runs that have ended and hold no host in its turn while more than `MAX_RUNS` are kept."""
    var over = 0
    if len(runs) > MAX_RUNS:
        over = len(runs) - MAX_RUNS
    var kept = List[Run]()
    for i in range(len(runs)):
        var in_turn = False
        for h in range(len(runs[i].hosts)):
            if step_in_turn(runs[i].hosts[h].step):
                in_turn = True
        if over > 0 and ended_at(runs[i], now) and not in_turn:
            over -= 1
            continue
        kept.append(runs[i].copy())
    runs = kept^


def new_id(runs: List[Run], unix: UInt64) -> String:
    """The id of a run scheduled at `unix`: `run-<unix>-<n>`, `n` the smallest number from 1 no run holds."""
    var n = 1
    while True:
        var id = "run-" + String(unix) + "-" + String(n)
        var taken = False
        for i in range(len(runs)):
            if runs[i].id == id:
                taken = True
        if not taken:
            return id^
        n += 1
