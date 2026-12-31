# =============================================================================
# test_host_parse.mojo -- the two parsers of the `host` collector: the os-release file and the kernel counters of /proc/stat.
# =============================================================================
#
# The port of the three parser tests of crates/hostkeeper-daemon/src/maintenance_host_tests.rs. Files read, staged by the BUCK
# `test_data` of this file: `fixtures/maintenance/host/{os-release-ubuntu,os-release-alpine,os-release-bare,proc-stat}.txt` from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance. The Rust tuple is a `Tuple[String, String]`.
#
# Tests:
#   test_os_release_values_are_read_quoted_or_bare  -- `ID` and `VERSION_ID` from Ubuntu's double-quoted values, Alpine's
#       single-quoted ones and a bare file with a comment and a blank line; VERSION, VERSION_CODENAME and ID_LIKE are not taken
#       for them. Catches a key matched by prefix, a quote left on a value, a comment line read as a key.
#   test_os_release_without_the_keys_gives_empty_texts  -- neither key gives two empty texts. Catches ID_LIKE read as ID.
#   test_the_boot_time_is_the_btime_line_or_zero  -- the number of the `btime` line, 0 for no line or a word. Catches a boot
#       time guessed from another line, and a garbled one that fails instead of giving 0.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_daemon_maintenance.host import parse_boot_time, parse_os_release
from hostkeeper_steps._sys import read_text

comptime UBUNTU_FILE = "fixtures/maintenance/host/os-release-ubuntu.txt"
comptime ALPINE_FILE = "fixtures/maintenance/host/os-release-alpine.txt"
comptime BARE_FILE = "fixtures/maintenance/host/os-release-bare.txt"
comptime STAT_FILE = "fixtures/maintenance/host/proc-stat.txt"


# Proves `ID` and `VERSION_ID` are read from the quoted values of Ubuntu's file, the single quotes of Alpine's, and the bare values
# of a file with a comment and a blank line; `VERSION`, `VERSION_CODENAME` and `ID_LIKE` are not taken for them.
#
# Catches a key matched by its prefix, a quote left on a value, and a comment line read as a key.
def test_os_release_values_are_read_quoted_or_bare() raises:
    var ubuntu = parse_os_release(read_text(UBUNTU_FILE))
    assert_equal(ubuntu[0], "ubuntu")
    assert_equal(ubuntu[1], "24.04")
    var alpine = parse_os_release(read_text(ALPINE_FILE))
    assert_equal(alpine[0], "alpine")
    assert_equal(alpine[1], "3.20.3")
    var bare = parse_os_release(read_text(BARE_FILE))
    assert_equal(bare[0], "debian")
    assert_equal(bare[1], "12")


# Proves a file with neither key gives empty texts.
#
# Catches ID_LIKE or NAME read as the id.
def test_os_release_without_the_keys_gives_empty_texts() raises:
    var parsed = parse_os_release('NAME="Thing"\nID_LIKE=debian\n')
    assert_equal(parsed[0], "")
    assert_equal(parsed[1], "")


# Proves the boot time is the `btime` line's number, and 0 when the line is absent or garbled.
#
# Catches a boot time taken from another counter, and a garbled line that fails the parse instead of giving 0.
def test_the_boot_time_is_the_btime_line_or_zero() raises:
    assert_equal(parse_boot_time(read_text(STAT_FILE)), UInt64(1_760_000_000))
    assert_equal(parse_boot_time("cpu 1 2 3\n"), UInt64(0))
    assert_equal(parse_boot_time("btime soon\n"), UInt64(0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
