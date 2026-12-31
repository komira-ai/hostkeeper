# =============================================================================
# reboot_check.mojo -- what a Linux host says after an install: whether it needs a reboot, and which kernel it runs.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_linux/kinds.rs lines 1-135 (`KERNEL_LABEL`, `is_reboot`, `RebootCheck`). The
# check asks the collectors of the maintenance look that read the host's reboot and kernel, under a look of the security scope with
# no own packages (neither collector reads either): `needed()` asks the host's facts FIRST (a newer kernel installed than the running
# one needs a reboot, so needrestart never runs then) and then `RebootNeed` (`/run/reboot-required`, `needrestart -b`,
# `needs-restarting -r`); a collector that cannot read the host is `REASON_REBOOT_CHECK_FAILED` naming it ("host: ..." / "reboot:
# ..."). `running()` is the running kernel's release once no newer one is installed: `REASON_KERNEL_UNREADABLE` when the host's facts
# cannot be read, `REASON_NEW_KERNEL_NOT_RUNNING` ("the kernel <running> runs; <newest> is installed") when a newer one is installed.
#
# Deviations from the Rust: `RebootCheck[H, N]` is generic over the two collectors' runners (no `Box<dyn Collector>`); the loop over
# the two collectors is two explicit calls; `at_host()` is `reboot_check_at_host()` (over the collectors' own C-locale runners, D2).
# =============================================================================

from hostkeeper_proto.agent_maintenance import DueItem, MaintenanceKind as WireKind

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.host import HostFacts, host_facts_at_host
from hostkeeper_daemon_maintenance.linux import (
    REASON_KERNEL_UNREADABLE,
    REASON_NEW_KERNEL_NOT_RUNNING,
    REASON_REBOOT_CHECK_FAILED,
)
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.reboot import RebootNeed, reboot_need_at_host
from hostkeeper_daemon_maintenance.tool_runner import ProcessToolRunner, ToolRunner

comptime KERNEL_LABEL: String = "kernel"
"""The label of the reboot item the host's facts make due for a kernel installed and not running."""


def is_reboot(item: DueItem) -> Bool:
    """Whether `item` is a due reboot."""
    return item.kind == WireKind(WireKind.MAINTENANCE_KIND_REBOOT)


def _look() -> Look:
    """The look of the check: neither collector reads the scope or the own packages of its look."""
    return Look(LinuxScope(LinuxScope.SECURITY), List[String]())


def _any_reboot(section: Section) -> Bool:
    for i in range(len(section.due)):
        if is_reboot(section.due[i]):
            return True
    return False


def _collect_for[C: Collector](collector: C, look: Look, reason: String) raises KindError -> Section:
    """What `collector` reads of the host; a failure is `reason` with the collector's name and why."""
    try:
        return collector.collect(look)
    except why:
        raise KindError.failed(reason, collector.name() + ": " + why)


struct RebootCheck[H: ToolRunner, N: ToolRunner](Copyable, Movable):
    """What the host says about its reboot and its kernel: the collectors of the maintenance look that read them."""

    var host: HostFacts[Self.H]
    """The running and the newest kernel."""
    var need: RebootNeed[Self.N]
    """The reboot the host asks for."""

    def __init__(out self, var host: HostFacts[Self.H], var need: RebootNeed[Self.N]):
        """The check over `host` (the running and the newest kernel) and `need` (the reboot the host asks for)."""
        self.host = host^
        self.need = need^

    def needed(self) raises KindError -> Bool:
        """Whether the host needs a reboot: either collector holds a due reboot (a newer kernel than the running one is installed,
        `/run/reboot-required`, `needrestart`, `needs-restarting`). `REASON_REBOOT_CHECK_FAILED` when a collector could not read the
        host; the detail names the collector and its reason."""
        var look = _look()
        var reason = String(REASON_REBOOT_CHECK_FAILED)
        if _any_reboot(_collect_for(self.host, look, reason)):
            return True
        return _any_reboot(_collect_for(self.need, look, reason))

    def running(self) raises KindError -> String:
        """The release of the kernel the host runs, once no newer one is installed. `REASON_KERNEL_UNREADABLE` when the host's
        facts could not be read; `REASON_NEW_KERNEL_NOT_RUNNING` when a newer kernel than the running one is installed."""
        var section = _collect_for(self.host, _look(), String(REASON_KERNEL_UNREADABLE))
        for i in range(len(section.due)):
            if is_reboot(section.due[i]) and section.due[i].label == KERNEL_LABEL:
                raise KindError.failed(
                    String(REASON_NEW_KERNEL_NOT_RUNNING),
                    "the kernel "
                    + section.host.running_kernel
                    + " runs; "
                    + section.host.newest_kernel
                    + " is installed",
                )
        return section.host.running_kernel.copy()


def reboot_check_at_host() -> RebootCheck[ProcessToolRunner, ProcessToolRunner]:
    """The check over this host's own programs and files."""
    return RebootCheck[ProcessToolRunner, ProcessToolRunner](host_facts_at_host(), reboot_need_at_host())
