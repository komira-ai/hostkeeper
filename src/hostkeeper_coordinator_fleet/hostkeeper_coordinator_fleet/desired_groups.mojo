# =============================================================================
# desired_groups.mojo -- the desired state of a package in a host group, as the decision reads it.
# =============================================================================
#
# The port of `projected`, `group_desired` and `of_def` of crates/hostkeeper-coordinator/src/desired_groups.rs, the reads
# of the host groups in the desired state store: the desired state of `package` in the group `name` is the group's version,
# the group's `max_updating` and `min_up` as the limits of the group's name (the role the fleet records for its hosts), and
# the release CI registered for the version. `of_def` is the desired state of the service a definition stands for: its
# group's, for one made for a group, else the service's own. The write of a group's version (`set_group_version`) is the
# store's (desired_store.mojo), and the staged writes of the groups are the groups package's.
#
# Differences from the Rust: free functions over a `DesiredStore`, answering the store's own `Desired` (bridge.mojo's
# `desired_of` turns it into the decision's).
# =============================================================================

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.role_limits import RoleLimits

from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.bridge import group_of


def held_group_desired(held: Held, name: GroupName, package: String) -> Optional[Desired]:
    """The desired state of `package` in the group `name`, over the state `held` a store was copied to; none for a package the
    group has no desired version for."""
    var group = held.host_groups.groups.get(name.as_str())
    if not group:
        return Optional[Desired]()
    var wanted = group.value().desired.get(package)
    if not wanted:
        return Optional[Desired]()
    var max_updating = RoleLimits()
    max_updating.set(name.as_str(), group.value().policy.max_updating)
    var min_up = RoleLimits()
    min_up.set(name.as_str(), group.value().policy.min_up)
    var out = Desired(wanted.value().version.copy(), max_updating^, min_up^, Optional[Digest](), Optional[IndexRecord]())
    var registry = held.digests_of(package)
    out.set_release(registry.get(wanted.value().version))
    return Optional[Desired](out^)


def group_desired[B: Backend](store: DesiredStore[B], name: GroupName, package: String) -> Optional[Desired]:
    """The desired state of `package` in the group `name`; none for a package the group has no desired version for."""
    return held_group_desired(store.held_copy(), name, package)


def of_def[B: Backend](store: DesiredStore[B], def_: ServiceDef) -> Optional[Desired]:
    """The desired state of the service `def_` stands for: its group's, for one made for a group."""
    var group = group_of(def_)
    if not group:
        return store.get(def_.name)
    return group_desired(store, group.value(), def_.name)
