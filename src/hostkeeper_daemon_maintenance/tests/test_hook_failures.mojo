# =============================================================================
# test_hook_failures.mojo -- the maintenance hook's failures over fakes: a run record that cannot be read or written, a boot id
# that cannot be read, a reboot that cannot be asked for, a kind that did not take after its reboot, a kind with no work, and
# parameters that cannot be read.
# =============================================================================
#
# The port of the seven tests of crates/hostkeeper-daemon/tests/maintenance_hook_failures.rs. Each says why, and none goes on to a
# later kind or a reboot. The unreadable boot id is `FakeBootId.set("")` (`BootId.uuid` refuses empty text with `BootIdError.EMPTY`).
#
# Tests:
#   test_no_reboot_is_asked_for_when_the_record_fails -- with the stand-in record a kind that needs a reboot fails
#       `run_record_failed` and the reboot is never asked for; a record that cannot be read fails every step that reads it before
#       any kind runs. Catches a reboot asked for with no record of it, which the next boot would read as a kind never installed.
#   test_an_unreadable_boot_id_fails_before_the_record_or_the_reboot -- a boot id that cannot be read fails `boot_id_unreadable`
#       before the record is written or the reboot asked, when a kind first needs its reboot and when a later cutover looks for
#       the reboot's end. Catches a reboot recorded under an empty boot id.
#   test_a_reboot_that_fails_is_the_steps_failure -- a reboot that cannot be asked for fails `reboot_failed` with the rebooter's
#       error, after the record of the reboot under way. Catches a failed reboot reported as under way.
#   test_a_kind_that_did_not_take_after_its_reboot_is_not_recorded_applied -- after the reboot a kind whose new version cannot be
#       read fails with the kind's reason, is not recorded applied, and the next kind is not run. Catches a kind recorded applied
#       when the reboot came back on the old version.
#   test_a_kind_without_work_fails_unsupported_kind_in_every_step -- a kind the registry holds no work for fails `unsupported_kind`
#       naming the kind in prepare, cutover, verify and the cutover that follows a reboot, before any kind runs. Catches a kind of
#       the order silently passed over, so the run reports done with nothing applied.
#   test_unreadable_parameters_fail_and_run_nothing -- parameters whose source cannot be read fail `params_invalid`, saying so, with
#       the report line and its newline as the whole of standard output, and run no kind. Catches a read error taken as empty
#       parameters.
#   test_a_record_that_cannot_record_a_kind_applied_fails_the_cutover -- a record that cannot record a kind applied fails the
#       cutover `run_record_failed` with the record's words at each place a kind is recorded applied: after a cutover, after the
#       reboot it needed, and for a `reboot` kind after a finished reboot; no later kind runs. Catches a kind run on past a write
#       that did not reach the record, so that the next cutover installs it again.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.hook import (
    REASON_BOOT_ID_UNREADABLE,
    REASON_REBOOT_FAILED,
    REASON_RUN_RECORD_FAILED,
    HookStep,
    run_step,
)
from hostkeeper_daemon_maintenance.hook_input import BytesInput
from hostkeeper_daemon_maintenance.hook_kind import KindError, REASON_UNSUPPORTED_KIND
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import KindState, RecordError, Unwired
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    BOOT_B,
    BrokenInput,
    Effects,
    FakeKind,
    LineEnd,
    failed,
    fakes,
    host_of,
    log_of,
    params,
    rebooting,
    wires,
)
from hostkeeper_steps.clock import BootId


def _boot(text: String) raises -> BootId:
    return BootId.uuid("the test's boot id", text)


def test_no_reboot_is_asked_for_when_the_record_fails() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.rebooting(Kind.macos(), "26.2", effects)))
    var unwired = host.ports_with_record(Unwired())
    var ending = run_step(HookStep.cutover(), params(wires(Kind.macos())), unwired)
    assert_equal(LineEnd(ending.outcome, ending.line()), failed(REASON_RUN_RECORD_FAILED, "this host keeps no run record yet"))
    assert_equal(host.effects_taken(), log_of("macos cutover"))

    host.record.fail_with(RecordError.failed("the record's file is not a record"))
    var expected = failed(REASON_RUN_RECORD_FAILED, "the run record failed: the record's file is not a record")
    assert_equal(host.run(HookStep.cutover(), wires(Kind.macos())), expected)
    assert_equal(host.run(HookStep.verify(), wires(Kind.macos())), expected)
    assert_equal(host.effects_taken(), List[String]())


def test_an_unreadable_boot_id_fails_before_the_record_or_the_reboot() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.rebooting(Kind.linux(), "6.8.0-60", effects)))
    host.boot.set("")
    var expected = failed(REASON_BOOT_ID_UNREADABLE, "the boot id read from the test's boot id is empty")
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), expected)
    assert_equal(host.effects_taken(), log_of("linux cutover"))
    host.record.set(Kind.linux(), KindState.reboot_under_way(_boot(BOOT_A)))
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), expected)
    assert_equal(host.effects_taken(), List[String]())


def test_a_reboot_that_fails_is_the_steps_failure() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.rebooting(Kind.linux(), "6.8.0-60", effects))).with_failing_rebooter()
    assert_equal(
        host.run(HookStep.cutover(), wires(Kind.linux())),
        failed(REASON_REBOOT_FAILED, "the reboot failed: shutdown exited 1"),
    )
    assert_equal(
        host.effects_taken(),
        log_of("linux cutover", String("record run-7 linux reboot_under_way ", BOOT_A), "reboot"),
    )


def test_a_kind_that_did_not_take_after_its_reboot_is_not_recorded_applied() raises:
    var effects = Effects()
    var macos = FakeKind.rebooting(Kind.macos(), "26.2", effects).with_after_reboot(
        KindError.failed("build_unchanged", "sw_vers reports 25B78 after the reboot")
    )
    var host = host_of(effects, fakes(macos, FakeKind.applying(Kind.xcode(), "27.2", effects)))
    var kinds = wires(Kind.macos(), Kind.xcode())
    assert_equal(host.run(HookStep.cutover(), kinds), rebooting("macos"))
    _ = host.effects_taken()
    host.boot.set(BOOT_B)
    assert_equal(
        host.run(HookStep.cutover(), kinds),
        failed("build_unchanged", "sw_vers reports 25B78 after the reboot"),
    )
    assert_equal(host.effects_taken(), log_of("macos after_reboot"))


def test_a_kind_without_work_fails_unsupported_kind_in_every_step() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.applying(Kind.xcode(), "27.2", effects)))
    var expected = failed(REASON_UNSUPPORTED_KIND, "macos is not supported on this host")
    host.record.set(Kind.macos(), KindState.applied())
    assert_equal(host.run(HookStep.verify(), wires(Kind.macos())), expected)
    host.record.set(Kind.macos(), KindState.pending())
    assert_equal(host.run(HookStep.prepare(), wires(Kind.macos(), Kind.xcode())), expected)
    assert_equal(host.run(HookStep.cutover(), wires(Kind.macos(), Kind.xcode())), expected)
    host.record.set(Kind.macos(), KindState.reboot_under_way(_boot(BOOT_A)))
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), wires(Kind.macos())), expected)
    assert_equal(host.effects_taken(), List[String]())


def test_unreadable_parameters_fail_and_run_nothing() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.applying(Kind.linux(), "6.8", effects)))
    var ended = host.run_text(HookStep.prepare(), BrokenInput())
    var expected = failed("params_invalid", "the parameters could not be read: the pipe broke")
    assert_equal(ended, LineEnd(expected.outcome, expected.line + "\n"))
    assert_equal(host.effects_taken(), List[String]())
    # The same parameters held in memory run the kind: the failure above is the source's.
    var held = host.run_text(HookStep.prepare(), BytesInput.of_text(String('{"runId":"run-7","kinds":["MAINTENANCE_KIND_LINUX"]}')))
    assert_equal(held.outcome.code(), 0)
    assert_equal(host.effects_taken(), log_of("linux prepare"))


def test_a_record_that_cannot_record_a_kind_applied_fails_the_cutover() raises:
    var expected = failed(REASON_RUN_RECORD_FAILED, "the run record failed: the disk is full")
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.applying(Kind.macos(), "26.2", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    host.record.allow_writes(0)
    var kinds = wires(Kind.macos(), Kind.xcode())
    assert_equal(host.run(HookStep.cutover(), kinds), expected)
    assert_equal(host.effects_taken(), log_of("macos cutover"))

    host.record.set(Kind.macos(), KindState.reboot_under_way(_boot(BOOT_A)))
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), kinds), expected)
    assert_equal(host.effects_taken(), log_of("macos after_reboot"))

    var second = host_of(
        effects,
        fakes(
            FakeKind.rebooting(Kind.linux(), "6.8.0-60", effects),
            FakeKind.rebooting(Kind.reboot(), BOOT_B, effects),
        ),
    )
    # The Linux kind's reboot is seen finished and recorded applied (the one write allowed); recording the reboot kind applied then fails.
    second.record.allow_writes(1)
    second.record.set(Kind.linux(), KindState.reboot_under_way(_boot(BOOT_A)))
    second.boot.set(BOOT_B)
    assert_equal(second.run(HookStep.cutover(), wires(Kind.linux(), Kind.reboot())), expected)
    assert_equal(second.effects_taken(), log_of("linux after_reboot", "record run-7 linux applied 6.8.0-60"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
