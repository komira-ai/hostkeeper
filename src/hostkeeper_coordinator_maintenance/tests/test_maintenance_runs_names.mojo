# =============================================================================
# test_maintenance_runs_names.mojo -- the proto values of the run enums and where a step stands (maintenance_runs.mojo).
# =============================================================================
#
# Ports the proto halves and the steps of crates/hostkeeper-coordinator/src/maintenance_runs_tests.rs: kind_names_and_proto,
# step_names_and_proto, skip_names_and_proto and step_in_turn_and_may_start. The name, `parse` and JSON halves of the first
# three were ported by step H8 (hostkeeper_coordinator_store/tests/test_types_maintenance.mojo), as were minimal_run_json,
# full_run_json, sample_round_trips_and_covers and unknown_keys_are_refused. Not ported: none.
# New: act_names_and_proto (the `Act` enum has a proto value too), a_proto_kind_reads_back_as_its_kind (the inverse map).
# Differences: `Kind::ALL` is `Kind.all()`; `step.in_turn()` is the fleet's `step_in_turn`, which the marks also read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceSkip

from hostkeeper_coordinator_fleet.bridge import step_in_turn

from hostkeeper_coordinator_store.maintenance_runs import Act, Kind, Skip, Step

from hostkeeper_coordinator_maintenance.maintenance_runs import (
    act_proto,
    kind_from_proto,
    kind_proto,
    skip_proto,
    step_may_start,
    step_proto,
)


# Proves: every kind stands for its proto kind, in the order `Kind.all()` gives, and a kind's name is the proto's without the
# prefix. Catches: a kind mapped to its neighbour's proto value.
def test_kind_names_and_proto() raises:
    var want: List[Int] = [
        MaintenanceKind.MAINTENANCE_KIND_MACOS,
        MaintenanceKind.MAINTENANCE_KIND_XCODE,
        MaintenanceKind.MAINTENANCE_KIND_LINUX,
        MaintenanceKind.MAINTENANCE_KIND_REBOOT,
        MaintenanceKind.MAINTENANCE_KIND_PROBE,
        MaintenanceKind.MAINTENANCE_KIND_REPAIR,
    ]
    var names: List[String] = ["macos", "xcode", "linux", "reboot", "probe", "repair"]
    var all = Kind.all()
    assert_equal(len(all), len(want))
    for i in range(len(all)):
        assert_equal(all[i].as_str(), names[i])
        assert_equal(kind_proto(all[i]).value, want[i])
        assert_equal(MaintenanceKind(want[i]).json_name(), "MAINTENANCE_KIND_" + names[i].upper())


# Proves: a proto kind reads back as the kind it stands for, and the value the proto leaves unspecified, and one past the
# last, are no kind. Catches: a kind read from a value the schema does not define.
def test_a_proto_kind_reads_back_as_its_kind() raises:
    var all = Kind.all()
    for i in range(len(all)):
        var back = kind_from_proto(kind_proto(all[i]))
        assert_true(back)
        assert_true(back.value() == all[i])
    assert_false(Bool(kind_from_proto(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_UNSPECIFIED))))
    assert_false(Bool(kind_from_proto(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REPAIR + 1))))
    assert_false(Bool(kind_from_proto(MaintenanceKind(-1))))


# Proves: every step stands for its proto step, in the order `Step.all()` gives. Catches: a step mapped to its neighbour's
# proto value.
def test_step_names_and_proto() raises:
    var want: List[Int] = [
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_WAITING,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_STAGING,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_DRAINING,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_APPLYING,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_REBOOTING,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_CHECKING,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_PUTTING_BACK,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_DONE,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_DEFERRED,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_HALTED,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_BACK,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_NOT_REACHED,
        MaintenanceHostStep.MAINTENANCE_HOST_STEP_SKIPPED,
    ]
    var all = Step.all()
    assert_equal(len(all), len(want))
    for i in range(len(all)):
        assert_equal(step_proto(all[i]).value, want[i])
        assert_equal(
            MaintenanceHostStep(want[i]).json_name(), "MAINTENANCE_HOST_STEP_" + all[i].as_str().upper()
        )


# Proves: every skip reason stands for its proto value, in the order `Skip.all()` gives. Catches: a reason mapped to its
# neighbour's proto value (the proto has two values the reasons do not, so the numbers are not the reasons' places).
def test_skip_names_and_proto() raises:
    var want: List[Int] = [
        MaintenanceSkip.MAINTENANCE_SKIP_NO_MAINTENANCE_V1,
        MaintenanceSkip.MAINTENANCE_SKIP_HELD,
        MaintenanceSkip.MAINTENANCE_SKIP_EXCLUDED,
        MaintenanceSkip.MAINTENANCE_SKIP_MDM_CONFLICT,
        MaintenanceSkip.MAINTENANCE_SKIP_NO_UPDATE_ACCOUNT,
        MaintenanceSkip.MAINTENANCE_SKIP_FILEVAULT_NOT_READY,
    ]
    var all = Skip.all()
    assert_equal(len(all), len(want))
    for i in range(len(all)):
        assert_equal(skip_proto(all[i]).value, want[i])
        assert_equal(MaintenanceSkip(want[i]).json_name(), "MAINTENANCE_SKIP_" + all[i].as_str().upper())


# Proves: an act an operator queues stands for its proto action: `retry` and `put_back`, neither `run`. Catches: a retry sent
# to a daemon as a first run.
def test_act_names_and_proto() raises:
    assert_equal(act_proto(Act.RETRY).value, MaintainAction.MAINTAIN_ACTION_RETRY)
    assert_equal(act_proto(Act.PUT_BACK).value, MaintainAction.MAINTAIN_ACTION_PUT_BACK)


# Proves: a step is in its turn from staging to putting back and while halted or not back, and at no other step; only waiting
# and deferred may still start, and no step is both. Catches: a halted host that leaves its turn, or a deferred host that is
# counted in one.
def test_step_in_turn_and_may_start() raises:
    var all = Step.all()
    for i in range(len(all)):
        var step = all[i]
        var in_turn = (
            step == Step.STAGING
            or step == Step.DRAINING
            or step == Step.APPLYING
            or step == Step.REBOOTING
            or step == Step.CHECKING
            or step == Step.PUTTING_BACK
            or step == Step.HALTED
            or step == Step.NOT_BACK
        )
        assert_equal(step_in_turn(step), in_turn, step.as_str())
        var may_start = step == Step.WAITING or step == Step.DEFERRED
        assert_equal(step_may_start(step), may_start, step.as_str())
        assert_false(step_in_turn(step) and step_may_start(step), step.as_str())
    assert_false(step_in_turn(Step.DONE) or step_may_start(Step.DONE))
    assert_false(step_in_turn(Step.NOT_REACHED) or step_may_start(Step.NOT_REACHED))
    assert_false(step_in_turn(Step.SKIPPED) or step_may_start(Step.SKIPPED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
