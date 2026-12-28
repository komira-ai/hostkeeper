# =============================================================================
# repository_installer.mojo -- the repository installer of the `apt` backend with the host's ports: the struct the daemon
# and the tests call the steps of.
# =============================================================================
#
# The port of `RepositoryInstaller` of crates/hostkeeper-install/src/repository/mod.rs. The steps are the free functions of
# `repository_stage`, `repository_activate` and `repository_remove`, over the `Ports` of `repository_wait`; the methods here
# call them. A host with no mirror gives `NoMirror` as its mirror port.
#
# Deviations from the Rust: the ports are type parameters held by value (they are handles), and the backend is `Apt`, the
# one backend there is.
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_install.repository import Activated, Drift, HostDirs, Order, Removed, Staged, retire as retire_dir
from hostkeeper_install.repository_activate import activate as activate_step
from hostkeeper_install.repository_config import Repositories, Repository
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_install.repository_mirror import Mirror, MirrorError
from hostkeeper_install.repository_outcome import Failure
from hostkeeper_install.repository_record import Records
from hostkeeper_install.repository_remove import drift as drift_step, remove as remove_step
from hostkeeper_install.repository_stage import pin_of as pin_of_step, stage as stage_step
from hostkeeper_install.repository_tools import Pause, Tools
from hostkeeper_install.repository_wait import Ports


struct NoMirror(Copyable, Mirror, Movable):
    """The mirror port of a host that has none: a repository read from a mirror then defers before this is asked."""

    def __init__(out self):
        pass

    def index(self, repository: Repository, architecture: String) raises MirrorError:
        raise MirrorError.unreachable("this host has no mirror")

    def pool(self, repository: Repository, filename: String, sha256: String, size: UInt64) raises MirrorError:
        raise MirrorError.unreachable("this host has no mirror")


struct RepositoryInstaller[T: Tools, R: Records, P: Pause, M: Mirror](Copyable, Movable):
    """The repository installer of the `apt` backend, with the host's ports."""

    var ports: Ports[Self.T, Self.R, Self.P, Self.M]
    """The tools, the records, the lock, the entries, the directories, the pause and the mirror."""

    def __init__(
        out self,
        var tools: Self.T,
        var records: Self.R,
        var lock: InstallerLock,
        var repositories: Repositories,
        var dirs: HostDirs,
        var pause: Self.P,
        lock_wait_secs: UInt64,
        var mirror: Optional[Self.M],
    ):
        self.ports = Ports[Self.T, Self.R, Self.P, Self.M](
            tools^, records^, lock^, repositories^, dirs^, pause^, lock_wait_secs, mirror^
        )

    def pin_of(self, order: Order) raises Failure -> String:
        """The SHA-256 the repository's index gives for `order`'s package version, nothing downloaded."""
        return pin_of_step(self.ports, order)

    def stage(self, order: Order, staging: String) raises Failure -> Staged:
        """Makes `order`'s version in `staging`, an empty directory the core made."""
        return stage_step(self.ports, order, staging)

    def activate(self, order: Order, dir: String) raises Failure -> Activated:
        """Makes the version of `order`, staged in `dir`, the installed one."""
        return activate_step(self.ports, order, dir)

    def remove(self, service: ServiceName, remove_secs: UInt64) raises Failure -> Removed:
        """Takes `service`'s package off the host, as its record names it."""
        return remove_step(self.ports, service, remove_secs)

    def drift(self, service: ServiceName, package: String, bound: UInt64) raises Failure -> Optional[Drift]:
        """The drift of `service`, whose manifest names `package`, at this heartbeat."""
        return drift_step(self.ports, service, package, bound)

    def retire(self, dir: String) raises Failure:
        """Deletes a version directory that is neither `current` nor `previous`, and its seal beside it; runs no tool."""
        retire_dir(dir)
