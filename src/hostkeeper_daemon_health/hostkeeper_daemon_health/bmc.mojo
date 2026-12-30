# =============================================================================
# bmc.mojo -- the host's BMC as every heartbeat reports it: its IPv4 address and its MAC, read through the IPMI device.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/bmc.rs (`HeartbeatRequest.bmc`): the BMC's address and MAC, read from the BMC
# itself through the host's IPMI device (`DevIpmi`, `/dev/ipmi0`), in-band and with no BMC credential, as the enrollment claims
# read its MAC (`bmc_lan`). The coordinator reaches the BMC for the host's console at that address, because the lab's DHCP
# server cannot reserve one: the address a BMC holds can move, and its MAC cannot.
#
# The BMC is read at the first heartbeat, then again at the first heartbeat at least `REREAD_SECS` after the last read (and
# after the host's clock went back), never at every heartbeat: a BMC that does not answer holds a heartbeat up to a second for
# each question. A read that finds nothing (no device, a daemon that is not root, a BMC that does not answer) keeps the report
# of the read before, so a BMC busy for one read is not reported gone; a host that never had one reports none. Only a Linux
# host has a reader (`at_host`).
#
# Deviations from the Rust:
#   * `HostBmc` is generic over the port and the clock (`HostBmc[I: Ipmi, C: UnixClock]`), where the Rust holds `Arc<dyn>`s; its
#     state is behind an `ArcPointer` and a spin lock, so its copies are one reader.
#   * `at_host` gives the `HostBmc` over `DevIpmi` itself, in an `Optional`, where the Rust gives an `Arc<dyn BmcSource>`.
#   * `PlatformKind` is `hostkeeper_daemon_health.platform_kind.PlatformKind`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_daemon_health.ipmi_device import DevIpmi
from hostkeeper_daemon_health.ipmi_lan import Ipmi, bmc_lan
from hostkeeper_daemon_health.link_seam import BmcReport, BmcSource, UnixClock
from hostkeeper_daemon_health.platform_kind import PlatformKind

comptime REREAD_SECS: UInt64 = 600
"""The least time between two reads of the BMC, in seconds: ten minutes, so an address its DHCP lease moved reaches the
coordinator within ten minutes and a heartbeat."""


struct _Last(Movable):
    """The last read of the BMC: whether there was one, when, and the report it left."""

    var lock: SpinMutex
    var read: Bool
    var at_unix: UInt64
    var report: Optional[BmcReport]

    def __init__(out self):
        self.lock = SpinMutex()
        self.read = False
        self.at_unix = 0
        self.report = Optional[BmcReport]()


struct HostBmc[I: Ipmi, C: UnixClock](BmcSource, Copyable, Movable):
    """The host's BMC behind `ipmi`, read on `clock` as the module says."""

    var ipmi: Self.I
    var clock: Self.C
    var _last: ArcPointer[_Last]

    def __init__(out self, var ipmi: Self.I, var clock: Self.C):
        """The BMC behind `ipmi`, not yet read."""
        self.ipmi = ipmi^
        self.clock = clock^
        self._last = ArcPointer[_Last](_Last())

    def bmc(self) -> Optional[BmcReport]:
        var now = self.clock.unix_secs()
        self._last[].lock.lock()
        var due = True
        if self._last[].read:
            var at = self._last[].at_unix
            due = now < at or now - at >= REREAD_SECS
        if due:
            var found = bmc_lan(self.ipmi)
            var report = self._last[].report.copy()
            if found:
                report = Optional[BmcReport](BmcReport(String(found.value().ip), found.value().mac))
            self._last[].read = True
            self._last[].at_unix = now
            self._last[].report = report^
        var out = self._last[].report.copy()
        self._last[].lock.unlock()
        return out^


def at_host[C: UnixClock](kind: PlatformKind, var clock: C) -> Optional[HostBmc[DevIpmi, C]]:
    """The BMC every heartbeat of a host of `kind` reports: on Linux (under systemd or OpenRC) the host's, behind
    `DevIpmi.host()`, read on `clock`; none on a Mac, which has no BMC."""
    if kind == PlatformKind.MACOS:
        return Optional[HostBmc[DevIpmi, C]]()
    return Optional[HostBmc[DevIpmi, C]](HostBmc(DevIpmi.host(), clock^))
