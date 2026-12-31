# =============================================================================
# repository_ports.mojo -- what the repository installer works with on the host: its ports, the pause of a lock wait, the
# drift a repair found.
# =============================================================================
#
# The port of the first 200 lines of crates/hostkeeper-daemon/src/repository.rs: the constants of the repository installer, the
# `RepositoryPorts` it works with (the entries, the directory the coordinator's sets are written to, the packages directory, the
# owner, the host's directories, the installer lock, the `macos-pkg` ports, the mirror of the private repositories, the wait for
# the package manager's lock), `ClockPause` (a pause is a sleep on the daemon's clock, a wait is said in the log), `Repaired`
# (the drift each service's last repository `activate` repaired, until its verdict takes it) and `first_tool_run`.
#
# Deviations from the Rust:
#   * `RepositoryPorts` is a value with handles inside (`SharedRepositories` shares its entries; the lock is a path), not an
#     `Arc` of a struct: the Rust `Arc<RepositoryPorts>` of `RepositoryPush` is a copy here. It is not generic: the mirror's
#     fetch is `NoFetch` until the coordinator link lands (step H18), and `mirror` is none at H20. `with_mirror` takes the
#     mirror itself, as the tests of `mirror` build it.
#   * `LOCK_FILE` is `INSTALLER_LOCK_FILE` (`settings.LOCK_FILE` is the state lock); `DEFER_SECS` is in `own_package_rules` and
#     `DEFAULT_PACKAGE_LOCK_WAIT_SECS` in `settings`, defined once there.
#   * `lock` is the `InstallerLock` of the lock file, not the path (the Rust builds `InstallerLock::new(&ports.lock)` where it is
#     used); the file is not opened until a step takes the lock.
#   * `ClockPause` takes the Rust `Arc<dyn Clock>` and `Arc<dyn Fn(&str)>` as a `StepClock` and a `Log` handle.
#   * `Repaired` is a handle (`ArcPointer` over a list guarded by a `SpinMutex`, which does not poison): the Rust test
#     `the_repaired_drift_is_taken_after_a_panic_poisoned_the_map` has no Mojo counterpart (Mojo has no unwinding).
#   * `first_tool_run` reads the process id through `_sys.getpid` (the link `/proc/self`), 0 where it cannot be read.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName
from hostkeeper_install.repository import Drift, HostDirs
from hostkeeper_install.repository_config import Repositories
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_install.repository_tools import LockWait, Pause
from hostkeeper_install.version_fs import Owner
from hostkeeper_steps.clock import StepClock
from sync import SpinMutex

from hostkeeper_daemon._sys import getpid
from hostkeeper_daemon.alerts import Log, warn_line
from hostkeeper_daemon.fetch_seam import NoFetch
from hostkeeper_daemon.macos_pkg import MacosPkgPorts
from hostkeeper_daemon.mirror import CoordinatorMirror
from hostkeeper_daemon.repository_shared import Managed, SharedRepositories
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS

comptime DRIFT_QUERY_SECS: UInt64 = 30
"""The bound of the heartbeat's read of the installed version (`dpkg-query`), in seconds."""

comptime REMOVE_SECS_WITHOUT_BOUNDS: UInt64 = 120
"""The bound of a purge whose entry names no installer bounds (a version on the host whose `target.json` is gone with its
directory), in seconds."""

comptime REASON_TARGET_CHANGED = "target_changed"
"""The reason of an order whose entry is not the sealed `target.json` of a version already on the host
(packages-lifecycle.md section 6.1)."""

comptime WORK_DIR = "apt"
"""The work directories' parent, beside the packages directory (`/var/lib/hostkeeper/apt` on a host)."""

comptime INSTALLER_LOCK_FILE = "installer.lock"
"""The installer lock's file name, beside the packages directory."""

comptime MIRROR_ROOT = "mirror"
"""The mirrors' parent, beside the packages directory (`/var/lib/hostkeeper/mirror`)."""

comptime WARN_LOCK_WAIT = "lock_wait"
"""The warning of a step of a service whose `dpkg --purge` or `apt-mark` waits for the package manager's lock (apt-get's own wait
is apt's, and not reported), said when the wait begins and every 30 seconds while it lasts:
`hostkeeper daemon: level=warn alert=lock_wait service=<service> tool=<tool> waited_secs=<n> bound_secs=<n>: <the tool's last
line>`."""

comptime ALERT_STAGE_FAILED = "stage_failed"
"""The alert of a stage that failed or deferred, with the failure's reason and detail (apt's own last line): at error level for a
failure, at warn level for a deferral."""


def parent_path(path: String) -> String:
    """(Also used by `repository_push`.) `Path::parent` of `path` with the trailing line ends dropped: its directory, `/` for a path of the root, empty for a bare
    name."""
    var b = path.as_bytes()
    var end = len(b)
    while end > 1 and b[end - 1] == UInt8(ord("/")):
        end -= 1
    var cut = end - 1
    while cut >= 0 and b[cut] != UInt8(ord("/")):
        cut -= 1
    if cut < 0:
        return String()
    if cut == 0:
        return String("/")
    return String(path[byte=:cut])


def beside(state: String, name: String) -> String:
    """`<state>/<name>`; `name` alone when `state` is empty."""
    if state.byte_length() == 0:
        return name.copy()
    if state.endswith("/"):
        return state + name
    return state + "/" + name


struct RepositoryPorts(Copyable, Movable):
    """What the repository installer works with on the host, besides the step launcher and the clock: the host's repository
    entries, read at the start and replaced by each set the coordinator pushes (`repository_push`), the packages directory a
    version is staged in and the owner of what is staged, the host's root and work directories, and the installer lock. Nothing is
    opened or made until a step needs it."""

    var repositories: SharedRepositories
    """The entries of `/etc/hostkeeper/repositories/`; none on a Mac or a host without one. A step takes a snapshot of them at its
    start."""
    var managed: Optional[Managed]
    """The directory the coordinator's sets are written to; none on a Mac, whose daemon takes no set."""
    var packages_dir: String
    """The packages directory, where a version is staged, sealed and published."""
    var owner: Owner
    """The owner of everything staged: `Owner.root()` in the daemon."""
    var dirs: HostDirs
    """The host's root (`/`), the work directories' parent and the mirrors' parent."""
    var lock: InstallerLock
    """The installer lock."""
    var macos_pkg: Optional[MacosPkgPorts]
    """The `macos-pkg` installer's ports, on a Mac that announces it (step H29); none on every other host."""
    var mirror: Optional[CoordinatorMirror[NoFetch]]
    """The mirror of the private repositories; none on a host that reads none (a Mac, and every host until step H18), where a
    private repository's stage defers."""
    var lock_wait_secs: UInt64
    """The seconds a step waits at most for the package manager's lock (`--package-lock-wait-secs`)."""

    def __init__(out self, packages_dir: String, root: String, var repositories: Repositories, owner: Owner):
        """The ports of the host whose root is `root` and whose packages directory is `packages_dir`, everything staged given to
        `owner`: the work directories in `<packages_dir>/../apt`, the lock `<packages_dir>/../installer.lock`, the mirrors
        `<packages_dir>/../mirror`; the lock waited for the default of `--package-lock-wait-secs`."""
        var state = parent_path(packages_dir)
        self.repositories = SharedRepositories(repositories^)
        self.managed = Optional[Managed]()
        self.packages_dir = packages_dir.copy()
        self.owner = owner.copy()
        self.dirs = HostDirs(root, beside(state, WORK_DIR), beside(state, MIRROR_ROOT))
        self.lock = InstallerLock(beside(state, INSTALLER_LOCK_FILE))
        self.macos_pkg = Optional[MacosPkgPorts]()
        self.mirror = Optional[CoordinatorMirror[NoFetch]]()
        self.lock_wait_secs = DEFAULT_PACKAGE_LOCK_WAIT_SECS

    def with_lock_wait_secs(var self, secs: UInt64) -> Self:
        """These ports, a step waiting `secs` at most for the package manager's lock."""
        self.lock_wait_secs = secs
        return self^

    def with_mirror(var self, var mirror: CoordinatorMirror[NoFetch]) -> Self:
        """These ports with the mirror of the private repositories."""
        self.mirror = Optional[CoordinatorMirror[NoFetch]](mirror^)
        return self^

    def with_macos_pkg(var self, var macos_pkg: MacosPkgPorts) -> Self:
        """These ports with the `macos-pkg` installer's."""
        self.macos_pkg = Optional[MacosPkgPorts](macos_pkg^)
        return self^

    def with_managed(var self, var managed: Managed) -> Self:
        """These ports with the directory `managed` names as the one the coordinator's sets are written to."""
        self.managed = Optional[Managed](managed^)
        return self^


struct ClockPause[C: StepClock, L: Log & Deinitable](Pause, Copyable, Movable):
    """The wait for the package manager's lock of a step of a service: a pause is a sleep on the daemon's clock, and a wait is said
    in `log` (`WARN_LOCK_WAIT`)."""

    var clock: Self.C
    var log: Self.L
    var service: String

    def __init__(out self, var clock: Self.C, var log: Self.L, var service: String):
        self.clock = clock^
        self.log = log^
        self.service = service^

    def pause(self, secs: UInt64):
        """Sleeps `secs` seconds on the daemon's clock."""
        self.clock.sleep_secs(secs)

    def lock_wait(self, wait: LockWait):
        """Says the wait: `service=<service> tool=<tool> waited_secs=<n> bound_secs=<n>: <the holder>` as a `lock_wait` warning."""
        var detail = (
            "service="
            + self.service
            + " tool="
            + wait.tool.name()
            + " waited_secs="
            + String(wait.waited_secs)
            + " bound_secs="
            + String(wait.bound_secs)
            + ": "
            + wait.holder
        )
        self.log.line(warn_line(WARN_LOCK_WAIT, detail))


struct _Repair(Copyable, Movable):
    var service: String
    var drift: Drift

    def __init__(out self, var service: String, var drift: Drift):
        self.service = service^
        self.drift = drift^


struct _RepairedCell(Movable):
    var lock: SpinMutex
    var items: List[_Repair]

    def __init__(out self):
        self.lock = SpinMutex()
        self.items = List[_Repair]()


struct Repaired(Copyable, Movable):
    """The drift each service's last `activate` found and repaired, until its update's verdict takes it. A handle: copies share
    one table."""

    var _cell: ArcPointer[_RepairedCell]

    def __init__(out self):
        self._cell = ArcPointer[_RepairedCell](_RepairedCell())

    def record(self, service: ServiceName, drift: Drift):
        """Keeps `drift` as the one `service`'s `activate` repaired, in place of an earlier one."""
        var name = service.as_str()
        self._cell[].lock.lock()
        var at = -1
        for i in range(len(self._cell[].items)):
            if self._cell[].items[i].service == name:
                at = i
        if at >= 0:
            self._cell[].items[at].drift = drift.copy()
        else:
            self._cell[].items.append(_Repair(name^, drift.copy()))
        self._cell[].lock.unlock()

    def take(self, service: ServiceName) -> Optional[Drift]:
        """The drift `service`'s last `activate` repaired, taken: the update that ran it ends `Succeeded` with the reason
        `drift_repaired`. Taken once."""
        var name = service.as_str()
        var found = Optional[Drift]()
        self._cell[].lock.lock()
        for i in range(len(self._cell[].items)):
            if self._cell[].items[i].service == name:
                var taken = self._cell[].items.pop(i)
                found = Optional[Drift](taken.drift.copy())
                break
        self._cell[].lock.unlock()
        return found^


def first_tool_run() -> UInt64:
    """The first number of the daemon's tool units: its process id in the high half, so that a daemon started again never names a
    unit a run of the one before it may still hold."""
    return UInt64(getpid()) << 32
