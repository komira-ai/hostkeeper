# =============================================================================
# test_mac_health_shutdown.mojo -- a Mac's unexpected restart: judged from the boot before's missing clean-shutdown marker, merged
# with that boot's newest panic report, once a boot.
# =============================================================================
#
# The port of 3 of the 16 tests of crates/hostkeeper-daemon/tests/mac_health.rs (the same names): an_unclean_boot_before_is_one_
# unexpected_restart_merged_with_its_panic, only_a_panic_of_the_boot_before_is_merged and no_unexpected_restart_without_an_unclean_
# boot_before. The others are in test_mac_health_panics.mojo and test_mac_health_sources.mojo.
#
# Not ported: none of these. Fixtures: `tests/fixtures/mac_health` staged at `fixtures/mac_health`.
#
# Where the Mojo differs from the Rust: a restart of the daemon is a new keeper over the same scratch directory, the old one dropped.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.fakes import Notes

from hostkeeper_proto.host_health import HardwareComponent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.host_health import BootFacts
from hostkeeper_daemon_health.mac_health import (
    HOST_SUBJECT,
    SHUTDOWN_SOURCE,
    UNEXPECTED_REBOOT,
    judge_shutdown,
)
from hostkeeper_daemon_health.mac_panic import PanicReport, parse
from hostkeeper_daemon_health.testing_core import ids, start, yes
from hostkeeper_daemon_health.testing_mac import (
    BOOT,
    BOOT_BEFORE,
    MODIFIED,
    NOW,
    after_unclean_boot,
    fixture_bytes,
    mac_keeper,
    record,
    same_events,
)
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon_health.testing_smart import one


def _report(name: String) raises -> PanicReport:
    var report = parse(name, Span(fixture_bytes(name)), MODIFIED)
    assert_true(Bool(report), "a panic report")
    return report.take()


def _serror() raises -> PanicReport:
    return _report("serror.panic")


def _at(report: PanicReport, time_unix: UInt64) -> PanicReport:
    return PanicReport(report.event_id, time_unix, report.panic_line, report.class_.copy())


def _list(*reports: PanicReport) -> List[PanicReport]:
    var out = List[PanicReport]()
    for report in reports:
        out.append(report.copy())
    return out^


# Proves an unclean boot before gives one `host` warning, `unexpected_reboot`, merged with that boot's panic (its class in the
# message, its panic line as `raw`), whole; judged again, it holds nothing more. Catches a restart judged at every read, or a panic
# of that boot left out of its record.
def test_an_unclean_boot_before_is_one_unexpected_restart_merged_with_its_panic() raises:
    var dir = Scratch.new("mac-shutdown-panic")
    var keeper = after_unclean_boot(dir.path)
    assert_true(judge_shutdown(keeper, _list(_serror()), NOW))
    same_events(
        keeper.health().events,
        one(
            record(
                HardwareComponent.HARDWARE_COMPONENT_HOST,
                HOST_SUBJECT,
                SHUTDOWN_SOURCE,
                UNEXPECTED_REBOOT,
                "shutdown:boot-2",
                BOOT,
                HardwareSeverity.HARDWARE_SEVERITY_WARNING,
                HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
                "Unexpected restart after a kernel panic (SError)",
                _serror().panic_line,
                "",
                True,
            )
        ),
    )
    assert_false(judge_shutdown(keeper, _list(_serror()), NOW), "one record a boot")
    assert_equal(keeper.mark(SHUTDOWN_SOURCE).value(), "boot-2")
    _ = dir^


# Proves an unclean boot before with no panic of its own is still one record, saying so, and a panic before that boot began, or
# after this one began, is not merged; of two panics of that boot the newest is; with this boot's start not read, any panic since
# the boot before began is. Catches a panic of another boot blamed for this restart.
def test_only_a_panic_of_the_boot_before_is_merged() raises:
    var dir = Scratch.new("mac-shutdown-window")
    var keeper = after_unclean_boot(dir.path)
    var early = _at(_serror(), BOOT_BEFORE - 1)
    var late = _at(_serror(), BOOT)
    assert_true(judge_shutdown(keeper, _list(early, late), NOW))
    var event = keeper.health().events[0].copy()
    assert_equal(event.message, "Unexpected restart: the boot before ended with no clean shutdown")
    assert_equal(event.raw, "boot boot-1 ended with no clean-shutdown marker")

    var other = Scratch.new("mac-shutdown-newest")
    var newest = after_unclean_boot(other.path)
    var watchdog = _report("soc-watchdog.panic")
    assert_true(judge_shutdown(newest, _list(_serror(), watchdog), NOW))
    assert_equal(newest.health().events[0].message, "Unexpected restart after a kernel panic (SoC watchdog)")

    var third = Scratch.new("mac-shutdown-no-start")
    var before = mac_keeper(third.path, Optional[String]("boot-1"), BOOT_BEFORE)
    _ = before^
    var unknown = mac_keeper(third.path, Optional[String]("boot-2"), 0)
    assert_true(judge_shutdown(unknown, _list(_at(_serror(), NOW)), NOW))
    var made = unknown.health().events[0].copy()
    assert_equal(made.message, "Unexpected restart after a kernel panic (SError)")
    assert_equal(made.time_unix, UInt64(0))
    _ = dir^
    _ = other^
    _ = third^


# Proves no unexpected restart is judged on the first start on a host, after a clean shutdown, at a second start in a boot already
# judged, or when the boot id cannot be read; a restart of the daemon in the boot before it was judged still judges it. Catches a
# first start, an orderly shutdown or a boot without an id read as a crash.
def test_no_unexpected_restart_without_an_unclean_boot_before() raises:
    var first = Scratch.new("mac-shutdown-first")
    var started = mac_keeper(first.path, Optional[String]("boot-1"), BOOT)
    assert_false(judge_shutdown(started, _list(_serror()), NOW), "the first start")

    var clean_dir = Scratch.new("mac-shutdown-clean")
    var before = mac_keeper(clean_dir.path, Optional[String]("boot-1"), BOOT_BEFORE)
    _ = before^
    var clean = start(clean_dir.path, BootFacts(Optional[String]("boot-1"), BOOT_BEFORE, String()), yes(), Notes())
    _ = clean.stopping()
    _ = clean^
    var after_clean = mac_keeper(clean_dir.path, Optional[String]("boot-2"), BOOT)
    assert_false(judge_shutdown(after_clean, _list(_serror()), NOW), "after a clean stop")

    var same_dir = Scratch.new("mac-shutdown-same")
    var unclean = after_unclean_boot(same_dir.path)
    _ = unclean^
    var restarted = mac_keeper(same_dir.path, Optional[String]("boot-2"), BOOT)
    assert_true(judge_shutdown(restarted, List[PanicReport](), NOW), "a restart before the judgement still judges")
    restarted.written(ids(restarted.health()))
    _ = restarted^
    var judged = mac_keeper(same_dir.path, Optional[String]("boot-2"), BOOT)
    assert_false(judge_shutdown(judged, _list(_serror()), NOW), "a boot judged is not judged again")
    assert_equal(len(judged.health().events), 0)

    var unknown_dir = Scratch.new("mac-shutdown-unknown")
    var earlier = mac_keeper(unknown_dir.path, Optional[String]("boot-1"), BOOT_BEFORE)
    _ = earlier^
    var unread = mac_keeper(unknown_dir.path, Optional[String](), BOOT)
    assert_false(judge_shutdown(unread, _list(_serror()), NOW), "no boot id")
    assert_equal(len(unread.health().events), 0)
    _ = first^
    _ = clean_dir^
    _ = same_dir^
    _ = unknown_dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
