# =============================================================================
# wait.mojo -- `Releases.WaitConverged`: a read of a service's convergence that the coordinator holds until it ends the wait.
# =============================================================================
#
# The port of the part of crates/hostkeeper-coordinator/src/wait.rs that decides a wait: `outcome_of`, `hold_wait` (over the slots of
# waits.mojo: `Waits`, `Held`, `WaitRefused`), `read_wait` and `wait_converged`.
#
# The call is answered at once when the convergence it reads ends the wait already, and then after every request the router
# answers (`Waits.changed`). A read ends the wait with `SUPERSEDED` when the desired version is not the caller's (the first
# check), `CONVERGED` when the state is converged, and `HALTED` when the service is halted; `BLOCKED` and `IN_PROGRESS` keep it
# waiting. At the caller's deadline it is read once more and answered with what that read says, `DEADLINE` when it is still
# `BLOCKED` or `IN_PROGRESS`; so is it at the stop (`Waits.stop`). With host groups, a wait that reaches no group with a desired
# version ends as `NO_DESIRED`. A wait reads memory only and writes nothing.
#
# The limits: at most `MAX_WAIT_SECS` a call, and at most `MAX_WAITS` held at once by a coordinator; the next is refused.
#
# Not here, a later step's (the listener, H11): `CallLimit`, `ConnectionWaits`, `ConnectionHold` and `unless`, which bound a
# held call and its connection by the listener's patience.
#
# Differences from the Rust:
# - there is no thread or task: `wait_converged` is a loop that reads, and when the wait goes on asks a `Parker` to wait for
#   what ends the park (a change, the deadline, the stop) and answers which. The listener's parker, a later step's (H11), will
#   block; the tests' is a script over the manual clock. The Rust's test hook that tells a test the state each read found is the
#   parker's argument;
# - `MAX_WAITS` is the number 16 the Rust takes from the listener's `MAX_STREAMS`, which is not ported yet;
# - a `Held` holds the service's definition by value, where the Rust borrows it from the coordinator.
# =============================================================================

from hostkeeper_proto.operator import WaitOutcome

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.converge_types import Convergence, State
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.core_read import convergence_of_def, read_groups, scope_of
from hostkeeper_coordinator_fleet.group_converge import Scope, Unreached
from hostkeeper_coordinator_fleet.seams import Seams
from hostkeeper_coordinator_fleet.waits import Held, WaitRefused

def outcome_of(convergence: Convergence, version: String) -> Optional[WaitOutcome]:
    """What a read of `convergence` says of a wait for `version`: its end, or none to go on."""
    if not convergence.desired or convergence.desired.value().as_str() != version:
        return Optional[WaitOutcome](WaitOutcome(WaitOutcome.WAIT_OUTCOME_SUPERSEDED))
    if convergence.state == State.CONVERGED:
        return Optional[WaitOutcome](WaitOutcome(WaitOutcome.WAIT_OUTCOME_CONVERGED))
    if convergence.state == State.HALTED:
        return Optional[WaitOutcome](WaitOutcome(WaitOutcome.WAIT_OUTCOME_HALTED))
    return Optional[WaitOutcome]()


def hold_wait[B: Backend](c: Core[B], service: String, host_group: String) raises WaitRefused -> Held:
    """A slot for a wait on `service` in the host group `host_group` (empty: every group that lists it, once the coordinator
    holds one). Raises `UNKNOWN_SERVICE`: the coordinator manages no such service; `NOT_IN_HOST_GROUP`: the group is unknown or
    does not list it; `TOO_MANY`: `MAX_WAITS` waits are held already."""
    var scope: Scope
    try:
        scope = scope_of(c, host_group, service)
    except why:
        if why == Unreached.NOT_IN_HOST_GROUP:
            raise WaitRefused(WaitRefused.NOT_IN_HOST_GROUP)
        raise WaitRefused(WaitRefused.UNKNOWN_SERVICE)
    var def_ = Optional[ServiceDef]()
    if scope.kind == Scope.SERVICE:
        def_ = c.services.get(service)
        if not def_:
            raise WaitRefused(WaitRefused.UNKNOWN_SERVICE)
    if not c.waits.take_slot():
        raise WaitRefused(WaitRefused.TOO_MANY)
    return Held(c.waits.copy(), def_^, service.copy(), scope^)


struct WaitRead(Copyable, Movable):
    """What one read of a wait found: whether it ends the wait, and the convergence read."""

    var ended: Optional[WaitOutcome]
    var convergence: Convergence

    def __init__(out self, var ended: Optional[WaitOutcome], var convergence: Convergence):
        self.ended = ended^
        self.convergence = convergence^


def read_wait[B: Backend, S: Seams](c: Core[B], mut seams: S, held: Held, version: String) -> WaitRead:
    """What a read of the convergence `held` waits on says of a wait for `version`: its end, if it ends the wait, and the
    convergence read. With host groups, a wait that reaches no group with a desired version ends as `NO_DESIRED`."""
    if held.scope.kind == Scope.SERVICE:
        var convergence = convergence_of_def(c, seams, held.service.value())
        var ended = outcome_of(convergence, version)
        return WaitRead(ended^, convergence^)
    var reading = read_groups(c, seams, held.package, held.scope, Optional[String](version.copy()))
    var ended = Optional[WaitOutcome]()
    if reading.pairs == 0:
        ended = Optional[WaitOutcome](WaitOutcome(WaitOutcome.WAIT_OUTCOME_NO_DESIRED))
    else:
        ended = outcome_of(reading.convergence, version)
    return WaitRead(ended^, reading.convergence.copy())


struct Parked(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What ended a park."""

    comptime CHANGED = 0
    """A request was answered: read again."""
    comptime DEADLINE = 1
    """The caller's wait is over."""
    comptime STOPPED = 2
    """The coordinator stops."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


trait Parker:
    """What a held wait waits on between its reads."""

    def park(mut self, found: State) -> Parked:
        """Waits for a change, the caller's deadline or the stop, whichever comes first, and answers which. `found` is the state
        the read that put the wait to sleep found."""
        ...


struct Waited(Copyable, Movable):
    """How a wait ended, with the convergence the last read found."""

    var outcome: WaitOutcome
    var convergence: Convergence

    def __init__(out self, var outcome: WaitOutcome, var convergence: Convergence):
        self.outcome = outcome^
        self.convergence = convergence^


def wait_deadline[
    B: Backend, S: Seams
](c: Core[B], mut seams: S, held: Held, version: String) -> Waited:
    """The end of a wait whose deadline came, or that the stop ended: one more read, answered `DEADLINE` unless that read ends
    the wait."""
    var last = read_wait(c, seams, held, version)
    if last.ended:
        return Waited(last.ended.value().copy(), last.convergence.copy())
    return Waited(WaitOutcome(WaitOutcome.WAIT_OUTCOME_DEADLINE), last.convergence.copy())


def wait_converged[
    B: Backend, S: Seams, P: Parker
](c: Core[B], mut seams: S, held: Held, version: String, mut parker: P) -> Waited:
    """Waits until a read of the convergence of the service `held` waits on ends the wait for `version` (`outcome_of`), and
    answers how it ended with the convergence that read found. When `parker` says the deadline or the stop came, it reads once
    more (`wait_deadline`): `DEADLINE` unless that read ends the wait."""
    while True:
        var read = read_wait(c, seams, held, version)
        if read.ended:
            return Waited(read.ended.value().copy(), read.convergence.copy())
        var woke = parker.park(read.convergence.state)
        if woke != Parked(Parked.CHANGED):
            return wait_deadline(c, seams, held, version)
