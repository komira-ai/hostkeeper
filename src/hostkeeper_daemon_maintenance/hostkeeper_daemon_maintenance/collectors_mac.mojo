# =============================================================================
# collectors_mac.mojo -- the collectors of a Mac's maintenance look.
# =============================================================================
#
# The port of `mac()` of crates/hostkeeper-daemon/src/maintenance_collectors.rs (lines 40 to 55): the collectors of a Mac, over its
# own programs and files, in the order its look reads them: `macos` (what it runs and which macOS updates are due), `boot` (its
# boot id and boot time), `mac` (what an update needs of it), `xcode` (the Xcodes installed), `update-account` (the state of the
# update account) and `mdm` (the device-management settings that must not be set).
#
# Deviations from the Rust:
#   * The `Vec<Box<dyn Collector>>` is a `CollectorSet` over closed types: `MacCollectors` is generic over the tool, the boot id
#     source, the property lists, the update account's name and the data volume the six collectors read through (the Rust boxes
#     them), and `mac_at_host` is `maintenance_collectors::mac`, over the Mac's own.
#   * One `ToolRunner` serves the six collectors (the program and the deadline go with each call).
#
# Not ported: nothing of `mac()`.
# =============================================================================

from hostkeeper_launchd.bootid import SysctlBootId
from hostkeeper_observe.command import ProcessRunner
from hostkeeper_steps.clock import BootIdSource

from hostkeeper_daemon_maintenance.collect import Collector, CollectorSet, Look, Section
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.look_account import AccountFile, AccountName, UpdateAccountFacts
from hostkeeper_daemon_maintenance.look_mac import FreeSpace, MacReadiness, Statvfs
from hostkeeper_daemon_maintenance.look_mac_boot import SYSCTL_OUTPUT_CAP, MacBoot
from hostkeeper_daemon_maintenance.look_macos import Macos
from hostkeeper_daemon_maintenance.look_mdm import MdmConflicts
from hostkeeper_daemon_maintenance.look_plist import HostPlists, Plists
from hostkeeper_daemon_maintenance.look_xcode import Xcodes
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner


struct MacCollectors[
    T: ToolRunner, B: BootIdSource, P: Plists, N: AccountName, S: FreeSpace
](CollectorSet, Copyable, Movable):
    """The collectors of a Mac's look: `macos`, `boot`, `mac`, `xcode`, `update-account`, then `mdm`."""

    var macos: Macos[Self.T]
    var boot: MacBoot[Self.B, Self.T]
    var mac: MacReadiness[Self.T, Self.S]
    var xcode: Xcodes[Self.T, Self.P]
    var account: UpdateAccountFacts[Self.T, Self.N]
    var mdm: MdmConflicts[Self.P]

    def __init__(
        out self,
        tool: Self.T,
        var boot_id: Self.B,
        plists: Self.P,
        var account_name: Self.N,
        var space: Self.S,
        root: HostRoot,
    ):
        """The Mac's six collectors over `tool`, the boot id source, the property lists, the update account's name, the data
        volume and the files under `root`."""
        self.macos = Macos[Self.T](tool.copy())
        self.boot = MacBoot[Self.B, Self.T](boot_id^, tool.copy())
        self.mac = MacReadiness[Self.T, Self.S](tool.copy(), space^, root.copy())
        self.xcode = Xcodes[Self.T, Self.P](tool.copy(), plists.copy(), root.copy())
        self.account = UpdateAccountFacts[Self.T, Self.N](account_name^, tool.copy())
        self.mdm = MdmConflicts[Self.P](plists.copy(), root.copy())

    def count(self) -> Int:
        return 6

    def name_at(self, i: Int) -> String:
        if i == 0:
            return self.macos.name()
        if i == 1:
            return self.boot.name()
        if i == 2:
            return self.mac.name()
        if i == 3:
            return self.xcode.name()
        if i == 4:
            return self.account.name()
        if i == 5:
            return self.mdm.name()
        return String()

    def collect_at(self, i: Int, look: Look) raises String -> Section:
        if i == 0:
            return self.macos.collect(look)
        if i == 1:
            return self.boot.collect(look)
        if i == 2:
            return self.mac.collect(look)
        if i == 3:
            return self.xcode.collect(look)
        if i == 4:
            return self.account.collect(look)
        if i == 5:
            return self.mdm.collect(look)
        raise String("no collector ") + String(i)


comptime HostMacCollectors = MacCollectors[ProcessToolRunner, SysctlBootId[ProcessRunner], HostPlists, AccountFile, Statvfs]
"""The Mac's collectors over the Mac's own programs and files."""


def mac_at_host() -> HostMacCollectors:
    """The collectors of a Mac, over its own programs and files."""
    return HostMacCollectors(
        ProcessToolRunner.in_c_locale(),
        SysctlBootId[ProcessRunner](ProcessRunner(SYSCTL_OUTPUT_CAP)),
        HostPlists(HostRoot.host()),
        AccountFile.at_host(),
        Statvfs.data_volume(),
        HostRoot.host(),
    )
