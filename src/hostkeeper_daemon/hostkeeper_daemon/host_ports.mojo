# =============================================================================
# host_ports.mojo -- the ports of the host the daemon runs on, made from the host's files.
# =============================================================================
#
# The port of `host_ports`, `announced` and `say_announced` of crates/hostkeeper-daemon/src/cli.rs (lines 830 to 965). The
# Rust builds one `Ports` over the platform's `Adapters`; here the part that comes from the host's files is `host_parts`, and the
# platform's bundle is `SystemdPorts.host()` or `OpenrcPorts.host()` over it (`host_ports_systemd`, `host_ports_openrc`).
#
# What `host_parts` does, in the Rust order:
#   * decides the installers every host announces and its family from the host's `os-release` under the `os_root` of the files
#     (`hostkeeper_install.announce`);
#   * reads the stores file (`hostkeeper_package.stores`, root's): a file that is not sound is `StartError.stores`; one that is
#     not there gives no store;
#   * reads the directory of repository entries (`repositories.load`, root's): one that is not sound is
#     `StartError.repositories`;
#   * reads the signers file on a Mac (`load_signers`, root's): one that is not sound is `StartError.macos_pkg`; with its tools
#     (`/usr/sbin/installer` and `pkgutil` under the root) the host announces `macos-pkg` and holds its installer's ports;
#   * adds the native repository installer to the announcement when the host may run it, and says the announcement once on
#     standard error (`say_announced`);
#   * makes the repository installer's ports: the packages directory, the host's root `/`, the entries, root as the owner, the
#     package lock waited for `settings.package_lock_wait_secs`, and, with a repository directory, the directory the
#     coordinator's sets are written to (`Managed`).
#
# Deviations from the Rust:
#   * The coordinator mirror (`mirror::over_coordinator`) and the coordinator's package fetcher, the Mac's `.pkg` store and CA
#     bundle are not built: they come with the Links row (step H18) and the Mac's fetcher. So `config` and `own_version` are not read by `host_parts`; they are kept in its signature for H18.
#     `Fetch` is `NoPackages`, as `SystemdPorts` and `OpenrcPorts` say.
#   * `host_ports_systemd` and `host_ports_openrc` take the runners of the unit control (and, for OpenRC, of the observer's
#     status), so a test passes a `FakeCommandRunner` as the Rust tests pass fake launchers to `Adapters::linux`.
# =============================================================================

from std.sys import CompilationTarget

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_install.announce import Announcement, OsHost, announce
from hostkeeper_install.host import Host, Ids
from hostkeeper_install.macos_signers import Signers
from hostkeeper_install.macos_signers import load as load_macos_signers
from hostkeeper_install.version_fs import Owner
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_package.stores import load as load_stores

from hostkeeper_daemon.host_files import HostFiles
from hostkeeper_daemon.macos_pkg import announced as macos_pkg_announced
from hostkeeper_daemon.macos_pkg import ports as macos_pkg_ports
from hostkeeper_daemon.ports import HostParts
from hostkeeper_daemon.ports_openrc import OpenrcPorts
from hostkeeper_daemon.ports_systemd import SystemdPorts
from hostkeeper_daemon.repositories import announced as repository_announced
from hostkeeper_daemon.repositories import capable
from hostkeeper_daemon.repositories import load as load_repositories
from hostkeeper_daemon.repository_ports import RepositoryPorts
from hostkeeper_daemon.repository_shared import Managed
from hostkeeper_daemon.settings import ROOT_UID, Settings
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.streams import Stream


def announced(os_root: String) -> Announcement:
    """The installers every host announces, and its family, decided from the host's `os-release` under `os_root`
    (`hostkeeper_install.announce`)."""
    return announce(OsHost(CompilationTarget.is_macos(), os_root.copy()))


def say_announced(announcement: Announcement, err: Stream):
    """Says once on `err` the installers the daemon announces, the native ones added, and the family."""
    var names = String()
    var first = True
    for name in announcement.names():
        if not first:
            names += ", "
        names += name
        first = False
    var family = String("none")
    if announcement.family:
        family = announcement.family.value().as_str()
    err.put("hostkeeper daemon: announces the installers " + names + "; the os-release family is " + family + "\n")


def load_signers(files: HostFiles, owner_uid: UInt32) raises StartError -> Optional[Signers]:
    """The signers file of `files`, which `owner_uid` must own: none on a host that names no such file (Linux) or has none there;
    `StartError.macos_pkg` on every refusal of `hostkeeper_install.macos_signers.load`."""
    if not files.macos_pkg_signers:
        return Optional[Signers]()
    try:
        return load_macos_signers(files.macos_pkg_signers.value(), owner_uid)
    except source:
        raise StartError.macos_pkg(files.macos_pkg_signers.value(), String(source))


def host_parts(
    config: DaemonConfig, settings: Settings, files: HostFiles, own_version: HostkeeperVersion
) raises StartError -> HostParts:
    """What both Linux platforms get from the host's files: the announcement and the repository installer's ports. `Err` when the
    stores file of `files` is not sound (`StartError.stores`; one that is not there gives no store) or the repository directory
    is not (`StartError.repositories`)."""
    var announcement = announced(files.os_root)
    try:
        _ = load_stores(files.stores, ROOT_UID)
    except source:
        raise StartError.stores(files.stores, String(source))
    var signers = load_signers(files, ROOT_UID)
    var macos_pkg = macos_pkg_ports(Bool(files.macos_pkg_signers), Host(files.os_root.copy(), Ids.mac()), signers^)
    var repositories = load_repositories(files.repositories, ROOT_UID)
    announcement = repository_announced(announcement, files.os_root, repositories)
    announcement = macos_pkg_announced(announcement^, macos_pkg)
    say_announced(announcement, Stream.fd(Int32(2)))
    var repository = RepositoryPorts(settings.packages_dir, String("/"), repositories^, Owner.root()).with_lock_wait_secs(
        settings.package_lock_wait_secs
    )
    if macos_pkg:
        repository = repository^.with_macos_pkg(macos_pkg.take())
    if files.repositories:
        var managed = Managed(files.repositories.value().copy(), ROOT_UID, capable(announcement, files.os_root))
        return HostParts(announcement^, repository^.with_managed(managed^))
    return HostParts(announcement^, repository^)


def host_ports_systemd[
    R: CommandRunner
](
    config: DaemonConfig,
    settings: Settings,
    files: HostFiles,
    own_version: HostkeeperVersion,
    var systemctl: R,
) raises StartError -> SystemdPorts[R]:
    """The ports of a Linux host under systemd, over the files of the host (the Rust `Adapters::linux` then `host_ports`): the
    unit control runs its `systemctl` commands through `systemctl`."""
    var parts = host_parts(config, settings, files, own_version)
    return SystemdPorts[R].host(settings, own_version, parts, systemctl^)


def host_ports_openrc[
    R: CommandRunner, S: CommandRunner
](
    config: DaemonConfig,
    settings: Settings,
    files: HostFiles,
    own_version: HostkeeperVersion,
    var rc_service: R,
    var status: S,
) raises StartError -> OpenrcPorts[R, S]:
    """The ports of an Alpine host under OpenRC, over the files of the host (the Rust `Adapters::openrc` then `host_ports`): the
    unit control runs its `rc-service` commands through `rc_service`, and the observer asks `rc-service <service> status`
    through `status`."""
    var parts = host_parts(config, settings, files, own_version)
    return OpenrcPorts[R, S].host(settings, own_version, parts, rc_service^, status^)
