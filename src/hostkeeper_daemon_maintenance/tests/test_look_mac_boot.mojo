# =============================================================================
# test_look_mac_boot.mojo -- the collector `boot` of a Mac's maintenance look: over a scripted `sysctl` and a boot id the test sets,
# the boot id and the boot time it reports, the program it runs, and that no failure of either fails the look.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_boot_tests.rs (six tests). File read, staged by the BUCK `test_data` of this
# file: `fixtures/maintenance/mac/sysctl_kern_boottime.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the boot id source is a `FixedBoot` (the value of `kern.bootsessionuuid` of the launchd crate's fixture,
# written in the test); the scripted `sysctl` is a `KeyedToolRunner`.
#
# Tests:
#   test_a_mac_reports_its_boot_id_and_boot_time  -- the boot id and the `sec` of `kern.boottime`, no other field, one call of
#       `sysctl -n kern.boottime`. Catches the boot time taken from `usec`, or another field set.
#   test_a_long_boot_id_is_cut_to_its_bound  -- over 64 bytes is cut to 64. Catches a text over the wire's bound.
#   test_an_unreadable_boot_id_leaves_it_empty  -- unreadable, empty and not a UUID leave the id empty and keep the time. Catches a
#       boot id failure that fails the look.
#   test_a_failing_sysctl_leaves_the_boot_time_zero  -- cannot start, deadline, exit 1 and an output at its bound leave the time 0
#       and keep the id. Catches a sysctl failure that fails the look.
#   test_the_boot_time_is_the_sec_of_the_braces  -- the `sec` wherever it stands, and every other shape 0. Catches a time taken
#       from the wrong place.
#   test_the_collector_is_named_boot  -- the name, the program and its arguments. Catches a renamed collector.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_mac.mac import TOOL_DEADLINE_SECS

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_proto import new_host
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_mac_boot import MacBoot, boottime_args, mac_boot_at_host, parse_kern_boottime
from hostkeeper_daemon_maintenance.mac_tools import SYSCTL
from hostkeeper_daemon_maintenance.report_bounds import MAX_KERNEL_TEXT
from hostkeeper_daemon_maintenance.testing_look import repeat, section_eq
from hostkeeper_daemon_maintenance.testing_mac import FixedBoot, fixture_text
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import OUTPUT_MAX, ToolCall, ToolFailure, ToolOutput

comptime BOOT_SESSION = "6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64\n"
"""`sysctl -n kern.bootsessionuuid`, in the form a Mac prints it."""
comptime BOOT_ID = "6F1E9C2A-4B3D-4E8F-A1C7-0D5B9E2F3A64"
"""The boot id in `BOOT_SESSION`."""
comptime BOOT_UNIX: UInt64 = 1_795_176_765
"""The `sec` of the fixture `sysctl_kern_boottime.txt`."""


def _boottime_args() -> List[String]:
    return args("-n", "kern.boottime")


def _sysctl(var answer: ToolOutput) -> KeyedToolRunner:
    """A `sysctl` whose `-n kern.boottime` answers `answer`."""
    var tool = KeyedToolRunner()
    tool.always(SYSCTL, _boottime_args(), answer^)
    return tool^


def _look() -> Look:
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


def _collect(var boot: FixedBoot, tool: KeyedToolRunner) raises String -> Section:
    return MacBoot[FixedBoot, KeyedToolRunner](boot^, tool.copy()).collect(_look())


def _section(boot_id: String, boot_unix: UInt64) -> Section:
    """The section holding `boot_id` and `boot_unix` and nothing else."""
    var section = Section.empty()
    section.host = new_host(boot_id=boot_id, boot_unix=boot_unix)
    return section^


# Proves the collector reports the Mac's boot id as `kern.bootsessionuuid` names it and the `sec` of `kern.boottime`, sets no other
# field, and runs `sysctl -n kern.boottime` once. Catches the boot time taken from `usec`, or another field set.
def test_a_mac_reports_its_boot_id_and_boot_time() raises:
    var tool = _sysctl(success(fixture_text("mac/sysctl_kern_boottime.txt")))
    assert_true(section_eq(_collect(FixedBoot.uuid(BOOT_SESSION), tool), _section(BOOT_ID, BOOT_UNIX)))
    assert_true(tool.calls() == [ToolCall(SYSCTL, _boottime_args(), TOOL_DEADLINE_SECS)])


# Proves a boot id longer than the wire's bound is cut to `MAX_KERNEL_TEXT` bytes, as the Linux collector cuts its own. Catches a
# text over the wire's bound.
def test_a_long_boot_id_is_cut_to_its_bound() raises:
    var tool = _sysctl(success(fixture_text("mac/sysctl_kern_boottime.txt")))
    var long = repeat("b", MAX_KERNEL_TEXT + 10)
    var found = _collect(FixedBoot.any_text(long), tool)
    assert_true(section_eq(found, _section(repeat("b", MAX_KERNEL_TEXT), BOOT_UNIX)))


# Proves a boot id that cannot be read, is empty or is not a UUID leaves `boot_id` empty and keeps the boot time, without failing the
# look. Catches a boot id failure that fails the look.
def test_an_unreadable_boot_id_leaves_it_empty() raises:
    var boots = [FixedBoot.unreadable(), FixedBoot.uuid("\n"), FixedBoot.uuid("not-a-uuid\n")]
    for i in range(len(boots)):
        var tool = _sysctl(success(fixture_text("mac/sysctl_kern_boottime.txt")))
        assert_true(section_eq(_collect(boots[i].copy(), tool), _section("", BOOT_UNIX)))


# Proves a `sysctl` that cannot start, does not end by its deadline, exits non-zero or writes its output's bound leaves `boot_unix` 0
# and keeps the boot id, without failing the look. Catches a sysctl failure that fails the look.
def test_a_failing_sysctl_leaves_the_boot_time_zero() raises:
    for which in range(4):
        var tool = KeyedToolRunner()
        if which == 0:
            tool.always_failure(SYSCTL, _boottime_args(), ToolFailure.spawn("No such file or directory"))
        elif which == 1:
            tool.always_failure(SYSCTL, _boottime_args(), ToolFailure.timed_out())
        elif which == 2:
            tool.always(SYSCTL, _boottime_args(), exited(1, "", "sysctl: unknown oid 'kern.boottime'\n"))
        else:
            tool.always(SYSCTL, _boottime_args(), success(repeat("x", OUTPUT_MAX)))
        assert_true(section_eq(_collect(FixedBoot.uuid(BOOT_SESSION), tool), _section(BOOT_ID, 0)))
        assert_equal(len(tool.calls()), 1)


# Proves the boot time is read from the `sec` of the braces' text, wherever it stands in them and with or without spaces, and
# anything of another shape is 0: no braces, no closing brace, no `sec`, a `sec` that is not a whole number of seconds or is
# negative, and an empty text. Catches a time taken from the wrong place.
def test_the_boot_time_is_the_sec_of_the_braces() raises:
    assert_equal(parse_kern_boottime(fixture_text("mac/sysctl_kern_boottime.txt")), BOOT_UNIX)
    var texts = [
        String("{ sec = 1795176765, usec = 482911 }\n"),
        String("  {sec=1795176765,usec=482911}"),
        String("{ usec = 482911, sec = 1795176765 } Fri"),
        String("{ sec = 0, usec = 0 }"),
        String("1795176765\n"),
        String("sec = 1795176765, usec = 482911\n"),
        String("{ sec = 1795176765, usec = 482911\n"),
        String("{ usec = 482911 }"),
        String("{ secs = 1795176765 }"),
        String("{ sec = 17951.76765 }"),
        String("{ sec = -1795176765 }"),
        String("{ sec }"),
        String("Fri Nov 20 12:12:45 2026 { sec = 1795176765 }"),
        String(""),
    ]
    var expected = [
        BOOT_UNIX, BOOT_UNIX, BOOT_UNIX, UInt64(0), UInt64(0), UInt64(0), UInt64(0),
        UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0), UInt64(0),
    ]
    for i in range(len(texts)):
        assert_equal(parse_kern_boottime(texts[i]), expected[i], texts[i])


# Proves the host's collector is named `boot`, the name the Mac's list shows it by, and runs `sysctl -n kern.boottime`. Catches a
# renamed collector, or a changed program or argument.
def test_the_collector_is_named_boot() raises:
    assert_equal(mac_boot_at_host().name(), "boot")
    assert_equal(SYSCTL, "/usr/sbin/sysctl")
    assert_true(_boottime_args() == [String("-n"), String("kern.boottime")])
    assert_true(boottime_args() == _boottime_args())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
