# =============================================================================
# test_report_enums.mojo -- the nine enum mappers of the operator's report: every wire value to its proto value.
# =============================================================================
#
# Proves, for each mapper of `report_enums` (the port of lines 685-796 of crates/hostkeeper-coordinator/src/grpc/report.rs: `health`,
# `service_health`, `outcome`, `phase`, `failure_class`, `commit_state`, `gate_reason` with `gate_of` and `skip_of`, `membership`),
# that every value the coordinator holds maps to the proto value of the same name, and that the value with no spelling maps to the
# one the Rust gives it.
#
# Ports (grpc/tests/report.rs): every_membership_maps_to_its_proto_name, every_rollout_hold_maps_to_its_proto_gate_reason,
# every_commit_state_maps_to_its_proto_name, every_outcome_phase_and_class_maps_to_its_proto_name. The Rust tests drive each mapper
# through `status`; these call the mapper itself (the through-`status` rows are in test_report_status).
# New: the health mappers, the silent service health, the absent membership, the absent hold.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent import CommitState as ProtoCommit
from hostkeeper_proto.agent import FailureClass as ProtoClass
from hostkeeper_proto.agent import FailurePhase as ProtoPhase
from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Outcome as ProtoOutcome
from hostkeeper_proto.operator import GateReason as G
from hostkeeper_proto.operator import Membership as ProtoMembership
from hostkeeper_wire import Class, CommitState, Health, Outcome, Phase

from hostkeeper_decide.decide_types import Gate, Skip, Why

from hostkeeper_coordinator_fleet.membership import Membership

from hostkeeper_coordinator_api.report_enums import (
    commit_state,
    failure_class,
    gate_of,
    gate_reason,
    health,
    membership,
    outcome,
    phase,
    service_health,
    skip_of,
)


def test_every_membership_maps_to_its_proto_name() raises:
    """Proves: each membership maps to its proto name, and no membership at all is present."""
    assert_equal(membership(Optional[Membership](Membership.EXCLUDED)).value, ProtoMembership.MEMBERSHIP_EXCLUDED)
    assert_equal(membership(Optional[Membership](Membership.NOT_SELECTED)).value, ProtoMembership.MEMBERSHIP_NOT_SELECTED)
    assert_equal(membership(Optional[Membership](Membership.DOWN)).value, ProtoMembership.MEMBERSHIP_DOWN)
    assert_equal(membership(Optional[Membership](Membership.ABSENT)).value, ProtoMembership.MEMBERSHIP_ABSENT)
    assert_equal(membership(Optional[Membership](Membership.PRESENT)).value, ProtoMembership.MEMBERSHIP_PRESENT)
    assert_equal(membership(Optional[Membership](Membership.MISSING)).value, ProtoMembership.MEMBERSHIP_MISSING)
    assert_equal(membership(Optional[Membership](Membership.UNMANAGED)).value, ProtoMembership.MEMBERSHIP_UNMANAGED)
    assert_equal(membership(Optional[Membership]()).value, ProtoMembership.MEMBERSHIP_PRESENT)


def _gate(closed: Gate, want: Int) raises:
    assert_equal(gate_reason(Optional[Why](Why.gate(closed))).value, want)
    assert_equal(gate_of(closed).value, want)


def _skip(skipped: Skip, want: Int) raises:
    assert_equal(gate_reason(Optional[Why](Why.skip(skipped))).value, want)
    assert_equal(skip_of(skipped).value, want)


def test_every_rollout_hold_maps_to_its_proto_gate_reason() raises:
    """Proves: each closed gate and each skip maps to its proto gate reason, the floor gate and the skips with no spelling are unspecified, and no hold is none."""
    _gate(Gate.HALTED, G.GATE_REASON_HALTED)
    _gate(Gate.HALTED_HERE, G.GATE_REASON_HALTED_HERE)
    _gate(Gate.STALE_HALT_HERE, G.GATE_REASON_STALE_HALT_HERE)
    _gate(Gate.HELD, G.GATE_REASON_HELD)
    _gate(Gate.BAD, G.GATE_REASON_BAD)
    _gate(Gate.BELOW_MIN_VERSION, G.GATE_REASON_UNSPECIFIED)
    _gate(Gate.UPDATING, G.GATE_REASON_UPDATING)
    _gate(Gate.CORDONED_FOR_REPAIR, G.GATE_REASON_CORDONED_FOR_REPAIR)
    _gate(Gate.BUSY_ELSEWHERE, G.GATE_REASON_BUSY_ELSEWHERE)
    _gate(Gate.NO_SLOT, G.GATE_REASON_NO_SLOT)
    _gate(Gate.QUIET, G.GATE_REASON_QUIET)
    _gate(Gate.CANARY_WAIT, G.GATE_REASON_CANARY_WAIT)
    _gate(Gate.BAKING, G.GATE_REASON_BAKING)
    _gate(Gate.PAUSED, G.GATE_REASON_PAUSED)
    _gate(Gate.ADVANCE_WAIT, G.GATE_REASON_ADVANCE_WAIT)
    _gate(Gate.STAGE_FAILED, G.GATE_REASON_STAGE_FAILED)
    _gate(Gate.STAGE_WAIT, G.GATE_REASON_STAGE_WAIT)
    _gate(Gate.BELOW_MIN_UP, G.GATE_REASON_BELOW_MIN_UP)
    _gate(Gate.ROLLOUT_ELSEWHERE, G.GATE_REASON_ROLLOUT_ELSEWHERE)
    _gate(Gate.INSTALL_ORDER, G.GATE_REASON_INSTALL_ORDER)
    _gate(Gate.UNINSTALL_ORDER, G.GATE_REASON_UNINSTALL_ORDER)
    _gate(Gate.MOVING, G.GATE_REASON_MOVING)
    _skip(Skip.NO_DESIRED, G.GATE_REASON_NO_DESIRED)
    _skip(Skip.NOT_A_MEMBER, G.GATE_REASON_NOT_A_MEMBER)
    _skip(Skip.UP_TO_DATE, G.GATE_REASON_UP_TO_DATE)
    _skip(Skip.FAILED_HERE, G.GATE_REASON_FAILED_HERE)
    _skip(Skip.DEFERRED, G.GATE_REASON_DEFERRED)
    _skip(Skip.UNSUPPORTED, G.GATE_REASON_UNSPECIFIED)
    _skip(Skip.NO_DIGEST, G.GATE_REASON_UNSPECIFIED)
    _skip(Skip.NO_PACKAGE_FOR_PLATFORM, G.GATE_REASON_NO_PACKAGE_FOR_PLATFORM)
    _skip(Skip.NO_TARGET, G.GATE_REASON_NO_TARGET)
    _skip(Skip.NO_BUILD_FOR_HOST, G.GATE_REASON_NO_BUILD_FOR_HOST)
    _skip(Skip.INSTALLER_DROPPED, G.GATE_REASON_INSTALLER_DROPPED)
    assert_equal(gate_reason(Optional[Why]()).value, G.GATE_REASON_NONE)


def test_every_commit_state_maps_to_its_proto_name() raises:
    """Proves: no commit state is unspecified, uncommitted and committed map to their own proto names."""
    assert_equal(commit_state(Optional[CommitState]()).value, ProtoCommit.COMMIT_STATE_UNSPECIFIED)
    assert_equal(commit_state(Optional[CommitState](CommitState.UNCOMMITTED)).value, ProtoCommit.COMMIT_STATE_UNCOMMITTED)
    assert_equal(commit_state(Optional[CommitState](CommitState.COMMITTED)).value, ProtoCommit.COMMIT_STATE_COMMITTED)


def test_every_outcome_phase_and_class_maps_to_its_proto_name() raises:
    """Proves: each outcome, each phase and each class maps to its proto name, and no phase and no class are unspecified."""
    assert_equal(outcome(Outcome.SUCCEEDED).value, ProtoOutcome.OUTCOME_SUCCEEDED)
    assert_equal(outcome(Outcome.FAILED).value, ProtoOutcome.OUTCOME_FAILED)
    assert_equal(phase(Optional[Phase]()).value, ProtoPhase.FAILURE_PHASE_UNSPECIFIED)
    assert_equal(phase(Optional[Phase](Phase.BEFORE_COMMIT)).value, ProtoPhase.FAILURE_PHASE_BEFORE_COMMIT)
    assert_equal(phase(Optional[Phase](Phase.GATE_RELEASE)).value, ProtoPhase.FAILURE_PHASE_GATE_RELEASE)
    assert_equal(phase(Optional[Phase](Phase.GATE_ENVIRONMENT)).value, ProtoPhase.FAILURE_PHASE_GATE_ENVIRONMENT)
    assert_equal(phase(Optional[Phase](Phase.AFTER_COMMIT)).value, ProtoPhase.FAILURE_PHASE_AFTER_COMMIT)
    assert_equal(phase(Optional[Phase](Phase.HALT)).value, ProtoPhase.FAILURE_PHASE_HALT)
    assert_equal(failure_class(Optional[Class]()).value, ProtoClass.FAILURE_CLASS_UNSPECIFIED)
    assert_equal(failure_class(Optional[Class](Class.RELEASE)).value, ProtoClass.FAILURE_CLASS_RELEASE)
    assert_equal(failure_class(Optional[Class](Class.ENVIRONMENT)).value, ProtoClass.FAILURE_CLASS_ENVIRONMENT)


def test_health_maps_each_reported_health_to_its_proto_name() raises:
    """Proves: a host's reported health maps healthy, unhealthy and absent to their own proto names."""
    assert_equal(health(Health.HEALTHY).value, ProtoHealth.HEALTH_HEALTHY)
    assert_equal(health(Health.UNHEALTHY).value, ProtoHealth.HEALTH_UNHEALTHY)
    assert_equal(health(Health.ABSENT).value, ProtoHealth.HEALTH_ABSENT)


def test_a_service_of_a_silent_host_is_silent_whatever_it_reported() raises:
    """Proves: the health of a service on a live host is what it reported, and on a host that is not live it is silent."""
    assert_equal(service_health(True, Health.HEALTHY).value, ProtoHealth.HEALTH_HEALTHY)
    assert_equal(service_health(True, Health.UNHEALTHY).value, ProtoHealth.HEALTH_UNHEALTHY)
    assert_equal(service_health(True, Health.ABSENT).value, ProtoHealth.HEALTH_ABSENT)
    assert_equal(service_health(False, Health.HEALTHY).value, ProtoHealth.HEALTH_SILENT)
    assert_equal(service_health(False, Health.UNHEALTHY).value, ProtoHealth.HEALTH_SILENT)
    assert_equal(service_health(False, Health.ABSENT).value, ProtoHealth.HEALTH_SILENT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
