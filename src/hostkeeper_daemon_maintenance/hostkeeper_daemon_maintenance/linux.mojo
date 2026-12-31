# =============================================================================
# linux.mojo -- what the Linux kinds of the maintenance hook share: the seven reasons, the deadlines, what an install is asked for, and the upgrader port.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux.rs (lines 1-112, less its `pub mod` list): the reasons a Linux kind fails
# with (`REASON_*`), the three deadlines (`INSTALL_DEADLINE_SECS`, `REFRESH_DEADLINE_SECS`, `LIST_DEADLINE_SECS`), `Upgrade` (the run's
# scope and the packages that never move), the trait `Upgrader` (a host's package manager, installing the updates of a run),
# `install_failed` and `without_arch`. The kinds are `linux_kinds`, the upgraders `linux_apt`, `linux_dnf`, `linux_apk`, the reboot
# `linux_rebooter`.
#
# Deviations from the Rust:
#   * deadlines are whole seconds (`UInt64`), and `with_lock` gives a call's deadline: the step's own plus the wait for the package
#     manager's lock, saturating (the Rust built one `LaunchctlProcess` per step with `Duration::saturating_add`);
#   * `Upgrade.own_packages` is a byte-sorted unique `List[String]` (the `BTreeSet<String>`), made by `texts.name_set`;
#   * `Upgrade.scope` is the maintenance `LinuxScope` (security, all), not the wire enum of `hostkeeper_proto`.
# =============================================================================

from hostkeeper_config import debug_str

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.texts import sat_add_u64

comptime REASON_INSTALL_FAILED: String = "install_failed"
"""A program of the install did not succeed; the detail names the step, its exit and the first line of its standard error."""
comptime REASON_NO_PACKAGE_MANAGER: String = "no_package_manager"
"""A host with none of `apt-get`, `dnf` and `apk`."""
comptime REASON_SCOPE_INVALID: String = "linux_scope_invalid"
"""A run whose `linux_scope` is neither security nor all."""
comptime REASON_REBOOT_CHECK_FAILED: String = "reboot_check_failed"
"""The host could not be asked whether it needs a reboot."""
comptime REASON_KERNEL_UNREADABLE: String = "kernel_unreadable"
"""The running kernel could not be read after the reboot."""
comptime REASON_NEW_KERNEL_NOT_RUNNING: String = "new_kernel_not_running"
"""A newer kernel is installed and not running after the reboot."""
comptime REASON_OWN_PACKAGES_UNREADABLE: String = "own_packages_unreadable"
"""The packages hostkeeper installs could not be read."""

comptime INSTALL_DEADLINE_SECS: UInt64 = 3600
"""How long the upgrade may take, on top of the lock wait: an hour."""
comptime REFRESH_DEADLINE_SECS: UInt64 = 600
"""How long a refresh of the package index may take, on top of the lock wait."""
comptime LIST_DEADLINE_SECS: UInt64 = 300
"""How long a listing, a hold or a pin may take, on top of the lock wait."""


struct Upgrade(Copyable, Equatable, Movable, Writable):
    """What an install is asked for: the run's scope and the packages that never move."""

    var scope: LinuxScope
    """Which updates: security (the security updates and the kernel) or all."""
    var own_packages: List[String]
    """The package manager's names of the packages hostkeeper installs: held, excluded or pinned, never moved. Byte-sorted, each
    once."""

    def __init__(out self, scope: LinuxScope, var own_packages: List[String]):
        self.scope = scope
        self.own_packages = own_packages^

    def __eq__(self, other: Self) -> Bool:
        return self.scope == other.scope and self.own_packages == other.own_packages

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Upgrade { scope: Security, own_packages: {"a", "b"} }`."""
        writer.write("Upgrade { scope: ", self.scope, ", own_packages: {")
        for i in range(len(self.own_packages)):
            if i > 0:
                writer.write(", ")
            writer.write(debug_str(self.own_packages[i]))
        writer.write("} }")


trait Upgrader(Copyable, Deinitable, Movable):
    """A host's package manager, installing the updates of a run."""

    def name(self) -> String:
        """The package manager's name: `apt`, `dnf` or `apk`."""
        ...

    def upgrade(self, upgrade: Upgrade) raises KindError:
        """Installs the updates `upgrade` asks for, non-interactively, keeping the configuration files the host has and leaving
        hostkeeper's own packages where they are. Raises `REASON_INSTALL_FAILED`, naming the program's step and its exit, when a
        program did not succeed."""
        ...


def install_failed(detail: String) -> KindError:
    """The failure of a program of the install: `detail` names its step and its exit."""
    return KindError.failed(String(REASON_INSTALL_FAILED), detail)


def without_arch(package: String) -> String:
    """The name of `package` without an architecture suffix (`libc6:amd64` is `libc6`): the text up to the first colon."""
    var colon = package.find(":").or_else(-1)
    if colon >= 0:
        return String(package[byte=:colon])
    return package.copy()


def with_lock(deadline_secs: UInt64, lock_wait_secs: UInt64) -> UInt64:
    """A step's deadline plus the wait for the package manager's lock, stopping at the largest number."""
    return sat_add_u64(deadline_secs, lock_wait_secs)
