# =============================================================================
# hook_linux_check.mojo -- the check of the Linux kinds of the maintenance hook: what `verify` reads and the first wrong fact it names.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux.rs lines 1-310 (the check; design: docs/design/maintenance-updates.md, section 5.6):
# `LinuxCheck`, `ServiceHealth` and the six reasons. `verify` is the check put in front of the kinds that install and reboot (`hook_linux_kinds`).
# What it reads: the collectors of the maintenance look, run again (the host's facts: `uname -r` and the newest kernel under /lib/modules; the
# reboot the host says it needs; for `linux` the updates its package manager lists under the order's `linux_scope`, leaving out the packages
# hostkeeper installs), and the health of every installed service as its heartbeat reports it (`ServiceHealth`). What it fails on, the first
# wrong fact in this order, each named in the detail (which the hook bounds to MAX_DETAIL):
#   the running kernel is older than the newest installed       -> REASON_KERNEL_NOT_NEWEST
#   the host still says it needs a reboot                       -> REASON_REBOOT_NEEDED
#   for `linux`: an update of the order's scope is still due    -> REASON_UPDATE_DUE
#   an installed service is unhealthy, absent or silent         -> REASON_SERVICE_UNHEALTHY
# A collector that cannot read the host fails REASON_FACTS_UNREADABLE naming it as a failed look does; services whose health cannot be listed fail
# REASON_HEALTH_UNREADABLE. A `reboot` kind in a run that also holds `linux` checks nothing more (the hook checks `linux` first, and that check is the
# `reboot` check and more, so the host is read once).
#
# Deviations from the Rust:
#   * the five parts are type parameters (`LinuxCheck[H, R, P, O, S]`), the package collector an `Optional[P]`; `package_if_any` makes it from the
#     closed `PackageCollector` (decision S8);
#   * `HostServices` and `LinuxCheck.at_host` are the daemon's (`hook_services`, `hook_linux_host`: they need the daemon's adapters, observer and placement);
#   * `Look.own_packages` is a byte-sorted unique `List[String]`; the first-due search returns an index (a Mojo list element is not borrowed);
#   * the order's scope is the wire number of `Maintain.linux_scope`: 2 (all) is `LinuxScope.ALL`, anything else `LinuxScope SECURITY`;
#   * a health number the proto does not know is worded `silent` (not well), where the Rust enum has no such value.
# =============================================================================

from hostkeeper_proto.agent import Health
from hostkeeper_proto.agent_maintenance import LinuxScope as WireScope, MaintenanceKind as WireKind

from hostkeeper_daemon_maintenance.collect import Collector, Look, Section
from hostkeeper_daemon_maintenance.collect_listing import LockWaiter
from hostkeeper_daemon_maintenance.collectors import PackageCollector
from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.hook_linux_kinds import KindCheck
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.own import OwnPackages
from hostkeeper_daemon_maintenance.tool_runner import ToolRunner
from hostkeeper_daemon_maintenance.versions import compare_versions

comptime REASON_FACTS_UNREADABLE: String = "facts_unreadable"
"""A collector (or the own-package list) that could not read the host."""
comptime REASON_KERNEL_NOT_NEWEST: String = "kernel_not_newest"
"""The running kernel is older than the newest installed."""
comptime REASON_REBOOT_NEEDED: String = "reboot_needed"
"""The host still says it needs a reboot."""
comptime REASON_UPDATE_DUE: String = "update_due"
"""An update of the order's scope is still due."""
comptime REASON_SERVICE_UNHEALTHY: String = "service_unhealthy"
"""An installed service is unhealthy, absent or silent."""
comptime REASON_HEALTH_UNREADABLE: String = "health_unreadable"
"""The services' health could not be listed."""


trait ServiceHealth(Copyable, Deinitable, Movable):
    """The health of every installed service, as its heartbeat reports it."""

    def services(self) raises String -> List[Tuple[String, Health]]:
        """Each installed service's name and its health, in name order; the error is why the list could not be made."""
        ...


struct LinuxCheck[H: Collector, R: Collector, P: Collector, O: OwnPackages, S: ServiceHealth](
    KindCheck, Copyable, Movable
):
    """The check of the Linux kinds: what it reads, as ports."""

    var host: Self.H
    """The collector `host`."""
    var reboot: Self.R
    """The collector `reboot`."""
    var packages: Optional[Self.P]
    """The package manager's collector; none on a host with none."""
    var own: Self.O
    """The packages hostkeeper installs."""
    var services: Self.S
    """The services' health."""

    def __init__(
        out self,
        var host: Self.H,
        var reboot: Self.R,
        var packages: Optional[Self.P],
        var own: Self.O,
        var services: Self.S,
    ):
        self.host = host^
        self.reboot = reboot^
        self.packages = packages^
        self.own = own^
        self.services = services^

    def verify(self, kind: Kind, params: MaintainParams) raises KindError:
        """Checks `kind` of the run `params`: the first wrong fact fails (`KindError.failed`)."""
        if kind == Kind.reboot():
            var held = params.kinds()
            for i in range(len(held)):
                if held[i] == Kind.linux():
                    return
        var scope = _scope_of(params)
        var none = Look(scope, List[String]())
        var host = _collect(self.host, none)
        var running = host.host.running_kernel.copy()
        var newest = host.host.newest_kernel.copy()
        if compare_versions(running, newest) < 0:
            raise _failed(
                REASON_KERNEL_NOT_NEWEST, "the host runs kernel " + running + ", and " + newest + " is installed"
            )
        var reboot = _collect(self.reboot, none)
        var needed = _first_due(reboot, WireKind.MAINTENANCE_KIND_REBOOT)
        if needed:
            raise _failed(REASON_REBOOT_NEEDED, "the host still needs a reboot: " + reboot.due[needed.value()].label)
        if kind == Kind.linux() and self.packages:
            var names = List[String]()
            try:
                names = self.own.names()
            except why:
                raise _failed(REASON_FACTS_UNREADABLE, "own packages: " + why)
            var look = Look(scope, names^)
            var updates = _collect(self.packages.value(), look)
            var due = _first_due(updates, WireKind.MAINTENANCE_KIND_LINUX)
            if due:
                ref item = updates.due[due.value()]
                raise _failed(REASON_UPDATE_DUE, item.label + " " + item.to + " is still due")
        var services = List[Tuple[String, Health]]()
        try:
            services = self.services.services()
        except why:
            raise _failed(REASON_HEALTH_UNREADABLE, why)
        for i in range(len(services)):
            var word = _word(services[i][1])
            if word:
                raise _failed(REASON_SERVICE_UNHEALTHY, "the service " + services[i][0] + " is " + word.value())


def package_if_any[
    T: ToolRunner, W: LockWaiter
](var collector: PackageCollector[T, W]) -> Optional[PackageCollector[T, W]]:
    """None when the host has no package manager, else the collector."""
    if collector.is_none():
        return Optional[PackageCollector[T, W]]()
    return Optional[PackageCollector[T, W]](collector^)


def _scope_of(params: MaintainParams) -> LinuxScope:
    """The scope of the run `params`: all for `LINUX_SCOPE_ALL`, else security, the default."""
    if params.maintain().linux_scope.value == WireScope.LINUX_SCOPE_ALL:
        return LinuxScope(LinuxScope.ALL)
    return LinuxScope(LinuxScope.SECURITY)


def _collect[C: Collector](collector: C, look: Look) raises KindError -> Section:
    """What `collector` finds under `look`, or the failure naming it."""
    try:
        return collector.collect(look)
    except reason:
        raise _failed(REASON_FACTS_UNREADABLE, collector.name() + ": " + reason)


def _first_due(section: Section, kind: Int) -> Optional[Int]:
    """The index of the first item of `section` due of `kind`."""
    for i in range(len(section.due)):
        if section.due[i].kind.value == kind:
            return Optional[Int](i)
    return None


def _failed(reason: String, detail: String) -> KindError:
    return KindError.failed(reason, detail)


def _word(health: Health) -> Optional[String]:
    """How a service that is not well is worded; none for healthy and for no health check."""
    if health.value == Health.HEALTH_HEALTHY or health.value == Health.HEALTH_UNSPECIFIED:
        return None
    if health.value == Health.HEALTH_UNHEALTHY:
        return Optional[String]("unhealthy")
    if health.value == Health.HEALTH_ABSENT:
        return Optional[String]("absent")
    return Optional[String]("silent")
