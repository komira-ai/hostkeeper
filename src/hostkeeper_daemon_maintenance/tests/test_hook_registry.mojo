# =============================================================================
# test_hook_registry.mojo -- the kinds a Linux host holds until their work is written (stubs), the words of the hook's errors, and
# the stand-in record and reboot.
# =============================================================================
#
# The port of the three registry tests of crates/hostkeeper-daemon/tests/maintenance_hook_params.rs (the platform half of
# `each_platform_holds_its_kinds_as_stubs_until_their_work_is_written`: a Linux or OpenRC host holds `linux` and `reboot`;
# `the_errors_say_what_failed`; `the_stand_in_record_holds_nothing_and_refuses_writes_and_the_reboot`) and two new tests of the
# registry's slots. The Rust's macOS row is `MacRegistry`'s test; the daemon builds the registry of its platform (`Registry` and
# `MacRegistry` have no platform argument).
#
# Tests:
#   test_a_linux_host_holds_linux_and_reboot_as_stubs_until_their_work_is_written -- `stubs()` holds `linux` and `reboot` and no
#       other kind, in cutover order; each held kind's prepare, cutover, after_reboot and verify fail `unsupported_kind` naming the
#       kind and its restart is none; a kind the registry does not hold fails the same way in every step. Catches a platform
#       offered a kind it can never apply, or a stub that answers done.
#   test_the_errors_say_what_failed -- the words of a deferral, a failure, an unsupported kind, a record failure and a reboot that is
#       not wired, a `Cutover` and a `KindState`. Catches an error whose text loses its reason or its detail.
#   test_the_stand_in_record_holds_nothing_and_refuses_writes_and_the_reboot -- `Unwired` holds every kind pending, refuses every
#       write and the reboot as not wired. Catches a stand-in that claims a write it did not make or a reboot it did not ask for.
#   test_a_slot_put_in_a_registry_replaces_the_stub_and_leaves_the_other -- `with_linux` and `with_reboot` put work in one slot
#       and the other stays a stub, each step reaching the work. Catches a registry whose replacement answers for both kinds.
#   test_a_mac_holds_macos_xcode_reboot_and_probe -- `MacRegistry` holds those four kinds in cutover order, reaches the work of each of
#       macos, xcode and probe on every step (the restart of the one that has one included), answers `unsupported_kind` for `reboot`
#       (a Mac has none) and for linux and repair, and its restart is none for those. Catches a Mac offered a Linux kind, a kind
#       whose step reaches another kind's work, or a restart that is dropped.
#   test_unsupported_answers_each_step_for_its_kind -- `Unsupported(kind)` refuses every step naming `kind`, and its restart is none.
#       Catches a stub that names another kind than its own.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.clock import BootId

from hostkeeper_daemon_maintenance.hook_kind import (
    REASON_UNSUPPORTED_KIND,
    Cutover,
    KindError,
    MaintenanceKind,
    Unsupported,
)
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.hook_ports import KindState, RebootError, RecordError, Unwired
from hostkeeper_daemon_maintenance.hook_registry import KindSet, MacRegistry, stubs
from hostkeeper_daemon_maintenance.testing_hook import (
    BOOT_A,
    Effects,
    FakeKind,
    kind_list,
    log_of,
    params,
    wires,
)

comptime PREPARE = 0
comptime CUTOVER = 1
comptime AFTER_REBOOT = 2
comptime VERIFY = 3


def _refusal[K: KindSet](kinds: K, step: Int, kind: Kind, params: MaintainParams) -> Optional[KindError]:
    """The error of `step` (0 prepare, 1 cutover, 2 after_reboot, 3 verify) of `kind` in `kinds`, none when it succeeds."""
    try:
        if step == PREPARE:
            kinds.prepare(kind, params)
        elif step == CUTOVER:
            _ = kinds.cutover(kind, params)
        elif step == AFTER_REBOOT:
            _ = kinds.after_reboot(kind, params)
        else:
            kinds.verify(kind, params)
    except e:
        return Optional[KindError](e.copy())
    return None


def _refusal_of_work[W: MaintenanceKind](work: W, step: Int, params: MaintainParams) -> Optional[KindError]:
    try:
        if step == PREPARE:
            work.prepare(params)
        elif step == CUTOVER:
            _ = work.cutover(params)
        elif step == AFTER_REBOOT:
            _ = work.after_reboot(params)
        else:
            work.verify(params)
    except e:
        return Optional[KindError](e.copy())
    return None


def test_a_linux_host_holds_linux_and_reboot_as_stubs_until_their_work_is_written() raises:
    var registry = stubs()
    var held = kind_list(Kind.linux(), Kind.reboot())
    assert_equal(registry.kinds(), held)
    var run = params(wires(Kind.linux()))
    for kind in Kind.all():
        var unsupported = KindError.unsupported(kind)
        var is_held = kind == Kind.linux() or kind == Kind.reboot()
        assert_equal(registry.holds(kind), is_held, String(kind))
        for step in range(4):
            var got = _refusal(registry, step, kind, run)
            assert_true(Bool(got), String(kind, " step ", step))
            assert_equal(got.value(), unsupported)
        assert_false(registry.restart(kind, run))
    assert_equal(
        _refusal(registry, VERIFY, Kind.xcode(), run).value(),
        KindError.failed("unsupported_kind", "xcode is not supported on this host"),
    )


def test_the_errors_say_what_failed() raises:
    var deferred = KindError.deferred("disk_short", "12 GB free")
    assert_equal(String(deferred), "deferred, disk_short: 12 GB free")
    assert_equal(String(KindError.failed("apt_failed", "exit 100")), "failed, apt_failed: exit 100")
    assert_equal(String(KindError.unsupported(Kind.linux())), "failed, unsupported_kind: linux is not supported on this host")
    assert_equal(KindError.unsupported(Kind.linux()).reason, String(REASON_UNSUPPORTED_KIND))
    assert_false(KindError.unsupported(Kind.linux()).is_deferred)
    assert_true(deferred.is_deferred)
    assert_true(deferred != KindError.failed("disk_short", "12 GB free"))
    assert_equal(String(RecordError.failed("no space left")), "the run record failed: no space left")
    assert_equal(String(RecordError.not_wired()), "this host keeps no run record yet")
    assert_equal(String(RebootError.failed("shutdown exited 1")), "the reboot failed: shutdown exited 1")
    assert_equal(String(RebootError.not_wired()), "this host has no reboot wired yet")
    assert_true(RecordError.failed("a") != RecordError.not_wired())
    assert_true(RebootError.failed("a") != RebootError.not_wired())
    assert_equal(String(Cutover.applied("26.2")), 'Applied { version: "26.2" }')
    assert_equal(String(Cutover.reboot_needed()), "NeedsReboot")
    assert_true(Cutover.applied("1") != Cutover.reboot_needed())
    assert_true(Cutover.applied("1") == Cutover.applied("1"))
    assert_equal(String(KindState.pending()), "Pending")
    assert_equal(String(KindState.applied()), "Applied")
    var under_way = String(KindState.reboot_under_way(BootId.uuid("test", BOOT_A)))
    assert_true(under_way.startswith("RebootUnderWay"))
    assert_true(BOOT_A in under_way)
    var after = String(KindState.applied_after_reboot(BootId.uuid("test", BOOT_A)))
    assert_true(after.startswith("AppliedAfterReboot"))
    assert_true(BOOT_A in after)
    assert_true(KindState.pending() != KindState.applied())
    assert_true(KindState.reboot_under_way(BootId.uuid("test", BOOT_A)) == KindState.reboot_under_way(BootId.uuid("test", BOOT_A)))


def test_the_stand_in_record_holds_nothing_and_refuses_writes_and_the_reboot() raises:
    var boot = BootId.uuid("test", BOOT_A)
    var unwired = Unwired()
    for kind in Kind.all():
        assert_equal(unwired.state("run-1", kind), KindState.pending())
        var wrote = False
        try:
            unwired.reboot_under_way("run-1", kind, boot)
            wrote = True
        except e:
            assert_equal(e, RecordError.not_wired())
        assert_false(wrote)
        try:
            unwired.applied("run-1", kind, "1")
            wrote = True
        except e:
            assert_equal(e, RecordError.not_wired())
        assert_false(wrote)
    var rebooted = False
    try:
        unwired.reboot()
        rebooted = True
    except e:
        assert_equal(e, RebootError.not_wired())
    assert_false(rebooted)


def test_a_slot_put_in_a_registry_replaces_the_stub_and_leaves_the_other() raises:
    var effects = Effects()
    var run = params(wires(Kind.linux()))
    var with_linux = stubs().with_linux(FakeKind.applying(Kind.linux(), "6.8.0-60", effects))
    assert_equal(with_linux.kinds(), kind_list(Kind.linux(), Kind.reboot()))
    assert_false(Bool(_refusal(with_linux, PREPARE, Kind.linux(), run)))
    assert_equal(effects.taken(), log_of("linux prepare"))
    assert_equal(with_linux.cutover(Kind.linux(), run), Cutover.applied("6.8.0-60"))
    assert_equal(with_linux.after_reboot(Kind.linux(), run), "6.8.0-60")
    assert_false(with_linux.restart(Kind.linux(), run))
    assert_equal(_refusal(with_linux, VERIFY, Kind.reboot(), run).value(), KindError.unsupported(Kind.reboot()))
    assert_equal(effects.taken(), log_of("linux cutover", "linux after_reboot"))

    var with_both = with_linux^.with_reboot(FakeKind.restarting(Kind.reboot(), "boot", effects))
    assert_false(Bool(_refusal(with_both, VERIFY, Kind.reboot(), run)))
    assert_true(with_both.restart(Kind.reboot(), run))
    assert_equal(effects.taken(), log_of("reboot verify", "reboot restart"))
    assert_equal(_refusal(with_both, PREPARE, Kind.xcode(), run).value(), KindError.unsupported(Kind.xcode()))
    assert_false(Bool(_refusal(with_both, VERIFY, Kind.linux(), run)))
    assert_equal(effects.taken(), log_of("linux verify"))


# Proves `MacRegistry` holds macos, xcode, reboot and probe in that order and runs each step on the kind it names. Catches a Mac
# offered a Linux kind, a step that reaches another kind's work, or a restart that is dropped.
def test_a_mac_holds_macos_xcode_reboot_and_probe() raises:
    var effects = Effects()
    var run = params(wires(Kind.macos()))
    var registry = MacRegistry[FakeKind, FakeKind, FakeKind](
        FakeKind.restarting(Kind.macos(), "26.7", effects),
        FakeKind.applying(Kind.xcode(), "16.4", effects),
        FakeKind.applying(Kind.probe(), "", effects),
    )
    assert_equal(registry.kinds(), kind_list(Kind.macos(), Kind.xcode(), Kind.reboot(), Kind.probe()))
    for kind in Kind.all():
        var is_held = kind == Kind.macos() or kind == Kind.xcode() or kind == Kind.reboot() or kind == Kind.probe()
        assert_equal(registry.holds(kind), is_held, String(kind))
    for kind in kind_list(Kind.macos(), Kind.xcode(), Kind.probe()):
        assert_false(Bool(_refusal(registry, PREPARE, kind, run)))
        _ = registry.cutover(kind, run)
        _ = registry.after_reboot(kind, run)
        assert_false(Bool(_refusal(registry, VERIFY, kind, run)))
    assert_equal(
        effects.taken(),
        log_of(
            "macos prepare", "macos cutover", "macos after_reboot", "macos verify",
            "xcode prepare", "xcode cutover", "xcode after_reboot", "xcode verify",
            "probe prepare", "probe cutover", "probe after_reboot", "probe verify",
        ),
    )
    assert_true(registry.restart(Kind.macos(), run))
    assert_false(registry.restart(Kind.xcode(), run))
    assert_false(registry.restart(Kind.reboot(), run))
    assert_false(registry.restart(Kind.linux(), run))
    assert_equal(effects.taken(), log_of("macos restart"))
    for kind in kind_list(Kind.reboot(), Kind.linux(), Kind.repair()):
        for step in range(4):
            var got = _refusal(registry, step, kind, run)
            assert_true(Bool(got), String(kind, " step ", step))
            assert_equal(got.value(), KindError.unsupported(kind))


def test_unsupported_answers_each_step_for_its_kind() raises:
    var run = params(wires(Kind.linux()))
    for kind in Kind.all():
        var stub = Unsupported(kind)
        for step in range(4):
            var got = _refusal_of_work(stub, step, run)
            assert_true(Bool(got))
            assert_equal(got.value(), KindError.unsupported(kind))
        assert_false(stub.restart(run))
    assert_true(Unsupported(Kind.xcode()) == Unsupported(Kind.xcode()))
    assert_true(Unsupported(Kind.xcode()) != Unsupported(Kind.linux()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
