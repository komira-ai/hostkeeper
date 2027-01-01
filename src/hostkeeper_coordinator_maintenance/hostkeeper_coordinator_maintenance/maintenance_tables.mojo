# =============================================================================
# maintenance_tables.mojo -- the maintenance table of each host group, as the rows of this package read it.
# =============================================================================
#
# Ports what `Coordinator::group_policy` (service_maintain.rs) answers to the rows that read a group's maintenance table: the table
# of the group the desired state holds, or the table of every default for a group it does not hold and for a host in none.
#
# Differences from the Rust: the Rust reads the desired state at each call; here the tables are read once (`group_tables`) and
# handed to the functions that ask for them, as `show_counted_due` is handed the groups' `macos_major`. `policy_of` answers the
# group's whole `Policy` (its `bake_beats` and `defer_backoff` are what `View` carries).
# Not here: the rows that hold the table for a run (`Maintenance.Schedule`, maintenance_schedule.mojo).
# =============================================================================

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.policy_maintenance import Maintenance


def group_policies[B: Backend](core: Core[B]) -> SMap[Policy]:
    """The policy of each host group the desired state holds, by the group's name."""
    var groups = core.desired.held_copy().host_groups.groups.copy()
    var out = SMap[Policy]()
    for i in range(len(groups)):
        out.put(groups.key_at(i), groups.value_at(i).policy.copy())
    return out^


def group_tables[B: Backend](core: Core[B]) -> SMap[Maintenance]:
    """The maintenance table of each host group the desired state holds, by the group's name."""
    var policies = group_policies(core)
    var out = SMap[Maintenance]()
    for i in range(len(policies)):
        out.put(policies.key_at(i), policies.value_at(i).maintenance.copy())
    return out^


def table_of(tables: SMap[Maintenance], group: String) -> Maintenance:
    """The maintenance table of `group`: the one `tables` holds, else every default (a host in no group is `group` empty)."""
    var found = tables.get(group)
    if found:
        return found.take()
    return Maintenance()


def policy_of(policies: SMap[Policy], group: String) -> Policy:
    """The policy of `group`: the one `policies` holds, else every default."""
    var found = policies.get(group)
    if found:
        return found.take()
    return Policy()
