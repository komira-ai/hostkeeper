# =============================================================================
# repository_wait.mojo -- the ports of the repository installer, and the wait for the package manager's lock
# (packages-repositories.md section 4.5).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/wait.rs, and of the fields of `RepositoryInstaller` (mod.rs). A tool
# with no lock timeout of its own (`dpkg --purge`, `apt-mark`) that finds the lock held is tried again every
# `LOCK_POLL_SECS` on the installer's `Pause`, for at most the installer's `lock_wait_secs`; the wait is reported when it begins
# and every `LOCK_REPORT_SECS` after (`Pause.lock_wait`). A lock still held at the bound is `package_manager_busy`: deferred,
# the host's condition, never the release's. `apt-get` waits for the lock itself, for the same bound
# (`DPkg::Lock::Timeout`, `apt`).
#
# Deviations from the Rust: the steps are free functions of `Ports` (the fields of the Rust `RepositoryInstaller`: its
# ports are type parameters, and the lock, the entries and the directories are held by value), which the struct
# `RepositoryInstaller` (`repository_installer`) calls; the Rust closure `once` of `waiting` is data, `Once`: the tool run to
# try, and its package, hold and bound. There is one backend, `Apt`.
# =============================================================================

from hostkeeper_install.apt import Apt
from hostkeeper_install.repository import HostDirs
from hostkeeper_install.repository_backend import Purged
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_install.repository_mirror import Mirror
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_record import Records
from hostkeeper_install.repository_tools import LockWait, Pause, Tool, Tools

comptime LOCK_POLL_SECS: UInt64 = 2
"""The seconds between two tries of a tool whose lock is held."""

comptime LOCK_REPORT_SECS: UInt64 = 30
"""The seconds between two reports of a wait that goes on."""


struct Ports[T: Tools, R: Records, P: Pause, M: Mirror](Copyable, Movable):
    """The repository installer of the `apt` backend, with the host's ports."""

    var tools: Self.T
    """Runs the tools."""
    var records: Self.R
    """The services' records."""
    var lock: InstallerLock
    """The host-wide installer lock."""
    var repositories: Repositories
    """The host's repository entries."""
    var dirs: HostDirs
    """Where the installer works."""
    var pause: Self.P
    """The clock a wait for the package manager's lock pauses on, and where it is reported."""
    var lock_wait_secs: UInt64
    """The seconds a step waits at most for the package manager's lock, on top of the bound of the tool run that waits (the
    daemon's `--package-lock-wait-secs`)."""
    var mirror: Optional[Self.M]
    """Fills the mirror of a private repository; `None` on a host that has none."""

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
        self.tools = tools^
        self.records = records^
        self.lock = lock^
        self.repositories = repositories^
        self.dirs = dirs^
        self.pause = pause^
        self.lock_wait_secs = lock_wait_secs
        self.mirror = mirror^


struct Once(Copyable, Movable):
    """One try of a tool that takes the package manager's lock: the purge, or the hold or release of a package."""

    comptime PURGE: Int = 0
    """`dpkg --purge` of the package."""
    comptime HOLD: Int = 1
    """`apt-mark hold` or `unhold` of the package."""
    var kind: Int
    """`PURGE` or `HOLD`."""
    var package: String
    """The package."""
    var hold: Bool
    """`HOLD`: held (`True`) or released (`False`)."""
    var bound: UInt64
    """The bound of the tool run."""

    def __init__(out self, kind: Int, package: String, hold: Bool, bound: UInt64):
        self.kind = kind
        self.package = package.copy()
        self.hold = hold
        self.bound = bound

    def tool(self) -> Tool:
        """The tool the try runs."""
        if self.kind == Self.PURGE:
            return Tool.DPKG
        return Tool.APT_MARK


def _once[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], once: Once) raises Failure -> Optional[String]:
    """Tries `once`: `None` when it ran, the tool's last line, which names the holder, when the lock was held."""
    var apt = Apt()
    if once.kind == Once.PURGE:
        var purged = apt.purge(ports.tools, once.package, once.bound)
        if purged.kind == Purged.DONE:
            return None
        return Optional[String](purged.holder.copy())
    try:
        apt.hold(ports.tools, once.package, once.hold, once.bound)
    except f:
        if f.reason() == Reason.PACKAGE_MANAGER_BUSY:
            return Optional[String](f.detail())
        raise f^
    return None


def waiting[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], once: Once) raises Failure:
    """Runs `once` until it is not busy, waiting `LOCK_POLL_SECS` between two tries (less for the last pause, so the wait is
    the whole bound and never more) for `lock_wait_secs` in all; a wait is reported at its first second and every
    `LOCK_REPORT_SECS` after. A lock still held once the bound is waited is `package_manager_busy`; any other failure of a
    try ends the wait as it is."""
    var waited: UInt64 = 0
    while True:
        var busy = _once(ports, once)
        if not busy:
            return
        var holder = busy.take()
        var left: UInt64 = 0
        if ports.lock_wait_secs > waited:
            left = ports.lock_wait_secs - waited
        if left == 0:
            raise Failure(
                Reason.PACKAGE_MANAGER_BUSY,
                "the package manager's lock was held for "
                + String(waited)
                + "s of "
                + String(ports.lock_wait_secs)
                + "s ("
                + once.tool().name()
                + "): "
                + holder,
            )
        if waited % LOCK_REPORT_SECS == 0:
            ports.pause.lock_wait(LockWait(once.tool(), waited, ports.lock_wait_secs, holder))
        var pause = LOCK_POLL_SECS
        if left < pause:
            pause = left
        ports.pause.pause(pause)
        waited += pause


def hold_waiting[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], package: String, hold: Bool, bound: UInt64) raises Failure:
    """`apt-mark hold` or `unhold` of `package`, tried again while the lock is held."""
    waiting(ports, Once(Once.HOLD, package, hold, bound))
