# =============================================================================
# macos_pkg.mojo -- the `macos-pkg` installer's ports on a Mac: its signers file, its host and its tools.
# =============================================================================
#
# The port of the head of crates/hostkeeper-daemon/src/macos_pkg.rs (lines 1 to 110): `MacosPkgPorts`, `ports` and `announced`.
# What the daemon runs for a `macos-pkg` entry (the Rust `Repository::{stage_pkg, activate_pkg, remove_pkg, drift_pkg}`) is
# `repository_pkg`, `repository_switch` and `repository_stage`, which take these ports from `RepositoryPorts.macos_pkg`.
#
# `MacosPkgPorts` is present only on a Mac that announces the installer: this build is for macOS, `/usr/sbin/installer` and
# `/usr/sbin/pkgutil` are files under the host's root, and the signers file named at least one signer. A host without them has
# none, and the steps for a `macos-pkg` entry raise a `Failure` of the reason `io_error` whose detail is `NO_MACOS_PKG`.
#
# Deviations from the Rust:
#   * The tools are not a field: the daemon runs the host's (`HostTools`, a type with no state), where the Rust holds an
#     `Arc<dyn Tools>` that is none on a build for another platform (`ports` takes `macos`, whether this build is for macOS).
#   * `seen` (the Rust `Mutex<BTreeMap<String, Seen>>`) is `SeenServices`, a handle to the services' `Seen`s, whose copies share
#     them: `take` a service's, observe, `put` it back.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_install.announce import Announcement
from hostkeeper_install.host import Host
from hostkeeper_install.macos_drift import Seen
from hostkeeper_install.macos_order import announces
from hostkeeper_install.macos_signers import Signers
from hostkeeper_release.installer import Installer

comptime NO_MACOS_PKG = "this daemon runs no macos-pkg installer: it is no Mac with a signers file, installer and pkgutil"
"""What a step for a `macos-pkg` entry says on a host that has no such installer."""


struct _SeenCell(Movable):
    var lock: SpinMutex
    var services: List[String]
    var seen: List[Seen]

    def __init__(out self):
        self.lock = SpinMutex()
        self.services = List[String]()
        self.seen = List[Seen]()


struct SeenServices(Copyable, Movable):
    """What the observer saw of the files of each service's installed package, between heartbeats. A handle: copies share it."""

    var _cell: ArcPointer[_SeenCell]

    def __init__(out self):
        self._cell = ArcPointer[_SeenCell](_SeenCell())

    def take(self, service: String) -> Seen:
        """The `Seen` of `service`, taken out of the handle (an empty one for a service not seen yet); `put` gives it back."""
        self._cell[].lock.lock()
        var found = Seen()
        for i in range(len(self._cell[].services)):
            if self._cell[].services[i] == service:
                found = self._cell[].seen.pop(i)
                _ = self._cell[].services.pop(i)
                break
        self._cell[].lock.unlock()
        return found^

    def put(self, service: String, var seen: Seen):
        """Keeps `seen` as what was seen of `service`."""
        self._cell[].lock.lock()
        self._cell[].services.append(service.copy())
        self._cell[].seen.append(seen^)
        self._cell[].lock.unlock()


struct MacosPkgPorts(Copyable, Movable):
    """What the `macos-pkg` installer works with on a Mac: the host, the signers file's signers, and what the observer saw."""

    var host: Host
    """The host's file system, under `/` on a Mac."""
    var signers: Signers
    """The signers of the host's signers file."""
    var seen: SeenServices
    """What the observer saw of each service's files, kept between heartbeats."""

    def __init__(out self, var host: Host, var signers: Signers):
        self.host = host^
        self.signers = signers^
        self.seen = SeenServices()


def ports(macos: Bool, var host: Host, var signers: Optional[Signers]) -> Optional[MacosPkgPorts]:
    """The ports of the `macos-pkg` installer of a host: none unless this build is for macOS (`macos`), and unless the host
    announces it (`announces`: `installer` and `pkgutil` are files under `host` and the signers file named a signer)."""
    if not macos or not announces(host, signers):
        return Optional[MacosPkgPorts]()
    return Optional[MacosPkgPorts](MacosPkgPorts(host^, signers.take()))


def announced(var announcement: Announcement, ports: Optional[MacosPkgPorts]) -> Announcement:
    """`announcement`, with `macos-pkg` added when the host has the installer's ports."""
    if ports:
        announcement.installers.append(Installer.MACOS_PKG)
    return announcement^
