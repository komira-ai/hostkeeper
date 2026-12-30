# =============================================================================
# test_wait.mojo -- what ends a wait for a version (wait.mojo, waits.mojo).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/wait_tests.rs: `a_read_ends_the_wait_by_the_desired_version_first_then_by_the_state`.
# The wait is a loop over a `Parker` here, so the tests answer what each read found and how the wait ended without a thread or
# a sleep: a scripted parker says what ends each park, and a test that has the fleet change between two reads reads the wait
# a step at a time (`read_wait`).
#
# Not ported, the limits the listener puts on a call and on a connection (the listener's, a later step's):
#   - a_call_not_held_is_cut_at_one_patience,
#   - a_held_call_is_cut_at_its_wait_plus_one_patience,
#   - a_connection_is_kept_one_patience_after_its_last_held_wait,
#   - a_wait_taken_while_quiet_keeps_the_connection_again.
# The tests that follow `outcome_of` are new: the slots (`hold_wait`), the loop (`wait_converged`) and the wait over host groups.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import WaitOutcome

from hostkeeper_wire import ServiceBeat, Version

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.converge_types import Convergence, State
from hostkeeper_coordinator_fleet.core_read import scope_of
from hostkeeper_coordinator_fleet.group_converge import Scope
from hostkeeper_coordinator_fleet.testing import (
    DB,
    WEB,
    Rig,
    beat_of,
    heartbeat_native,
    new_daemon,
    runs,
    set_native,
    web_rig,
    who,
)
from hostkeeper_coordinator_fleet.testing_groups import GroupSeams, PACKAGE, group_rig
from hostkeeper_coordinator_fleet.wait import Parked, Parker, hold_wait, outcome_of, read_wait, wait_converged
from hostkeeper_coordinator_fleet.waits import Held, MAX_WAITS, WaitRefused

comptime STATE: StaticString = '{"version":"2.0","max_updating":{"daemon":1},"min_up":{"storage":1,"frontend":1}}'


struct ScriptedParker(Parker, Copyable, Movable):
    """A parker that says what ends each park from a script, and keeps the state each park found; past the script the
    coordinator stops."""

    var script: List[Int]
    var found: List[State]
    var parks: Int

    def __init__(out self, var script: List[Int]):
        self.script = script^
        self.found = List[State]()
        self.parks = 0

    def park(mut self, found: State) -> Parked:
        self.found.append(found)
        var at = self.parks
        self.parks += 1
        if at < len(self.script):
            return Parked(self.script[at])
        return Parked(Parked.STOPPED)


def _convergence(desired: Optional[String], state: State) raises -> Convergence:
    var out = Convergence(False, state, String("unknown"))
    if desired:
        out.desired = Optional[Version](version(desired.value()))
    return out^


def _beats(mut rig: Rig, host: String, web: String, db: String) raises:
    _ = heartbeat_native(rig, who(host, "daemon"), beat_of(new_daemon(), _runs(web, db)))


def _runs(web: String, db: String) raises -> List[ServiceBeat]:
    var out = List[ServiceBeat]()
    out.append(runs(String(WEB), web))
    out.append(runs(String(DB), db))
    return out^


# Proves: a read ends the wait with the desired version first: a service whose desired version is not the caller's (another, or
# none) is SUPERSEDED whatever the state; then CONVERGED and HALTED end it, BLOCKED and IN_PROGRESS keep it waiting.
# Catches: a wait answered CONVERGED or HALTED for a version that is no longer desired, a service with no desired version read
# as the caller's, a converged or halted state that keeps the call waiting, and a blocked or in-progress one that ends it.
def test_a_read_ends_the_wait_by_the_desired_version_first_then_by_the_state() raises:
    """A read ends the wait by the desired version first, then by the state."""
    var desired = List[Optional[String]]()
    var states = List[State]()
    var wants = List[Int]()  # -1: goes on
    desired.append(Optional[String]("2.0"))
    states.append(State.CONVERGED)
    wants.append(WaitOutcome.WAIT_OUTCOME_CONVERGED)
    desired.append(Optional[String]("2.0"))
    states.append(State.HALTED)
    wants.append(WaitOutcome.WAIT_OUTCOME_HALTED)
    desired.append(Optional[String]("2.0"))
    states.append(State.BLOCKED)
    wants.append(-1)
    desired.append(Optional[String]("2.0"))
    states.append(State.IN_PROGRESS)
    wants.append(-1)
    desired.append(Optional[String]("3.0"))
    states.append(State.CONVERGED)
    wants.append(WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    desired.append(Optional[String]("3.0"))
    states.append(State.HALTED)
    wants.append(WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    desired.append(Optional[String]("3.0"))
    states.append(State.IN_PROGRESS)
    wants.append(WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    desired.append(Optional[String]("2.0+1"))
    states.append(State.CONVERGED)
    wants.append(WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    desired.append(Optional[String]())
    states.append(State.IN_PROGRESS)
    wants.append(WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    for i in range(len(wants)):
        var ended = outcome_of(_convergence(desired[i], states[i]), String("2.0"))
        if wants[i] < 0:
            assert_false(Bool(ended))
        else:
            assert_true(Bool(ended))
            assert_equal(ended.value().number(), wants[i])


# Proves: a wait is refused for a service the coordinator does not manage, with the Rust's text.
# Catches: a slot given for a service nothing reads, and a refusal worded otherwise.
def test_a_wait_for_an_unmanaged_service_is_refused() raises:
    """A wait for a service the coordinator does not manage is refused."""
    var rig = web_rig()
    var refused = False
    try:
        _ = hold_wait(rig.core, String("nobody"), String())
    except why:
        refused = why == WaitRefused(WaitRefused.UNKNOWN_SERVICE)
        assert_equal(String(why), "no such service")
    assert_true(refused)
    assert_equal(rig.core.waits.held(), 0)


# Proves: at most MAX_WAITS waits are held at once, the next is refused with "too many waits are held", and a slot given back
# (by the wait ending or being released) is free for the next.
# Catches: no limit, a slot never given back, or a refused wait that kept a slot.
def test_no_more_than_the_most_waits_are_held_and_a_slot_is_given_back() raises:
    """No more than the most waits are held at once, and a slot ends with its wait."""
    var rig = web_rig()
    var held = List[Held]()
    for _ in range(MAX_WAITS):
        held.append(hold_wait(rig.core, String(WEB), String()))
    assert_equal(rig.core.waits.held(), MAX_WAITS)
    var text = String()
    try:
        _ = hold_wait(rig.core, String(WEB), String())
    except why:
        assert_true(why == WaitRefused(WaitRefused.TOO_MANY))
        text = String(why)
    assert_equal(text, "too many waits are held")
    assert_equal(rig.core.waits.held(), MAX_WAITS)
    held[0].release()
    assert_equal(rig.core.waits.held(), MAX_WAITS - 1)
    var again = hold_wait(rig.core, String(WEB), String())
    assert_equal(rig.core.waits.held(), MAX_WAITS)
    again.release()
    held.clear()
    assert_equal(rig.core.waits.held(), 0)


# Proves: a wait whose first read ends it is answered with no park, and carries the convergence that read found.
# Catches: a wait that parks before it reads, and one that answers the state of an earlier read.
def test_a_wait_that_is_over_at_the_first_read_is_answered_without_parking() raises:
    """A wait that is over at its first read is answered without parking."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    _beats(rig, "d1", "2.0", "1.0")
    var held = hold_wait(rig.core, String(WEB), String())
    var parker = ScriptedParker(List[Int]())
    var waited = wait_converged(rig.core, rig.seams, held, String("2.0"), parker)
    assert_equal(waited.outcome.number(), WaitOutcome.WAIT_OUTCOME_CONVERGED)
    assert_equal(parker.parks, 0)
    assert_true(waited.convergence.state == State.CONVERGED)


# Proves: a wait whose service is not at the version waits, is read again after each change, and ends with DEADLINE when the
# caller's deadline comes, with the state each park found.
# Catches: a wait that ends at its first change, one that is not read again after one, and a deadline answered CONVERGED.
def test_a_wait_is_read_again_after_each_change_and_ends_at_its_deadline() raises:
    """A wait is read again after each change and ends at its deadline."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    _beats(rig, "d1", "1.0", "1.0")
    var held = hold_wait(rig.core, String(WEB), String())
    var script = List[Int]()
    script.append(Parked.CHANGED)
    script.append(Parked.CHANGED)
    script.append(Parked.DEADLINE)
    var parker = ScriptedParker(script^)
    var waited = wait_converged(rig.core, rig.seams, held, String("2.0"), parker)
    assert_equal(waited.outcome.number(), WaitOutcome.WAIT_OUTCOME_DEADLINE)
    assert_equal(parker.parks, 3)
    for i in range(3):
        assert_true(parker.found[i] == State.IN_PROGRESS)
    assert_true(waited.convergence.state == State.IN_PROGRESS)


# Proves: the stop of the coordinator ends a held wait as the deadline does: DEADLINE for a wait still going, after one more
# read.
# Catches: a wait that is not ended by the stop, and a stop answered as a converged service.
def test_the_stop_ends_a_wait_that_is_still_going() raises:
    """The stop ends a wait that is still going."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    _beats(rig, "d1", "1.0", "1.0")
    rig.core.waits.stop()
    assert_true(rig.core.waits.is_stopping())
    var held = hold_wait(rig.core, String(WEB), String())
    var script = List[Int]()
    script.append(Parked.STOPPED)
    var parker = ScriptedParker(script^)
    var waited = wait_converged(rig.core, rig.seams, held, String("2.0"), parker)
    assert_equal(waited.outcome.number(), WaitOutcome.WAIT_OUTCOME_DEADLINE)
    assert_equal(parker.parks, 1)


# Proves: a wait is read again after a request changes the fleet and then ends CONVERGED, and a desired version set meanwhile
# ends it SUPERSEDED; the change counter moves with each answered request.
# Catches: a read that serves the state of the first read, and a wait that is not ended by a new desired version.
def test_a_wait_ends_when_the_fleet_converges_or_the_desired_version_moves_on() raises:
    """A wait ends when the fleet converges or the desired version moves on."""
    var rig = web_rig()
    set_native(rig, String(WEB), String(STATE))
    _beats(rig, "d1", "1.0", "1.0")
    var held = hold_wait(rig.core, String(WEB), String())
    var first = read_wait(rig.core, rig.seams, held, String("2.0"))
    assert_false(Bool(first.ended))
    var before = rig.core.waits.changes()
    _beats(rig, "d1", "2.0", "1.0")
    rig.core.waits.changed()
    assert_true(rig.core.waits.changes() > before)
    var second = read_wait(rig.core, rig.seams, held, String("2.0"))
    assert_true(Bool(second.ended))
    assert_equal(second.ended.value().number(), WaitOutcome.WAIT_OUTCOME_CONVERGED)
    set_native(rig, String(WEB), String('{"version":"3.0","max_updating":{"daemon":1},"min_up":{"storage":0,"frontend":0}}'))
    var third = read_wait(rig.core, rig.seams, held, String("2.0"))
    assert_equal(third.ended.value().number(), WaitOutcome.WAIT_OUTCOME_SUPERSEDED)


# Proves: without host groups every request reads the rollout file's definition, whatever group it names.
# Catches: a wait refused for a group while the coordinator holds none.
def test_a_coordinator_without_host_groups_reads_the_file_whatever_group_is_named() raises:
    """Without host groups a wait reads the file's definition."""
    var rig = web_rig()
    var scope = scope_of(rig.core, String("farm"), String(WEB))
    assert_true(scope.kind == Scope.SERVICE)


def _refusal_of(mut rig: Rig, package: String, host_group: String) -> Int:
    """The kind of the refusal of a wait on `package` in `host_group`, or -1 when it is held."""
    try:
        var held = hold_wait(rig.core, package, host_group)
        held.release()
    except why:
        return why.kind
    return -1


# Proves: with host groups, a wait that names no group reads every group that lists the package: it ends CONVERGED for the
# version they all have desired once no group has a host, SUPERSEDED for another version, and goes on while a group that has
# hosts is not converged.
# Catches: a wait over host groups that reads the rollout file's definition, one that ends for a group that has hosts not at the
# version, and the desired version of the first group answered for a version none has.
def test_a_wait_for_a_package_in_the_host_groups_reads_every_group() raises:
    """A wait for a package in the host groups reads every group."""
    var rig = group_rig()
    var empty = GroupSeams(String("barn"), Optional[Bool](True))
    var held = hold_wait(rig.core, String(PACKAGE), String())
    assert_true(held.scope.kind == Scope.ALL)
    var same = read_wait(rig.core, empty, held, String("2.4.0"))
    assert_true(Bool(same.ended))
    assert_equal(same.ended.value().number(), WaitOutcome.WAIT_OUTCOME_CONVERGED)
    assert_equal(same.convergence.desired.value().as_str(), "2.4.0")
    var other = read_wait(rig.core, empty, held, String("2.5.0"))
    assert_equal(other.ended.value().number(), WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    var staffed = GroupSeams(String("barn"), Optional[Bool](False))
    var going = read_wait(rig.core, staffed, held, String("2.4.0"))
    assert_false(Bool(going.ended))
    assert_true(going.convergence.state == State.IN_PROGRESS)


# Proves: a wait that names one group reads that group alone, and a package no group has a desired version of ends the wait
# NO_DESIRED, with the loop answering it at once.
# Catches: a wait on one group that reads the others, and a wait on a package nothing is desired of that is held to its deadline.
def test_a_wait_over_host_groups_ends_no_desired_when_no_group_has_a_desired_version() raises:
    """A wait over host groups with no desired version ends NO_DESIRED."""
    var rig = group_rig()
    var seams = GroupSeams(String("barn"), Optional[Bool](True))
    var one = hold_wait(rig.core, String(PACKAGE), String("farm"))
    assert_true(one.scope.kind == Scope.ONE)
    assert_equal(one.scope.group, "farm")
    var read = read_wait(rig.core, seams, one, String("2.4.0"))
    assert_equal(read.ended.value().number(), WaitOutcome.WAIT_OUTCOME_CONVERGED)
    var none = hold_wait(rig.core, String("hostkeeper"), String())
    var parker = ScriptedParker(List[Int]())
    var waited = wait_converged(rig.core, seams, none, String("1.0"), parker)
    assert_equal(waited.outcome.number(), WaitOutcome.WAIT_OUTCOME_NO_DESIRED)
    assert_equal(parker.parks, 0)


# Proves: with host groups a wait is refused for a group that is not held or whose name is no group's, and for a package no group
# lists that the rollout file does not define, each with its text.
# Catches: a wait held for a group that does not list the package, or refused with the other refusal's words.
def test_a_wait_over_host_groups_is_refused_for_what_no_group_has() raises:
    """A wait over host groups is refused for what no group has."""
    var rig = group_rig()
    assert_equal(_refusal_of(rig, String(PACKAGE), String("nowhere")), WaitRefused.NOT_IN_HOST_GROUP)
    assert_equal(_refusal_of(rig, String(PACKAGE), String("Not A Group")), WaitRefused.NOT_IN_HOST_GROUP)
    assert_equal(_refusal_of(rig, String("ghost"), String()), WaitRefused.UNKNOWN_SERVICE)
    assert_equal(_refusal_of(rig, String(PACKAGE), String()), -1)
    assert_equal(rig.core.waits.held(), 0)
    assert_equal(String(WaitRefused(WaitRefused.NOT_IN_HOST_GROUP)), "the service is not in the host group")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
