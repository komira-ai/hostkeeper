# =============================================================================
# test_conformance_hook.mojo -- the maintenance hook through komira's conformance harness (checks 1 to 3 of the update-hook contract: well-formed ends,
# a second run that ends the same and changes nothing, nothing outside the record), over the real linux and reboot kinds, stage, check and upgrader on a
# fake world of files (testing_conformance).
# =============================================================================
#
# The hook has no rollback, cleanup, kill points, sequences or drain, so checks 4 to 9 of the harness do not apply to it (decision S9: they are about the
# update hooks of services; the hook's own tests cover what it does). The harness runs the hook IN PROCESS through `MaintenanceRunner`.
#
# - test_prepare_cutover_and_verify_each_run_twice_and_touch_nothing_outside_the_record: on a fresh sandbox, prepare, cutover and verify each run twice
#   through `Conformance.twice`: every end is a well-formed report with an exit of the contract, the second run ends the same and leaves the world and
#   the record byte for byte as the first left them, and nothing outside the record is touched; the download marker is in the world after prepare, the
#   install marker after cutover, no reboot was asked. Catches a step that is not idempotent (a second install, a second record write that differs), a
#   report the updater cannot read, or a step that writes outside what it owns.
# - test_the_reboot_path_ends_the_same_on_a_second_run_in_the_same_boot: with an install that leaves a newer kernel, cutover run twice ends 0 both times
#   with reason reboot_under_way, writes the reboot marker the same each time, and the run record holds the reboot under way in the boot it was asked in.
#   Catches a second run in the same boot that installs again or asks for a different reboot, or a cutover that forgets the boot of its reboot.
# - test_a_deferred_prepare_is_a_wellformed_end_without_retry_after: with no free space, prepare ends 75, its last line reads strictly as a report of
#   reason free_space_short with no retry_after_secs, and nothing was downloaded or installed. Catches a deferral that reports as a failure or a halt,
#   or one that downloads before measuring.
# - test_the_harness_refuses_a_hook_that_writes_outside_the_record: a hook whose reboot lands in outside/ makes `twice` of cutover raise a violation
#   of kind wrote_outside; the negative case that shows check 3 can fail. Catches a harness wiring that guards nothing.
# - test_an_unknown_step_word_is_refused_by_the_runner: the runner raises for a step word the hook does not have, naming it. Catches a runner that maps
#   any word to some step.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Outcome, StepReport
from hostkeeper_hook.conformance import Sandbox, ViolationKind
from hostkeeper_hook.step import Step
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.maintenance_record import Kind as RecordKind
from hostkeeper_steps.maintenance_store import MaintenanceStore
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.hook import REASON_REBOOT_UNDER_WAY
from hostkeeper_daemon_maintenance.stage_calls import REASON_SPACE_SHORT
from hostkeeper_daemon_maintenance.testing_conformance import (
    ARCHIVE_MARKER,
    INSTALLED_MARKER,
    MaintenanceFake,
    MaintenanceRunner,
    REBOOT_MARKER,
    WORLD_VAR,
    conformance_over,
    conformance_writing_outside,
)
from hostkeeper_daemon_maintenance.testing_hook import BOOT_A
from hostkeeper_daemon_maintenance.testing_look import scratch
from hostkeeper_daemon_maintenance.testing_tool import args


def _exists(sandbox: Sandbox, file: String) -> Bool:
    return HostRoot.at(sandbox.world()).exists("/" + file)


def test_prepare_cutover_and_verify_each_run_twice_and_touch_nothing_outside_the_record() raises:
    var harness = conformance_over(scratch("conformance-plain"), MaintenanceFake())
    var sandbox = harness.fresh()
    _ = harness.twice(sandbox, Step.PREPARE)
    assert_true(_exists(sandbox, ARCHIVE_MARKER), "prepare downloaded nothing")
    assert_false(_exists(sandbox, INSTALLED_MARKER), "prepare installed")
    _ = harness.twice(sandbox, Step.CUTOVER)
    assert_true(_exists(sandbox, INSTALLED_MARKER), "cutover installed nothing")
    _ = harness.twice(sandbox, Step.VERIFY)
    assert_false(_exists(sandbox, REBOOT_MARKER), "a reboot was asked for with no newer kernel")


def test_the_reboot_path_ends_the_same_on_a_second_run_in_the_same_boot() raises:
    var harness = conformance_over(scratch("conformance-reboot"), MaintenanceFake().with_kernel_update())
    var sandbox = harness.fresh()
    var done = harness.twice(sandbox, Step.CUTOVER)
    assert_equal(done.outcome, Outcome.SUCCESS)
    assert_true(Bool(done.report.reason), "no reason on the reboot's end")
    assert_equal(done.report.reason.value(), REASON_REBOOT_UNDER_WAY)
    assert_true(_exists(sandbox, REBOOT_MARKER), "no reboot was asked")
    var loaded = MaintenanceStore(sandbox.record()).load()
    assert_true(Bool(loaded.record), "the record is gone")
    var record = loaded.record.take()
    var found = False
    for i in range(len(record.kinds)):
        if record.kinds[i].kind == RecordKind(RecordKind.LINUX):
            found = True
            assert_false(record.kinds[i].applied, "applied before the reboot came back")
            assert_true(Bool(record.kinds[i].reboot_under_way), "no reboot under way in the record")
            assert_true(record.kinds[i].reboot_under_way.value() == BootId.uuid("test", BOOT_A))
    assert_true(found, "the record holds no linux kind")


def test_a_deferred_prepare_is_a_wellformed_end_without_retry_after() raises:
    var harness = conformance_over(scratch("conformance-deferred"), MaintenanceFake().with_free_bytes(0))
    var sandbox = harness.fresh()
    var run = harness.exec_at(sandbox, Step.PREPARE, 0)
    assert_true(Bool(run.code) and run.code.value() == 75, "not a deferral")
    var report = StepReport.from_stdout(run.stdout)
    assert_true(Bool(report.reason), "a deferral with no reason")
    assert_equal(report.reason.value(), REASON_SPACE_SHORT)
    assert_false(Bool(report.retry_after_secs), "a retry_after_secs the hook does not know")
    assert_false(_exists(sandbox, ARCHIVE_MARKER), "downloaded on a full disk")
    assert_false(_exists(sandbox, INSTALLED_MARKER), "installed on a full disk")


def test_the_harness_refuses_a_hook_that_writes_outside_the_record() raises:
    var harness = conformance_writing_outside(scratch("conformance-outside"), MaintenanceFake().with_kernel_update())
    var sandbox = harness.fresh()
    var kind = ViolationKind.WROTE_OUTSIDE
    var refused = False
    try:
        _ = harness.twice(sandbox, Step.CUTOVER)
    except violation:
        refused = violation.kind == kind
    assert_true(refused, "the harness let a hook write in outside/")


def test_an_unknown_step_word_is_refused_by_the_runner() raises:
    var base = scratch("conformance-unknown-word")
    var runner = MaintenanceRunner()
    var env = List[String]()
    env.append(WORLD_VAR + "=" + base)
    var why = String()
    try:
        _ = runner.run("maintenance-hook", args("frobnicate", "--params", base + "/none"), env, base)
    except e:
        why = String(e)
    assert_true("frobnicate" in why, why)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
