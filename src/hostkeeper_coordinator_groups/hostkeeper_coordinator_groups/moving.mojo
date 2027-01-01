# =============================================================================
# moving.mojo -- a host moved into another host group is moving until its packages match the group: the sequence that follows.
# =============================================================================
#
# Ports the free functions and `Coordinator::step_move` / `end_move` of crates/hostkeeper-coordinator/src/moving.rs
# (docs/design/hostgroups.md, section 5). `HostGroups.Move` writes the host's record, which names the group the host moves from
# (host_move.mojo); this is the sequence that follows, decided at each of the host's heartbeats:
#
# 1. Admission. For every package of the group that the host must install or change (it has a desired version, the host can be
#    ordered it, and the host does not run it at that version), the package's plan must be finished, or hold a free place in its
#    current stage or already a place of this host, and be neither paused, halted nor at a version marked bad. Until every one is,
#    the host is ordered nothing and is told `Gate.MOVING`. A coordinator in its quiet start admits no one. The admission is kept
#    in the fleet's memory, per package and version, and is made again after a restart.
# 2. Facts. The move raised the host's facts generation, and the host is sent its facts, which name the new group. A host whose
#    daemon announced `facts-v1` over gRPC is ordered nothing until its heartbeat reports the generation.
# 3. Uninstalls. The host's uninstall intents run, then its installs and updates wait for them.
# 4. Installs and updates, in the order of the group's list.
#
# The move ends, at a heartbeat, once no uninstall intent of the host stands that it lists and every package of the group is at
# its desired version or cannot be ordered it to the host: the host record's `moving_from` is cleared.
#
# The record of the moves (`Moves`) and the reads the decision makes of them are decide's (moves.mojo, fleet.mojo).
#
# Differences from the Rust: `step_move` is a function of the `FleetState`, the desired states of the basis and the generation of
# the host's facts, which the heartbeat hands the seam (the Rust method reads them from the `Coordinator`); the enrollment store
# is the `EnrolledHosts` call parameter; the Rust's `needed` list of `(def, desired)` pairs is two lists of equal length.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_wire import Health, HostId, Version

from hostkeeper_decide.consider import consider, heard
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import GroupName
from hostkeeper_decide.stage_types import HostState
from hostkeeper_decide.stages import current

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.seams import Basis

from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHosts


def needs(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether the host `id` must install or change `def_` to reach `want`: it is not held or excluded from it, its desired
    version is not below the host's minimum version, the host does not run it at that version, and it can be ordered it."""
    var name = def_.name
    var aside = fleet.is_held(name, id) or fleet.is_excluded(name, id)
    if not aside:
        var floor = fleet.min_version(def_, id)
        if floor and not want.version.at_least(floor.value()):
            aside = True
    var found = heard(fleet, name, id)
    var at = (
        Bool(found) and found.value().beat.health != Health.ABSENT and found.value().beat.version == want.version
    )
    if aside or at:
        return False
    return not consider(def_, want, List[Version](), fleet, id, now).unreachable


def needed(
    services: Services, desired: SMap[Desired], fleet: Fleet, id: HostId, now: Int, mut defs: List[ServiceDef], mut wants: List[Desired]
):
    """The packages of `services` that have a desired version and that the host `id` must install or change, in the order of
    `services`: each definition in `defs` and its desired state in `wants`."""
    var all = services.defs()
    for i in range(len(all)):
        if len(all[i].roles) == 0:
            continue
        var want = desired.get(all[i].name)
        if not want:
            continue
        if needs(all[i], want.value(), fleet, id, now):
            defs.append(all[i].copy())
            wants.append(want.take())


def admits(def_: ServiceDef, want: Desired, fleet: Fleet, id: HostId, now: Int) -> Bool:
    """Whether the plan of `def_` at `want` takes the host `id` now: it is not stopped, halted or in maintenance, and it is not
    paused, and the host has a place in its current stage or already holds one, or the others are done."""
    if fleet.is_stopped_in(def_, want.version) or fleet.halts_host_in(def_, Optional[Version](want.version.copy()), id):
        return False
    if fleet.in_maintenance(id):
        return False
    var view = current(def_, want, fleet, now)
    if view.paused:
        return False
    var mine = -1
    for i in range(len(view.members)):
        if view.members[i].id == id:
            mine = i
    if mine < 0:
        return True
    var others = 0
    var others_done = True
    for i in range(len(view.members)):
        if view.members[i].id == id:
            continue
        others += 1
        if view.members[i].state != HostState.DONE:
            others_done = False
    return view.members[mine].state != HostState.WAITING or view.free() > 0 or (others > 0 and others_done)


def admission(
    defs: List[ServiceDef], wants: List[Desired], fleet: Fleet, id: HostId, now: Int
) -> Optional[SMap[Version]]:
    """The packages and versions the host `id` is admitted to, when every package it needs admits it; none in the quiet
    start, and when one does not."""
    if fleet.is_quiet(now):
        return Optional[SMap[Version]]()
    for i in range(len(defs)):
        if not admits(defs[i], wants[i], fleet, id, now):
            return Optional[SMap[Version]]()
    var out = SMap[Version]()
    for i in range(len(defs)):
        out.put(defs[i].name, wants[i].version.copy())
    return Optional[SMap[Version]](out^)


def clear[E: EnrolledHosts](mut enrolled: E, host: HostId, group: GroupName) raises EnrolledError:
    """Clears the move in the record of `host`, when the record names `group`: the host is no longer moving. Raises the
    enrollment's error."""
    var held = enrolled.enrolled_host(host.as_str())
    if held and held.value().host_group == group.as_str():
        _ = enrolled.set_membership(host.as_str(), group.as_str(), Optional[String]())


def end_move[E: EnrolledHosts](mut enrolled: E, mut state: FleetState, id: HostId, group: GroupName):
    """Ends the move of the host `id`: its record forgets it, then the fleet. A record that cannot be written leaves the move
    to end at the host's next heartbeat."""
    try:
        clear(enrolled, id, group)
        state.fleet.moves.drop(id)
    except why:
        error["a host's move could not be ended in its record: it ends at its next heartbeat", "hostkeeper_coordinator_groups.moving"](
            Field("why", ArgStr(String(why))), Field("node_id", ArgStr(id.as_str()))
        )


def step_move[E: EnrolledHosts](
    mut enrolled: E,
    mut state: FleetState,
    basis: Basis,
    id: HostId,
    now: Int,
    desired: SMap[Desired],
    facts_generation: UInt64,
):
    """Takes the next step of the move of the host `id`, at its heartbeat: the fleet's record of the move is made to agree with
    the host's record; the move ends when nothing is left to do; the host is admitted when every package it needs admits it; the
    move waits for the host's facts while its daemon has not reported the generation."""
    state.fleet.moves.sync(id, basis.group.copy(), basis.moving)
    if not basis.group or not basis.moving:
        return
    var group = basis.group.value().copy()
    var defs = List[ServiceDef]()
    var wants = List[Desired]()
    needed(basis.services, desired, state.fleet, id, now, defs, wants)
    if len(defs) == 0 and not state.fleet.uninstalls_pending(basis.services, id):
        end_move(enrolled, state, id, group)
        return
    if state.fleet.waits_to_move(id):
        var admitted = admission(defs, wants, state.fleet, id, now)
        if admitted:
            state.fleet.moves.admit(id, admitted.take())
    var pending = state.facts.awaits(id, facts_generation)
    state.fleet.moves.await_facts(id, pending)
