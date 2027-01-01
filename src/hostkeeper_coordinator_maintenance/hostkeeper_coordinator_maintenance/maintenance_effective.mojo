# =============================================================================
# maintenance_effective.mojo -- a group's maintenance settings as a run of one host reads them.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_effective.rs: every key of a group's `maintenance` table
# (hostkeeper_coordinator_store.policy_maintenance) with its default resolved, the platform's `return_secs` included, so that a group
# with no table and a group that names every default read the same. The maintenance runs are its callers: the `maintain` order of a
# host's turn reads its Linux scope, drain deadline and `return_secs`, and the rules that start a turn its `batch` and
# `min_serving`.
#
# Differences from the Rust: `Effective` compares with `==` field by field, as the derived `PartialEq` does.
# Not here: the callers (decide_maintenance.mojo).
# =============================================================================

from hostkeeper_wire import Platform

from hostkeeper_coordinator_store.host_groups import HostGroup
from hostkeeper_coordinator_store.policy_maintenance import LinuxScope, Maintenance, XcodeDefault

comptime LINUX_RETURN_SECS: UInt64 = 1200
"""How long a rebooting Linux host may be silent when its group names no `return_secs`."""

comptime MAC_RETURN_SECS: UInt64 = 3600
"""How long a rebooting Mac may be silent when its group names no `return_secs`."""


struct Effective(Copyable, Equatable, Movable):
    """A group's maintenance settings for a host of one platform, every default resolved."""

    var xcode_keep: UInt32
    """How many of the newest Xcode releases the host keeps; 0 leaves Xcode alone."""
    var xcode_default: XcodeDefault
    """The Xcode `xcode-select` points at."""
    var macos_major: Bool
    """Whether a new major macOS counts as due."""
    var linux_scope: LinuxScope
    """Which Linux updates count as due."""
    var batch: UInt32
    """Hosts of the group in maintenance at once, unless a run says otherwise."""
    var min_serving: UInt32
    """Hosts of the group that must stay serving."""
    var drain_deadline_secs: Optional[UInt64]
    """How long a drain may wait, in seconds; none: no deadline."""
    var return_secs: UInt64
    """How long the host may be silent while it reboots, in seconds."""

    def __init__(
        out self,
        xcode_keep: UInt32,
        var xcode_default: XcodeDefault,
        macos_major: Bool,
        linux_scope: LinuxScope,
        batch: UInt32,
        min_serving: UInt32,
        drain_deadline_secs: Optional[UInt64],
        return_secs: UInt64,
    ):
        self.xcode_keep = xcode_keep
        self.xcode_default = xcode_default^
        self.macos_major = macos_major
        self.linux_scope = linux_scope
        self.batch = batch
        self.min_serving = min_serving
        self.drain_deadline_secs = drain_deadline_secs
        self.return_secs = return_secs

    def __eq__(self, other: Self) -> Bool:
        if self.drain_deadline_secs:
            if not other.drain_deadline_secs or self.drain_deadline_secs.value() != other.drain_deadline_secs.value():
                return False
        elif other.drain_deadline_secs:
            return False
        return (
            self.xcode_keep == other.xcode_keep
            and self.xcode_default == other.xcode_default
            and self.macos_major == other.macos_major
            and self.linux_scope == other.linux_scope
            and self.batch == other.batch
            and self.min_serving == other.min_serving
            and self.return_secs == other.return_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def effective(group: HostGroup, platform: Platform) -> Effective:
    """The maintenance settings of `group` for a host of `platform`: the group's table, each key it leaves out at its default,
    a drain deadline of 0 as none, and a `return_secs` of 0 as `MAC_RETURN_SECS` on a Mac and `LINUX_RETURN_SECS` on Linux."""
    return effective_of(group.policy.maintenance, platform)


def effective_of(table: Maintenance, platform: Platform) -> Effective:
    """`effective` of the maintenance table `table`: a group's, or, for a host in no group, the table of every default."""
    var platform_default = LINUX_RETURN_SECS
    if platform == Platform.DARWIN_ARM64:
        platform_default = MAC_RETURN_SECS
    var deadline = Optional[UInt64]()
    if table.drain_deadline_secs != 0:
        deadline = Optional[UInt64](table.drain_deadline_secs)
    var return_secs = table.return_secs
    if return_secs == 0:
        return_secs = platform_default
    return Effective(
        table.xcode_keep,
        table.xcode_default.copy(),
        table.macos_major,
        table.linux_scope,
        table.batch,
        table.min_serving,
        deadline,
        return_secs,
    )
