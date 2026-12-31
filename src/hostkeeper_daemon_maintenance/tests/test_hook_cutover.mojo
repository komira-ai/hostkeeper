# =============================================================================
# test_hook_cutover.mojo -- the maintenance hook's `cutover` over fakes: the order of the kinds, the reboot recorded before it is
# asked for, and the cutover that goes on after it.
# =============================================================================
#
# The port of the nine cutover tests of crates/hostkeeper-daemon/tests/maintenance_hook.rs (design maintenance-updates.md, section
# 5.2), over `testing_hook.Host` and `FakeKind`. A reboot is the test changing the boot id (`host.boot.set(BOOT_B)`) and running the
# same `cutover` again. The order of the effects is read from `Effects.taken()`: "<kind> <step>", "record run-7 <kind>
# reboot_under_way <boot>", "record run-7 <kind> applied <version>" and "reboot".
#
# Tests:
#   test_cutover_applies_macos_before_xcode_whatever_order_the_params_give -- a cutover of [xcode, macos] applies macOS first, then
#       Xcode, each recorded applied with its version right after its own cutover, and ends done. Catches the kinds applied in
#       the order the order lists them, so a new Xcode is installed on the macOS it may not run on.
#   test_a_kind_that_needs_a_reboot_is_recorded_before_the_reboot_is_asked_for -- the reboot under way is recorded with this boot's
#       id before the reboot is asked; the step ends done with `reboot_under_way` and the next kind is not touched. Catches the
#       reboot asked before the record is durable (the boot after it installs the kind again) or the next kind applied before
#       the reboot.
#   test_after_the_reboot_the_same_cutover_goes_on_with_the_next_kind_and_installs_nothing_again -- on a new boot id the same
#       cutover asks the rebooted kind for its new version, records it applied, goes on with the next kind and never runs the
#       first kind's cutover again; a third cutover finds both applied and does nothing. Catches a kind installed twice across
#       its reboot, a run that stops after the reboot, a run that repeats an applied kind.
#   test_a_kind_that_restarts_itself_is_recorded_before_its_own_restart_runs -- a kind with a restart of its own is recorded under
#       way before the restart, the host's rebooter is never asked, the same boot runs the restart again, the new boot applies it
#       by its version. Catches an install started before the record of its reboot is durable, or a second, plain reboot asked
#       of a host whose install restarts it.
#   test_a_kinds_own_restart_that_fails_is_the_steps_failure -- a restart that fails ends the step with the kind's reason and
#       detail, after the record of the reboot, and the host's rebooter is not asked in its place. Catches a failed install
#       reported as a restart under way, or hidden behind a plain reboot.
#   test_a_cutover_in_the_same_boot_asks_for_the_reboot_again_and_installs_nothing -- run again in the boot its reboot was asked
#       in, the cutover asks for the reboot again, installs nothing and records nothing. Catches a kind installed a second time
#       because its reboot was slow, or recorded applied without the reboot it needs.
#   test_a_reboot_only_run_calls_no_installer_and_reboots -- of a registry holding four kinds only the `reboot` kind is asked: its
#       prepare, then its cutover (recorded then asked), then after the reboot it is recorded applied under the new boot id.
#       Catches a reboot-only run that installs pending updates of another kind.
#   test_a_reboot_kind_after_a_finished_reboot_of_the_run_is_applied_without_a_second_reboot -- once the Linux kind's own reboot is
#       seen finished, the `reboot` kind is recorded applied without its cutover and without a second reboot. Catches a host
#       rebooted twice in one turn for one needed reboot.
#   test_a_reboot_kind_after_a_kind_applied_without_a_reboot_still_reboots -- with no reboot of the run seen finished, a `reboot`
#       kind after an applied kind runs its own cutover. Catches the reboot kind passed over because an earlier kind was applied
#       without a reboot.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.hook import HookStep
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    BOOT_B,
    Effects,
    FakeKind,
    done,
    failed,
    fakes,
    host_of,
    log_of,
    rebooting,
    wires,
)


def test_cutover_applies_macos_before_xcode_whatever_order_the_params_give() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.applying(Kind.macos(), "26.2", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    var ended = host.run(HookStep.cutover(), wires(Kind.xcode(), Kind.macos()))
    assert_equal(ended, done())
    assert_equal(
        host.effects_taken(),
        log_of(
            "macos cutover",
            "record run-7 macos applied 26.2",
            "xcode cutover",
            "record run-7 xcode applied 27.2",
        ),
    )


def test_a_kind_that_needs_a_reboot_is_recorded_before_the_reboot_is_asked_for() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.rebooting(Kind.macos(), "26.2", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    var ended = host.run(HookStep.cutover(), wires(Kind.macos(), Kind.xcode()))
    assert_equal(ended, rebooting("macos"))
    assert_equal(
        host.effects_taken(),
        log_of("macos cutover", String("record run-7 macos reboot_under_way ", BOOT_A), "reboot"),
    )


def test_after_the_reboot_the_same_cutover_goes_on_with_the_next_kind_and_installs_nothing_again() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.rebooting(Kind.macos(), "26.2", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    var kinds = wires(Kind.macos(), Kind.xcode())
    assert_equal(host.run(HookStep.cutover(), kinds), rebooting("macos"))
    _ = host.effects_taken()
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), kinds), done())
    assert_equal(
        host.effects_taken(),
        log_of(
            "macos after_reboot",
            "record run-7 macos applied 26.2",
            "xcode cutover",
            "record run-7 xcode applied 27.2",
        ),
    )
    assert_equal(host.run(HookStep.cutover(), kinds), done())
    assert_equal(host.effects_taken(), List[String]())


def test_a_kind_that_restarts_itself_is_recorded_before_its_own_restart_runs() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(FakeKind.restarting(Kind.macos(), "25H62", effects), FakeKind.applying(Kind.xcode(), "27.2", effects)),
    )
    var kinds = wires(Kind.macos(), Kind.xcode())
    assert_equal(host.run(HookStep.cutover(), kinds), rebooting("macos"))
    assert_equal(
        host.effects_taken(),
        log_of("macos cutover", String("record run-7 macos reboot_under_way ", BOOT_A), "macos restart"),
    )
    assert_equal(host.run(HookStep.cutover(), kinds), rebooting("macos"))
    assert_equal(host.effects_taken(), log_of("macos restart"))
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), kinds), done())
    assert_equal(
        host.effects_taken(),
        log_of(
            "macos after_reboot",
            "record run-7 macos applied 25H62",
            "xcode cutover",
            "record run-7 xcode applied 27.2",
        ),
    )


def test_a_kinds_own_restart_that_fails_is_the_steps_failure() raises:
    var effects = Effects()
    var macos = FakeKind.restarting(Kind.macos(), "25H62", effects).with_restart(
        KindError.failed("macos_install_failed", "softwareupdate --install: the program exited with code 1")
    )
    var host = host_of(effects, fakes(macos))
    assert_equal(
        host.run(HookStep.cutover(), wires(Kind.macos())),
        failed("macos_install_failed", "softwareupdate --install: the program exited with code 1"),
    )
    assert_equal(
        host.effects_taken(),
        log_of("macos cutover", String("record run-7 macos reboot_under_way ", BOOT_A), "macos restart"),
    )


def test_a_cutover_in_the_same_boot_asks_for_the_reboot_again_and_installs_nothing() raises:
    var effects = Effects()
    var host = host_of(effects, fakes(FakeKind.rebooting(Kind.linux(), "6.8.0-60", effects)))
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), rebooting("linux"))
    _ = host.effects_taken()
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), rebooting("linux"))
    assert_equal(host.effects_taken(), log_of("reboot"))


def test_a_reboot_only_run_calls_no_installer_and_reboots() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(
            FakeKind.applying(Kind.macos(), "26.2", effects),
            FakeKind.applying(Kind.xcode(), "27.2", effects),
            FakeKind.applying(Kind.linux(), "6.8.0-60", effects),
            FakeKind.rebooting(Kind.reboot(), BOOT_B, effects),
        ),
    )
    assert_equal(host.run(HookStep.prepare(), wires(Kind.reboot())), done())
    assert_equal(host.effects_taken(), log_of("reboot prepare"))
    assert_equal(host.run(HookStep.cutover(), wires(Kind.reboot())), rebooting("reboot"))
    assert_equal(
        host.effects_taken(),
        log_of("reboot cutover", String("record run-7 reboot reboot_under_way ", BOOT_A), "reboot"),
    )
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), wires(Kind.reboot())), done())
    assert_equal(
        host.effects_taken(),
        log_of("reboot after_reboot", String("record run-7 reboot applied ", BOOT_B)),
    )


def test_a_reboot_kind_after_a_finished_reboot_of_the_run_is_applied_without_a_second_reboot() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(
            FakeKind.rebooting(Kind.linux(), "6.8.0-60", effects),
            FakeKind.rebooting(Kind.reboot(), BOOT_B, effects),
        ),
    )
    var kinds = wires(Kind.reboot(), Kind.linux())
    assert_equal(host.run(HookStep.cutover(), kinds), rebooting("linux"))
    _ = host.effects_taken()
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), kinds), done())
    assert_equal(
        host.effects_taken(),
        log_of(
            "linux after_reboot",
            "record run-7 linux applied 6.8.0-60",
            String("record run-7 reboot applied ", BOOT_B),
        ),
    )


def test_a_reboot_kind_after_a_kind_applied_without_a_reboot_still_reboots() raises:
    var effects = Effects()
    var host = host_of(
        effects,
        fakes(
            FakeKind.applying(Kind.linux(), "6.8.0-60", effects),
            FakeKind.rebooting(Kind.reboot(), BOOT_B, effects),
        ),
    )
    var kinds = wires(Kind.linux(), Kind.reboot())
    assert_equal(host.run(HookStep.cutover(), kinds), rebooting("reboot"))
    assert_equal(
        host.effects_taken(),
        log_of(
            "linux cutover",
            "record run-7 linux applied 6.8.0-60",
            "reboot cutover",
            String("record run-7 reboot reboot_under_way ", BOOT_A),
            "reboot",
        ),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
