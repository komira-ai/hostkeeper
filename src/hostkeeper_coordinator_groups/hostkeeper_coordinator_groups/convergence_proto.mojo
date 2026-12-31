# =============================================================================
# convergence_proto.mojo -- a convergence as `hostkeeper.operator.v1` says it.
# =============================================================================
#
# The port of `convergence` of crates/hostkeeper-coordinator/src/grpc/report.rs and the helpers it uses (`count`,
# `convergence_state`, `role_counts`, `host_counts`, `halt_note`): the convergence report mapped field by field to the message
# `HostGroups.Get` answers for each package of a group. It names no write record and no force: the convergence report holds
# neither. The rest of report.rs (the status, the hosts) is the gRPC adapter, a later step (H11), which uses this function.
# =============================================================================

from hostkeeper_proto.operator import Convergence as ProtoConvergence
from hostkeeper_proto.agent import UpdateResult
from hostkeeper_proto.operator import ConvergenceState, ForceRecord, HaltRecord, WriteRecord
from hostkeeper_proto.operator import HostCounts as ProtoHostCounts
from hostkeeper_proto.operator import RoleCounts as ProtoRoleCounts

from hostkeeper_coordinator_fleet.converge_types import Convergence, HaltNote, HostCounts, PickCounts, RoleCounts, State


def count(n: Int) -> UInt32:
    """A count as the proto's `uint32`: the number itself, or the largest `uint32` when it does not fit."""
    if n < 0:
        return 0
    if n > 4294967295:
        return UInt32(4294967295)
    return UInt32(n)


def convergence_state(state: State) -> ConvergenceState:
    """The state as the proto names it."""
    if state == State.CONVERGED:
        return ConvergenceState(ConvergenceState.CONVERGENCE_STATE_CONVERGED)
    if state == State.BLOCKED:
        return ConvergenceState(ConvergenceState.CONVERGENCE_STATE_BLOCKED)
    if state == State.HALTED:
        return ConvergenceState(ConvergenceState.CONVERGENCE_STATE_HALTED)
    return ConvergenceState(ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS)


def role_counts(counts: RoleCounts) -> ProtoRoleCounts:
    """The hosts of one role by where they stand. The proto's `pinned` count has no source."""
    return ProtoRoleCounts(
        counts.role.copy(),
        count(counts.at_desired),
        count(counts.updating),
        count(counts.failed),
        count(counts.down),
        0,
    )


def host_counts(counts: Optional[HostCounts], picks: Optional[PickCounts]) -> Optional[ProtoHostCounts]:
    """The hosts a service does not count, by why, with the picks of a version set with targets; none when there are
    neither."""
    if not counts and not picks:
        return Optional[ProtoHostCounts]()
    var held = HostCounts.none()
    if counts:
        held = counts.value().copy()
    var chosen = PickCounts()
    if picks:
        chosen = picks.value().copy()
    return Optional[ProtoHostCounts](
        ProtoHostCounts(
            count(held.missing),
            count(held.absent),
            count(held.excluded),
            count(held.unmanaged),
            count(held.deferred),
            count(chosen.picked),
            count(chosen.no_target),
            count(chosen.no_build_for_host),
            count(chosen.installer_dropped),
        )
    )


def halt_note(halt: HaltNote) -> HaltRecord:
    """The halt a convergence names. It carries no report: the convergence keeps the host, the check and the version only."""
    return HaltRecord(halt.node_id.copy(), halt.check.copy(), halt.target.as_str(), Optional[UpdateResult](), String())


def convergence_proto(found: Convergence) -> ProtoConvergence:
    """The convergence as `Releases.Converge` answers it. It names no write record and no force: the convergence report holds
    neither, and `Converge` adds the write record of the desired-state store while the status adds the force."""
    var desired = Optional[String]()
    if found.desired:
        desired = Optional[String](found.desired.value().as_str())
    var roles = List[ProtoRoleCounts]()
    for i in range(len(found.roles)):
        roles.append(role_counts(found.roles[i]))
    var halt = Optional[HaltRecord]()
    if found.halt:
        halt = Optional[HaltRecord](halt_note(found.halt.value()))
    var dropped = List[String]()
    if found.picks:
        dropped = found.picks.value().dropped.copy()
    return ProtoConvergence(
        desired^,
        found.quiet,
        convergence_state(found.state),
        roles^,
        halt^,
        host_counts(found.hosts, found.picks),
        found.commit.copy(),
        Optional[WriteRecord](),
        Optional[ForceRecord](),
        dropped^,
        found.in_repair.copy(),
    )
