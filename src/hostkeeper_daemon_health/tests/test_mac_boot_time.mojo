# =============================================================================
# test_mac_boot_time.mojo -- a Mac's boot time, the `sec` of what `sysctl -n kern.boottime` prints.
# =============================================================================
#
# The port of the_boot_time_is_the_sec_of_the_braces of crates/hostkeeper-daemon/src/maintenance_boot_tests.rs, the test of
# `parse_kern_boottime`, which the keeper's boot (`host_health`) and the Mac's maintenance look read the boot time with. The Mac's
# boot read through `sysctl` is test_host_health_boot.mojo's a_macs_boot_time_is_read_through_sysctl.
#
# Not ported: none of this.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_health.boot_time import SYSCTL, TOOL_DEADLINE_MS, boottime_argv, parse_kern_boottime
from hostkeeper_daemon_health.testing_mac import argv_text

comptime BOOTTIME = "{ sec = 1795176765, usec = 482911 } Fri Nov 20 12:12:45 2026\n"
"""`sysctl -n kern.boottime`, in the form a Mac prints it."""
comptime BOOT_UNIX: UInt64 = 1_795_176_765
"""The `sec` of `BOOTTIME`."""


def _reads(text: String, expected: UInt64) raises:
    assert_equal(parse_kern_boottime(text), expected, text)


# Proves the boot time is read from the `sec` of the braces' text, wherever it stands in them and with or without spaces, and
# anything of another shape is 0: no braces, no closing brace, no `sec`, a `sec` that is not a whole number or is negative, and an
# empty text. Catches a boot time read from the date after the braces, or from a `usec`.
def test_the_boot_time_is_the_sec_of_the_braces() raises:
    _reads(BOOTTIME, BOOT_UNIX)
    _reads("{ sec = 1795176765, usec = 482911 }\n", BOOT_UNIX)
    _reads("  {sec=1795176765,usec=482911}", BOOT_UNIX)
    _reads("{ usec = 482911, sec = 1795176765 } Fri", BOOT_UNIX)
    _reads("{ sec = +1795176765 }", BOOT_UNIX)
    _reads("{ sec = 0, usec = 0 }", 0)
    _reads("1795176765\n", 0)
    _reads("sec = 1795176765, usec = 482911\n", 0)
    _reads("{ sec = 1795176765, usec = 482911\n", 0)
    _reads("{ usec = 482911 }", 0)
    _reads("{ secs = 1795176765 }", 0)
    _reads("{ sec = 17951.76765 }", 0)
    _reads("{ sec = -1795176765 }", 0)
    _reads("{ sec = 18446744073709551616 }", 0)
    _reads("{ sec }", 0)
    _reads("Fri Nov 20 12:12:45 2026 { sec = 1795176765 }", 0)
    _reads("", 0)


# Proves the program and its arguments are the fixed list `sysctl -n kern.boottime`, killed at 30 seconds. Catches another
# `sysctl` key asked, or a program with no deadline.
def test_the_boot_time_is_asked_of_sysctl_with_a_deadline() raises:
    assert_equal(SYSCTL, "/usr/sbin/sysctl")
    assert_equal(argv_text(boottime_argv()), "/usr/sbin/sysctl -n kern.boottime")
    assert_equal(TOOL_DEADLINE_MS, UInt64(30_000))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
