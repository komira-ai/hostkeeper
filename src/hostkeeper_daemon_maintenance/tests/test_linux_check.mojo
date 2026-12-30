# =============================================================================
# test_linux_check.mojo -- the maintenance hook's `verify` of the Linux kinds, `linux` and `reboot` (design section 5.6): each wrong fact fails the
# step with its own reason and a detail that names what was found; an updated, rebooted and healthy host ends done.
# =============================================================================
#
# The port of the first six tests of crates/hostkeeper-daemon/tests/maintenance_hook_linux.rs, over fake collectors, a fake list of the packages
# hostkeeper installs and a fake list of the services' health (testing_linux_check). The other six are test_linux_check_order's.
#
# - test_an_updated_rebooted_and_healthy_host_passes_verify_with_exit_0: a host on the newest kernel, needing no reboot, with nothing of the order's
#   scope due and only healthy (or unchecked) services passes verify of linux and reboot read from a parameters source: exit 0 and the report of a
#   done step; the host is read once, under the order's scope (all here), the packages hostkeeper installs left out of the package manager's look.
#   Catches a check that fails a good host, or reads the host twice for one run.
# - test_a_boot_id_unchanged_after_a_needed_reboot_fails_not_rebooted: a kind recorded applied after a reboot asked for in boot A fails not_rebooted,
#   naming the kind and the boot, while the host still runs boot A, before any fact is read; once the host runs another boot the same record passes; a
#   kind applied with no reboot needs no new boot. Catches a verify that passes a host whose reboot never happened, so the old kernel serves on.
# - test_verify_compares_the_boot_with_the_one_the_cutover_recorded_its_reboot_in: the run record of a real cutover across a reboot holds the boot
#   the reboot was asked in, and verify compares the boot the host runs with it. Catches a run record that forgets the boot of the reboot once the
#   kind is applied, which leaves not_rebooted nothing to compare.
# - test_a_kernel_older_than_the_newest_installed_fails_kernel_not_newest: a host on a kernel older than the newest installed fails kernel_not_newest
#   naming both, for linux and for reboot; the reboot that kernel makes due is not what is named and nothing after the kernel is read. Catches a
#   reboot that came back on the old kernel passed as done.
# - test_a_reboot_still_needed_fails_reboot_needed: a host on the newest kernel that still says it needs a reboot fails reboot_needed naming the
#   source, for linux and for reboot, and reads nothing after it. Catches a verify that trusts the kernel alone while the distribution asks for a reboot.
# - test_a_security_update_still_due_fails_update_due: an update of the order's scope still listed due fails update_due naming the package and the
#   version; the package manager is asked under the order's scope (an order with no scope under security), the packages hostkeeper installs left out,
#   and nothing after it is read. Catches an upgrade that left a security update uninstalled passed as done, or the look made under another scope.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope
from hostkeeper_steps.clock import BootId
from hostkeeper_daemon_maintenance.hook import HookStep, REASON_NOT_REBOOTED
from hostkeeper_daemon_maintenance.hook_linux_check import (
    REASON_KERNEL_NOT_NEWEST,
    REASON_REBOOT_NEEDED,
    REASON_UPDATE_DUE,
)
from hostkeeper_daemon_maintenance.hook_input import BytesInput
from hostkeeper_daemon_maintenance.hook_params import Kind
from hostkeeper_daemon_maintenance.hook_ports import KindState
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    BOOT_B,
    Effects,
    FakeKind,
    RUN,
    done,
    failed,
    host_of,
    kind_list,
    maintain,
    rebooting,
    wires,
)
from hostkeeper_daemon_maintenance.testing_linux_check import (
    Facts,
    NEWER,
    RUNNING,
    SectionAnswer,
    due_of,
    kernels,
    lines_of,
    openssl,
    scoped,
    taken_text,
    verify,
)
from hostkeeper_daemon_maintenance.collect import reboot_item


def test_an_updated_rebooted_and_healthy_host_passes_verify_with_exit_0() raises:
    var effects = Effects()
    var host = Facts.good().host_of(effects, kind_list(Kind.linux(), Kind.reboot()))
    var json = String(
        '{"runId":"' + RUN + '","action":"MAINTAIN_ACTION_RUN","kinds":["MAINTENANCE_KIND_REBOOT","MAINTENANCE_KIND_LINUX"],'
        '"linuxScope":"LINUX_SCOPE_ALL"}'
    )
    var ended = host.run_text(HookStep.verify(), BytesInput.of_text(json))
    assert_equal(ended.outcome.code(), 0)
    assert_equal(ended.line, done().line + "\n")
    assert_equal(
        taken_text(effects),
        lines_of("host All []", "reboot All []", "own packages", "packages All [hostkeeper,js-agent]", "services"),
    )


def test_a_boot_id_unchanged_after_a_needed_reboot_fails_not_rebooted() raises:
    var effects = Effects()
    var host = Facts.good().host_of(effects, List[Kind]())
    var asked_in = BootId.uuid("test", BOOT_A)
    host.record.set(Kind.linux(), KindState.applied_after_reboot(asked_in^))
    host.boot.set(BOOT_A)
    var ended = verify(host, maintain(wires(Kind.linux())))
    var detail = "linux needed a reboot, and the host still runs the boot " + BOOT_A + " it was asked in"
    assert_equal(ended, failed(REASON_NOT_REBOOTED, detail))
    assert_equal(ended.outcome.code(), 1)
    assert_equal(taken_text(effects), "")

    host.boot.set(BOOT_B)
    assert_equal(verify(host, maintain(wires(Kind.linux()))), done())

    host.record.set(Kind.linux(), KindState.applied())
    host.boot.set(BOOT_A)
    assert_equal(verify(host, maintain(wires(Kind.linux()))), done())


def test_verify_compares_the_boot_with_the_one_the_cutover_recorded_its_reboot_in() raises:
    var effects = Effects()
    var works = List[FakeKind]()
    works.append(FakeKind.rebooting(Kind.linux(), NEWER, effects))
    var host = host_of(effects, works^)
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), rebooting("linux"))
    host.boot.set(BOOT_B)
    assert_equal(host.run(HookStep.cutover(), wires(Kind.linux())), done())
    var state = host.record.state(RUN, Kind.linux())
    assert_equal(state, KindState.applied_after_reboot(BootId.uuid("test", BOOT_A)))
    assert_equal(host.run(HookStep.verify(), wires(Kind.linux())), done())
    host.boot.set(BOOT_A)
    var detail = "linux needed a reboot, and the host still runs the boot " + BOOT_A + " it was asked in"
    assert_equal(host.run(HookStep.verify(), wires(Kind.linux())), failed(REASON_NOT_REBOOTED, detail))


def test_a_kernel_older_than_the_newest_installed_fails_kernel_not_newest() raises:
    for which in range(2):
        var kind = Kind.linux() if which == 0 else Kind.reboot()
        var effects = Effects()
        var facts = Facts.good().with_host(SectionAnswer.ok(kernels(RUNNING, NEWER))).with_reboot(
            SectionAnswer.ok(due_of(reboot_item("reboot-required", "")))
        )
        var host = facts.host_of(effects, kind_list(Kind.linux(), Kind.reboot()))
        var ended = verify(host, maintain(wires(kind)))
        var detail = "the host runs kernel " + RUNNING + ", and " + NEWER + " is installed"
        assert_equal(ended, failed(REASON_KERNEL_NOT_NEWEST, detail), String(kind))
        assert_equal(ended.outcome.code(), 1)
        assert_equal(taken_text(effects), lines_of("host Security []"))


def test_a_reboot_still_needed_fails_reboot_needed() raises:
    for which in range(2):
        var kind = Kind.linux() if which == 0 else Kind.reboot()
        var effects = Effects()
        var facts = Facts.good().with_reboot(SectionAnswer.ok(due_of(reboot_item("reboot-required", ""))))
        var host = facts.host_of(effects, kind_list(Kind.linux(), Kind.reboot()))
        var ended = verify(host, maintain(wires(kind)))
        assert_equal(ended, failed(REASON_REBOOT_NEEDED, "the host still needs a reboot: reboot-required"), String(kind))
        assert_equal(ended.outcome.code(), 1)
        assert_equal(taken_text(effects), lines_of("host Security []", "reboot Security []"))


def test_a_security_update_still_due_fails_update_due() raises:
    var scopes = List[Int]()
    scopes.append(WireScope.LINUX_SCOPE_SECURITY)
    scopes.append(WireScope.LINUX_SCOPE_UNSPECIFIED)
    scopes.append(WireScope.LINUX_SCOPE_ALL)
    var words = List[String]()
    words.append("Security")
    words.append("Security")
    words.append("All")
    for i in range(len(scopes)):
        var effects = Effects()
        var facts = Facts.good().with_packages(SectionAnswer.ok(due_of(openssl())))
        var host = facts.host_of(effects, kind_list(Kind.linux()))
        var ended = verify(host, scoped(wires(Kind.linux()), WireScope(scopes[i])))
        assert_equal(ended, failed(REASON_UPDATE_DUE, "openssl 3.0.13-0ubuntu3.5 is still due"), String(scopes[i]))
        assert_equal(ended.outcome.code(), 1)
        var word = words[i]
        assert_equal(
            taken_text(effects),
            lines_of(
                "host " + word + " []",
                "reboot " + word + " []",
                "own packages",
                "packages " + word + " [hostkeeper,js-agent]",
            ),
        )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
