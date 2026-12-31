# =============================================================================
# test_bmc.mojo -- the BMC every heartbeat reports: read at the first heartbeat and then every ten minutes, a read that finds
# nothing keeping the report before it, a clock set back, and which hosts have a reader.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/bmc_tests.rs, whole (4 tests): the_bmc_is_read_at_the_first_heartbeat_then_every_ten_minutes,
# a_read_that_finds_nothing_keeps_the_report_before_it, a_clock_set_back_reads_the_bmc_again and
# only_a_linux_host_has_a_bmc_reader.
# Not ported: none.
#
# Where the Mojo differs from the Rust: the fake BMC is `testing_ipmi.FakeIpmi` (answers by channel and parameter; the Rust's
# `FakeIpmi` keeps them in a map by parameter and answers on channel 1 alone, as this one is told to), the clock is
# `testing_ipmi.TestUnixClock`, and the reader is a `HostBmc[FakeIpmi, TestUnixClock]`; a report is compared by its two texts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.bmc import REREAD_SECS, HostBmc, at_host
from hostkeeper_daemon_health.ipmi_lan import LAN_IP_PARAMETER, LAN_MAC_PARAMETER
from hostkeeper_daemon_health.link_seam import BmcReport, BmcSource
from hostkeeper_daemon_health.platform_kind import PlatformKind
from hostkeeper_daemon_health.testing_ipmi import FakeIpmi, TestUnixClock, bytes_of


def _at(ipmi: FakeIpmi, last: Optional[UInt8]):
    """The BMC at `192.0.2.<last>` with the MAC `0c:c4:7a:00:00:01`; none at all with none."""
    ipmi.clear()
    if last:
        ipmi.answer(1, LAN_MAC_PARAMETER, bytes_of(0, 0x11, 0x0C, 0xC4, 0x7A, 0, 0, 1))
        ipmi.answer(1, LAN_IP_PARAMETER, bytes_of(0, 0x11, 192, 0, 2, Int(last.value())))


def _report(last: Int) -> BmcReport:
    return BmcReport("192.0.2." + String(last), "0c:c4:7a:00:00:01")


def _assert_report(got: Optional[BmcReport], last: Int) raises:
    assert_true(Bool(got))
    assert_true(got.value() == _report(last))


# Proves the first heartbeat reads the BMC (its MAC, then its address), the next ones within ten minutes ask nothing, and the first
# at ten minutes reads the new address. Catches a BMC read at every heartbeat (each question may hold the heartbeat a second), never
# read again (an address its lease moved never reported), or read again only after more than `REREAD_SECS`.
def test_the_bmc_is_read_at_the_first_heartbeat_then_every_ten_minutes() raises:
    var ipmi = FakeIpmi()
    var clock = TestUnixClock(1_000)
    var bmc = HostBmc(ipmi.copy(), clock.copy())
    _at(ipmi, Optional[UInt8](12))
    _assert_report(bmc.bmc(), 12)
    assert_equal(ipmi.count(), 2, "the MAC, then the address")
    _at(ipmi, Optional[UInt8](40))
    clock.set(1_000 + REREAD_SECS - 1)
    _assert_report(bmc.bmc(), 12)
    assert_equal(ipmi.count(), 2, "not read again yet")
    clock.set(1_000 + REREAD_SECS)
    _assert_report(bmc.bmc(), 40)
    assert_equal(ipmi.count(), 4)
    assert_equal(REREAD_SECS, UInt64(600))


# Proves a read that finds nothing keeps the report before it, and a host that never had a BMC reports none. Catches a read that
# finds nothing reported as no BMC after one was found (a BMC busy for one read reported gone), and a host that never had one
# reporting one.
def test_a_read_that_finds_nothing_keeps_the_report_before_it() raises:
    var ipmi = FakeIpmi()
    var clock = TestUnixClock(1_000)
    var bmc = HostBmc(ipmi.copy(), clock.copy())
    assert_false(Bool(bmc.bmc()), "no BMC")
    assert_equal(ipmi.count(), 11, "every channel asked for a MAC")
    _at(ipmi, Optional[UInt8](12))
    clock.set(1_000 + REREAD_SECS)
    _assert_report(bmc.bmc(), 12)
    _at(ipmi, Optional[UInt8]())
    clock.set(1_000 + 2 * REREAD_SECS)
    _assert_report(bmc.bmc(), 12)


# Proves a host clock set back after a read at a later time reads the BMC again. Catches a clock set back leaving the BMC unread
# until the clock catches up again.
def test_a_clock_set_back_reads_the_bmc_again() raises:
    var ipmi = FakeIpmi()
    var clock = TestUnixClock(1_000)
    var bmc = HostBmc(ipmi.copy(), clock.copy())
    _at(ipmi, Optional[UInt8](12))
    _assert_report(bmc.bmc(), 12)
    _at(ipmi, Optional[UInt8](40))
    clock.set(999)
    _assert_report(bmc.bmc(), 40)


# Proves a Mac is given no BMC reader and a Linux host (under systemd or OpenRC) is given one. Catches the opposite. The Linux reader
# is not asked: the test opens no device.
def test_only_a_linux_host_has_a_bmc_reader() raises:
    var clock = TestUnixClock()
    assert_false(Bool(at_host(PlatformKind.MACOS, clock.copy())))
    assert_true(Bool(at_host(PlatformKind.LINUX, clock.copy())))
    assert_true(Bool(at_host(PlatformKind.OPENRC, clock.copy())))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
