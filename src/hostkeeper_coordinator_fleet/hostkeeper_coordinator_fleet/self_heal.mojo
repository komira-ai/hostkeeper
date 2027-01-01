# =============================================================================
# self_heal.mojo -- what pauses the coordinator's self-healing.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/self_heal.rs (docs/design/host-updates.md, section 3.9). Every rule of the
# section (the readiness restart, the repair update of a halted host, the halt that clears itself when its host serves the
# desired version) acts for a host and a service under the same two pauses, and reads them here, once:
#
# - the host group's policy key `self_heal_paused`, true for every host of the group and every one of its packages (the
#   definition made for the group carries it);
# - an operator's hold of the service on the host: a hold of the host, of its role (in group mode the group's name) or of the
#   whole fleet.
#
# The rules' own exceptions (a halt an operator raised, the service `hostkeeper`, a host that is updating the service) are
# each rule's.
#
# Differences from the Rust: none. The reads are those of `Fleet.is_held`, which hostkeeper_decide ports.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.fleet_state import FleetState


def paused(def_: ServiceDef, state: FleetState, id: HostId) -> Bool:
    """Whether self-healing is paused for the host `id` and the service `def_` is the definition of as the host's heartbeat
    is decided over it: its group's policy says so (`def_` is made for the group; a definition of no group, a coordinator
    without groups, is never paused by a policy), or an operator holds the service on the host."""
    if def_.scope and def_.scope.value().self_heal_paused:
        return True
    return state.fleet.is_held(def_.name, id)
