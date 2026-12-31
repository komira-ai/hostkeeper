# =============================================================================
# group_halt.mojo -- `Releases.Halt` once the coordinator holds a host group.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_halt.rs (docs/design/hostgroups.md, section 2.3): a halt is a (group,
# package)'s, and the request, which names no group, halts the package in every group that lists it and has a desired
# version of it, each at its own desired version. A group already halted is left as it is; `already_halted` is the answer
# when none was left to halt. One audit entry for each group halted, naming it.
#
# Differences from the Rust: the reading of the groups that list the package (`reach`, with its refusal
# `not_in_host_group`) and of the package's definition (`package_def`) is the groups package's, so `halt_in_groups` takes
# the groups `reached` as an argument; the refusals are `GroupHaltRefused` (`invalid_request` when no group has a desired
# version, or `HaltRefused` as `raise_by_operator_in` answers it); the request's reason is checked by the caller
# (`valid_reason`).
# =============================================================================

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import OpsStore

from hostkeeper_coordinator_fleet.desired_groups import group_desired
from hostkeeper_coordinator_fleet.halt import GroupTarget, HaltRefused, raise_by_operator_in


def halt_targets[
    B: Backend
](store: DesiredStore[B], reached: List[GroupName], service: String) -> List[GroupTarget]:
    """The groups of `reached` that have a desired version of `service`, each with it: where a halt is raised."""
    var targets = List[GroupTarget]()
    for i in range(len(reached)):
        var wanted = group_desired(store, reached[i], service)
        if wanted:
            targets.append(GroupTarget(reached[i].copy(), wanted.value().version.copy()))
    return targets^


struct GroupHaltRefused(Copyable, Movable, Writable):
    """Why a halt of a package in its groups was refused: no group has a desired version of it (`invalid_request`), or
    `HaltRefused`."""

    var no_target: Bool
    """No group of those that list the package has a desired version of it."""
    var halt: Optional[HaltRefused]
    """The refusal of the halt, when there was one."""

    def __init__(out self, no_target: Bool, var halt: Optional[HaltRefused]):
        self.no_target = no_target
        self.halt = halt^

    def write_to(self, mut writer: Some[Writer]):
        if self.no_target:
            writer.write("no group has a desired version of the package")
        elif self.halt:
            writer.write(self.halt.value())


def halt_in_groups[
    B: Backend, A: AuditBy
](
    ops: OpsStore[B],
    store: DesiredStore[B],
    reached: List[GroupName],
    service: String,
    by: A,
    reason: String,
) raises GroupHaltRefused -> AuditEntry:
    """Halts `service` in every group of `reached` that has a desired version of it, each at its own, under the fleet's lock
    (the caller's). Answers the first entry. `invalid_request` when no group has one."""
    var targets = halt_targets(store, reached, service)
    if len(targets) == 0:
        raise GroupHaltRefused(True, Optional[HaltRefused]())
    try:
        var done = raise_by_operator_in(ops, service, targets, by, reason)
        return done[0].copy()
    except why:
        raise GroupHaltRefused(False, Optional[HaltRefused](why^))
