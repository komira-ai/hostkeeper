# =============================================================================
# hook_services.mojo -- the services of a host as the check of the Linux kinds reads their health.
# =============================================================================
#
# The port of `HostServices` of crates/hostkeeper-daemon/src/maintenance_hook/linux.rs lines 100 to 143: the services of a host's package
# directory, each observed by the daemon's observer as a status read observes it (`observer.observe`); a service the observer has no input for
# (no `current`, or a manifest that does not load) is left out, as the heartbeat leaves it out. A packages directory that cannot be read is an
# error naming it (never an empty list: a host whose services nobody looked at does not pass); a missing one holds no service.
#
# Deviations from the Rust: the observer's four ports are type parameters (`HostServices[M, P, H, E]`, where the Rust holds an
# `Arc<Observer>`); a copy of the observer shares its digest cache; the error is a `String` ("<packages>: <the io error>").
# =============================================================================

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_config.names import ServiceName
from hostkeeper_observe.beat import beat_health
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ExpectedExe, HealthClient, ProcessProbe, ServiceManager
from hostkeeper_proto.agent import Health

from hostkeeper_daemon_maintenance.hook_linux_check import ServiceHealth

from hostkeeper_daemon.installed import service_dirs
from hostkeeper_daemon.observer import observe


struct HostServices[M: ServiceManager, P: ProcessProbe, H: HealthClient, E: ExpectedExe](
    ServiceHealth, Copyable, Movable
):
    """The installed services of a host, with the health the heartbeat reports for each."""

    var packages: String
    """The package directory."""
    var binaries: String
    """hostkeeper's own binary directory (`selfupdate_consts.binary_dir(state_dir)`)."""
    var own: HostkeeperVersion
    """The version of the daemon, which a manifest's floor is read against."""
    var observer: Observer[Self.M, Self.P, Self.H, Self.E]
    """The observer (copies share its cache)."""

    def __init__(
        out self,
        packages: String,
        binaries: String,
        own: HostkeeperVersion,
        var observer: Observer[Self.M, Self.P, Self.H, Self.E],
    ):
        self.packages = packages.copy()
        self.binaries = binaries.copy()
        self.own = own.copy()
        self.observer = observer^

    def services(self) raises String -> List[Tuple[String, Health]]:
        """Each installed service's name and its health (`beat_health` of its observation), in name order; the error is
        "<packages>: <why>" when the directory cannot be listed."""
        var names = List[ServiceName]()
        try:
            names = service_dirs(self.packages)
        except e:
            raise self.packages + ": " + String(e)
        var out = List[Tuple[String, Health]]()
        for i in range(len(names)):
            var seen = observe(self.observer, self.packages, self.binaries, self.own, names[i])
            if not seen:
                continue
            out.append((String(names[i].as_str()), beat_health(seen.value())[0]))
        return out^
