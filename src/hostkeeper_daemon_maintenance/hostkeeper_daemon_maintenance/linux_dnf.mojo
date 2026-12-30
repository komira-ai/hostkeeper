# =============================================================================
# linux_dnf.mojo -- the dnf upgrader of the maintenance hook's `linux` kind.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/dnf.rs (lines 1-126, less its tests). Scope all runs `dnf -y -q upgrade`;
# scope security runs `dnf -y -q upgrade --security`, then lists the updates left (`dnf check-update -q`, exits 0 or 100, parsed by
# `parse_dnf_check_update`) and, when a kernel package (`DNF_KERNELS`) is among them, upgrades those packages by name, once each and in
# the order listed: a newer kernel without an advisory is due under the security scope too, as the look reports it. Every upgrade
# carries one `--exclude=<name>` per own package, in byte order, so none of them moves; an own kernel package is not upgraded by name.
# rpm keeps a configuration file the host changed (the package's own is written as `<file>.rpmnew`); nothing is passed for it. dnf
# waits for its lock itself: the wait is bounded by the call's deadline.
#
# Per call (program `DNF`, deadline seconds; L = lock wait): the listing (300 + L); each upgrade (3600 + L).
#
# Deviations from the Rust: one runner, program and deadline per call (linux.mojo, D1); `DnfUpgrade::at_host` is `dnf_at_host`, over
# `ProcessToolRunner.in_c_locale()` (D2); the lock wait is held (`lock_wait_secs`) because the deadlines are made per call.
# =============================================================================

from hostkeeper_daemon_maintenance.collect_listing import listing
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.linux import (
    INSTALL_DEADLINE_SECS,
    LIST_DEADLINE_SECS,
    Upgrade,
    Upgrader,
    install_failed,
    with_lock,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_dnf import DNF, DNF_KERNELS, parse_dnf_check_update
from hostkeeper_daemon_maintenance.texts import contains_name
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner

comptime UPDATES_AVAILABLE: Int = 100
"""What `dnf check-update` exits with when it lists updates."""


def _excludes(own: List[String]) -> List[String]:
    """One `--exclude=<name>` per own package, in the order given (byte order)."""
    var out = List[String]()
    for i in range(len(own)):
        out.append("--exclude=" + own[i])
    return out^


struct DnfUpgrade[T: ToolRunner](Upgrader, Copyable, Movable):
    """The installer of a host with dnf."""

    var tool: Self.T
    """Runs `dnf`."""
    var lock_wait_secs: UInt64
    """The lock wait added to each deadline."""

    def __init__(out self, var tool: Self.T, lock_wait_secs: UInt64):
        """An installer running `dnf` through `tool`, each call given `lock_wait_secs` on top of its step's deadline."""
        self.tool = tool^
        self.lock_wait_secs = lock_wait_secs

    def name(self) -> String:
        return "dnf"

    def upgrade(self, upgrade: Upgrade) raises KindError:
        try:
            self._run(upgrade)
        except why:
            raise install_failed(why)

    def _upgrade_with(
        self, what: String, extra: List[String], excludes: List[String], packages: List[String]
    ) raises String:
        """Runs `dnf -y -q upgrade` with `extra` and then `excludes` and `packages`."""
        var args = List[String]()
        args.append("-y")
        args.append("-q")
        args.append("upgrade")
        for i in range(len(extra)):
            args.append(extra[i])
        for i in range(len(excludes)):
            args.append(excludes[i])
        for i in range(len(packages)):
            args.append(packages[i])
        var codes = List[Int]()
        codes.append(0)
        _ = listing(self.tool, what, DNF, args, codes, with_lock(INSTALL_DEADLINE_SECS, self.lock_wait_secs))

    def _kernels(self, own: List[String]) raises String -> List[String]:
        """The kernel packages `dnf check-update` lists that hostkeeper does not install, once each, in the order listed."""
        var args = List[String]()
        args.append("check-update")
        args.append("-q")
        var codes = List[Int]()
        codes.append(0)
        codes.append(UPDATES_AVAILABLE)
        var listed = listing(
            self.tool, "dnf check-update", DNF, args, codes, with_lock(LIST_DEADLINE_SECS, self.lock_wait_secs)
        )
        var parsed = parse_dnf_check_update(listed[1])
        var known = DNF_KERNELS()
        var kernels = List[String]()
        for i in range(len(parsed.updates)):
            ref name = parsed.updates[i].name
            if contains_name(known, name) and not contains_name(own, name) and not contains_name(kernels, name):
                kernels.append(name.copy())
        return kernels^

    def _run(self, upgrade: Upgrade) raises String:
        var excludes = _excludes(upgrade.own_packages)
        var none = List[String]()
        if upgrade.scope == LinuxScope(LinuxScope.ALL):
            self._upgrade_with("dnf upgrade", none, excludes, none)
            return
        var security = List[String]()
        security.append("--security")
        self._upgrade_with("dnf upgrade --security", security, excludes, none)
        var kernels = self._kernels(upgrade.own_packages)
        if len(kernels) == 0:
            return
        self._upgrade_with("dnf upgrade kernel", none, excludes, kernels)


def dnf_at_host(lock_wait_secs: UInt64) -> DnfUpgrade[ProcessToolRunner]:
    """The installer of this host: `DNF`, the listing given `LIST_DEADLINE_SECS` and the upgrade `INSTALL_DEADLINE_SECS`, each plus
    `lock_wait_secs`."""
    return DnfUpgrade[ProcessToolRunner](ProcessToolRunner.in_c_locale(), lock_wait_secs)
