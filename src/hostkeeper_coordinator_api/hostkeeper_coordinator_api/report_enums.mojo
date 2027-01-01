# =============================================================================
# report_enums.mojo -- the enums of the operator's report: a wire or decision value as the proto names it.
# =============================================================================
#
# The port of lines 685-796 of crates/hostkeeper-coordinator/src/grpc/report.rs: `service_health`, `health`, `outcome`, `phase`,
# `class`, `commit_state`, `gate_reason` with `gate_of` and `skip_of`, and `membership`. The mapping decides almost nothing: one
# word is the report's own (a service's health in the view of a host that is not live is `HEALTH_SILENT`), a gate or a skip the
# proto has no spelling for (`below_min_version`, `unsupported`, `no_digest`) is `GATE_REASON_UNSPECIFIED`, and no membership at all
# is `MEMBERSHIP_PRESENT`.
#
# Differences from the Rust: `class` is `failure_class` (a Mojo module has no use for the keyword's neighbour), and each mapper
# answers the proto enum struct of `hostkeeper_proto`.
# =============================================================================

from hostkeeper_proto.agent import CommitState as ProtoCommit
from hostkeeper_proto.agent import FailureClass as ProtoClass
from hostkeeper_proto.agent import FailurePhase as ProtoPhase
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Outcome as ProtoOutcome
from hostkeeper_proto.operator import GateReason
from hostkeeper_proto.operator import Membership as ProtoMembership
from hostkeeper_wire import Class, CommitState, Health, Outcome, Phase

from hostkeeper_decide.decide_types import Gate, Skip, Why

from hostkeeper_coordinator_fleet.membership import Membership


def health(reported: Health) -> ProtoHealth:
    """A health by its name."""
    if reported == Health.HEALTHY:
        return ProtoHealth(ProtoHealth.HEALTH_HEALTHY)
    if reported == Health.UNHEALTHY:
        return ProtoHealth(ProtoHealth.HEALTH_UNHEALTHY)
    return ProtoHealth(ProtoHealth.HEALTH_ABSENT)


def service_health(live: Bool, reported: Health) -> ProtoHealth:
    """The health a service's view says: what the host last reported while the host is live, and silent once it is not,
    whatever it last reported, since a report that old says nothing of the service now."""
    if live:
        return health(reported)
    return ProtoHealth(ProtoHealth.HEALTH_SILENT)


def outcome(ended: Outcome) -> ProtoOutcome:
    """How an update ended, by name."""
    if ended == Outcome.SUCCEEDED:
        return ProtoOutcome(ProtoOutcome.OUTCOME_SUCCEEDED)
    return ProtoOutcome(ProtoOutcome.OUTCOME_FAILED)


def phase(where: Optional[Phase]) -> ProtoPhase:
    """Where a failure happened; unspecified when the host did not say."""
    if not where:
        return ProtoPhase(ProtoPhase.FAILURE_PHASE_UNSPECIFIED)
    var at = where.value()
    if at == Phase.BEFORE_COMMIT:
        return ProtoPhase(ProtoPhase.FAILURE_PHASE_BEFORE_COMMIT)
    if at == Phase.GATE_RELEASE:
        return ProtoPhase(ProtoPhase.FAILURE_PHASE_GATE_RELEASE)
    if at == Phase.GATE_ENVIRONMENT:
        return ProtoPhase(ProtoPhase.FAILURE_PHASE_GATE_ENVIRONMENT)
    if at == Phase.AFTER_COMMIT:
        return ProtoPhase(ProtoPhase.FAILURE_PHASE_AFTER_COMMIT)
    return ProtoPhase(ProtoPhase.FAILURE_PHASE_HALT)


def failure_class(blamed: Optional[Class]) -> ProtoClass:
    """Whom a failure is blamed on; unspecified when the host did not say."""
    if not blamed:
        return ProtoClass(ProtoClass.FAILURE_CLASS_UNSPECIFIED)
    if blamed.value() == Class.RELEASE:
        return ProtoClass(ProtoClass.FAILURE_CLASS_RELEASE)
    return ProtoClass(ProtoClass.FAILURE_CLASS_ENVIRONMENT)


def commit_state(state: Optional[CommitState]) -> ProtoCommit:
    """Whether the running update is past the commit point; unspecified when the host did not say."""
    if not state:
        return ProtoCommit(ProtoCommit.COMMIT_STATE_UNSPECIFIED)
    if state.value() == CommitState.UNCOMMITTED:
        return ProtoCommit(ProtoCommit.COMMIT_STATE_UNCOMMITTED)
    return ProtoCommit(ProtoCommit.COMMIT_STATE_COMMITTED)


def gate_of(closed: Gate) -> GateReason:
    """A closed gate by name; the gate the proto has no spelling for is unspecified."""
    if closed == Gate.HALTED:
        return GateReason(GateReason.GATE_REASON_HALTED)
    if closed == Gate.HALTED_HERE:
        return GateReason(GateReason.GATE_REASON_HALTED_HERE)
    if closed == Gate.STALE_HALT_HERE:
        return GateReason(GateReason.GATE_REASON_STALE_HALT_HERE)
    if closed == Gate.HELD:
        return GateReason(GateReason.GATE_REASON_HELD)
    if closed == Gate.BAD:
        return GateReason(GateReason.GATE_REASON_BAD)
    if closed == Gate.BELOW_MIN_VERSION:
        return GateReason(GateReason.GATE_REASON_UNSPECIFIED)
    if closed == Gate.UPDATING:
        return GateReason(GateReason.GATE_REASON_UPDATING)
    if closed == Gate.CORDONED_FOR_REPAIR:
        return GateReason(GateReason.GATE_REASON_CORDONED_FOR_REPAIR)
    if closed == Gate.BUSY_ELSEWHERE:
        return GateReason(GateReason.GATE_REASON_BUSY_ELSEWHERE)
    if closed == Gate.NO_SLOT:
        return GateReason(GateReason.GATE_REASON_NO_SLOT)
    if closed == Gate.QUIET:
        return GateReason(GateReason.GATE_REASON_QUIET)
    if closed == Gate.CANARY_WAIT:
        return GateReason(GateReason.GATE_REASON_CANARY_WAIT)
    if closed == Gate.BAKING:
        return GateReason(GateReason.GATE_REASON_BAKING)
    if closed == Gate.PAUSED:
        return GateReason(GateReason.GATE_REASON_PAUSED)
    if closed == Gate.ADVANCE_WAIT:
        return GateReason(GateReason.GATE_REASON_ADVANCE_WAIT)
    if closed == Gate.STAGE_FAILED:
        return GateReason(GateReason.GATE_REASON_STAGE_FAILED)
    if closed == Gate.STAGE_WAIT:
        return GateReason(GateReason.GATE_REASON_STAGE_WAIT)
    if closed == Gate.BELOW_MIN_UP:
        return GateReason(GateReason.GATE_REASON_BELOW_MIN_UP)
    if closed == Gate.ROLLOUT_ELSEWHERE:
        return GateReason(GateReason.GATE_REASON_ROLLOUT_ELSEWHERE)
    if closed == Gate.INSTALL_ORDER:
        return GateReason(GateReason.GATE_REASON_INSTALL_ORDER)
    if closed == Gate.UNINSTALL_ORDER:
        return GateReason(GateReason.GATE_REASON_UNINSTALL_ORDER)
    if closed == Gate.MOVING:
        return GateReason(GateReason.GATE_REASON_MOVING)
    return GateReason(GateReason.GATE_REASON_UNSPECIFIED)


def skip_of(skipped: Skip) -> GateReason:
    """A question that does not apply, by name; the skips the proto has no spelling for are unspecified."""
    if skipped == Skip.NO_DESIRED:
        return GateReason(GateReason.GATE_REASON_NO_DESIRED)
    if skipped == Skip.NOT_A_MEMBER:
        return GateReason(GateReason.GATE_REASON_NOT_A_MEMBER)
    if skipped == Skip.UP_TO_DATE:
        return GateReason(GateReason.GATE_REASON_UP_TO_DATE)
    if skipped == Skip.FAILED_HERE:
        return GateReason(GateReason.GATE_REASON_FAILED_HERE)
    if skipped == Skip.DEFERRED:
        return GateReason(GateReason.GATE_REASON_DEFERRED)
    if skipped == Skip.NO_PACKAGE_FOR_PLATFORM:
        return GateReason(GateReason.GATE_REASON_NO_PACKAGE_FOR_PLATFORM)
    if skipped == Skip.NO_TARGET:
        return GateReason(GateReason.GATE_REASON_NO_TARGET)
    if skipped == Skip.NO_BUILD_FOR_HOST:
        return GateReason(GateReason.GATE_REASON_NO_BUILD_FOR_HOST)
    if skipped == Skip.INSTALLER_DROPPED:
        return GateReason(GateReason.GATE_REASON_INSTALLER_DROPPED)
    return GateReason(GateReason.GATE_REASON_UNSPECIFIED)


def gate_reason(hold: Optional[Why]) -> GateReason:
    """Why the rollout gate holds a host back: none when nothing does."""
    if not hold:
        return GateReason(GateReason.GATE_REASON_NONE)
    var why = hold.value().copy()
    if why.is_gate:
        return gate_of(why.closed)
    return skip_of(why.skipped)


def membership(member: Optional[Membership]) -> ProtoMembership:
    """Whether the service counts a host: present for a host the service's members list does not name."""
    if not member:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_PRESENT)
    var held = member.value()
    if held == Membership.EXCLUDED:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_EXCLUDED)
    if held == Membership.NOT_SELECTED:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_NOT_SELECTED)
    if held == Membership.DOWN:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_DOWN)
    if held == Membership.ABSENT:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_ABSENT)
    if held == Membership.MISSING:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_MISSING)
    if held == Membership.UNMANAGED:
        return ProtoMembership(ProtoMembership.MEMBERSHIP_UNMANAGED)
    return ProtoMembership(ProtoMembership.MEMBERSHIP_PRESENT)


def why_named(text: Optional[String]) -> Optional[Why]:
    """The hold a status names by its snake case spelling (`no_slot`, `up_to_date`): the status keeps the spelling, the report
    maps the hold. None for no spelling and for one that is neither a gate nor a skip."""
    if not text:
        return Optional[Why]()
    var spelled = text.value()
    for i in range(Gate.COUNT):
        var closed = Gate(i)
        if String(closed.as_str()) == spelled:
            return Optional[Why](Why.gate(closed))
    for i in range(Skip.COUNT):
        var skipped = Skip(i)
        if String(skipped.as_str()) == spelled:
            return Optional[Why](Why.skip(skipped))
    return Optional[Why]()
