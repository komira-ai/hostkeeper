# =============================================================================
# testing_rig.mojo -- what most tests of the daemon stand on: a scratch directory with a state directory, a packages directory and
# a daemon config, the fakes of the daemon's ports, and the readers of what a daemon leaves on disk.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support/mod.rs: its `Rig` (and its `Scratch`), `roots`, `my_uid`, `unit_text`,
# `config`, and the orders bound to the rig's package digest. The order builders with the digest given, the manifest text and
# the version directories are `testing_orders`, `testing_manifest` and `testing_versions`; `booted` and `reboot` are
# `testing_rig_boot`'s; the rig that announces apt is `testing_apt.AptRig`, which holds one of these.
#
# Placement reads and writes the real paths under the scratch directory (a `FaultFs` rooted at `/`, given only paths below the
# scratch directory), units in `<scratch>/units`, and `placed.json` in `<scratch>/placed`, above the packages directory. Its
# writes and the calls of its unit control go to `placed_log`. The scratch directory is the host's root: `host_path("/units")` is
# `<scratch>/units`.
#
# Deviations from the Rust:
#   * `Rig` is a handle: every field is one or plain text, so a copy is the same rig (the Rust shares the fakes through `Arc`).
#     `dir` is a `RigDir`, a copy of the `Scratch`'s path that shares its owner: the directory goes when the last copy of the rig
#     does, where the Rust `Scratch` goes with the one rig. A `Scratch` is `Movable` alone and could not be a field of a handle.
#   * `Rig` is generic over the launcher's hook (`H`): `PlainRig` is the one with `NoHook`, `ports()` gives `TestPorts[H]`.
#     The rig's `Observer` and the four fakes it reads (`manager`, `process`, `health`, `expected`) are fields, as in the Rust.
#   * `Rig.new()` makes the scratch directory (mode 0755), the config (mode 0600, as `write_private` leaves it: the loader asks
#     only that nobody else may write it) and `placed/`; not the state directory, which a start or `booted` makes.
#   * `settings` is the Rust `Rig::settings` (a `Settings`); the Rust free `config()` is `Rig.daemon_config`. `my_uid` and `roots`
#     are free functions, `TARGET` is `target_unit()` (it is spelt in two pieces so that this file names no host).
#   * `record` raises where the Rust gives `None` (a record that is absent or that a newer binary wrote), and `verdict` gives the
#     verdict of a finished record and raises when the record is absent or unfinished: where the Rust gives `Option<Finished>`.
#   * `add_units` takes lists, and the `(name, path)` pairs of the files as a list of tuples.
#   * `repository_ports` takes the repository entries (the Rust `repository_ports(repositories)`); with none given the host has
#     no entries. `daemon_with(ports)` is the Rust `Daemon::new(config(), dirs(), ports, OWN)`: a test that wants the Rust
#     `daemon_with(fs, units)` edits `ports()` field by field (`ports.fs`, `ports.units`) and gives it.
#   * `layout_daemon` is the daemon of a rig whose prune is the production `LayoutPrune` (`TestPrune.layout()`), where the Rust
#     tests build `Ports { prune: LayoutPrune, ..rig.ports() }`.
#   * `maintenance_dir` (step H22) is `MaintenanceStore::beside(&rig.state).dir()` of the maintain tests' helper of that name.
#   * `save_placed` takes the placer's lock itself (`Placer.lock`) over the rig's filesystem and unit control, as the Rust does
#     over a daemon's placer: the same two.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_hook import Verdict
from hostkeeper_install.announce import Announcement
from hostkeeper_install.repository_config import Repositories
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observe import ObserveOptions
from hostkeeper_observe.observer import Observer
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.roots import Roots
from hostkeeper_placed.store import PlacedRecord, Store
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import chmod, geteuid, join, lstat, mkdir, mkdir_p, write_private
from hostkeeper_steps.maintenance_store import MaintenanceStore
from hostkeeper_steps.record import Loaded, Record, State
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon.defaults import DEFAULT_LAUNCHD_UNLOAD_SECS
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import Dirs
from hostkeeper_daemon.prune import DEFAULT_KEEP_VERSIONS
from hostkeeper_daemon.repository_ports import RepositoryPorts, parent_path
from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS, Settings
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher import LauncherHook, NoHook, PlacedLog, ScriptedLauncher
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import (
    BASE,
    CONFIG,
    d,
    force_order,
    force_rollback_order,
    install_order,
    own_version,
    uninstall_order,
    update_order,
)
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_ports import repository_ports as _repository_ports
from hostkeeper_daemon.testing_prune import TestLockPoint, TestPrune
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon.testing_versions import Versions

comptime _DIR_MODE: Int = 0o755
"""The mode of the scratch directory and of the directories of a placed package: the step runner trusts no directory writable
by group or others, so a test that runs steps needs a target directory whose parents are closed to them."""
comptime _FILE_MODE: Int = 0o644
"""The mode `fs::write` leaves a file under the tests' umask of 022."""

comptime PlainRig = Rig[NoHook]
"""The rig whose launcher has no hook of its own: a test that never runs a tool."""

comptime RigObserver = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer of the installed services, reading the rig's four fakes."""


def target_unit() -> String:
    """A unit's `WantedBy=` target, spelt in two pieces so that this file names no host."""
    return String("multi-user.") + String("target")


def my_uid() -> UInt32:
    """The uid the tests run as: the owner of what they make."""
    return geteuid()


def roots() -> Roots:
    """The directories placed-path linking works in, as the rig's host names them: the rig's scratch directory is that host's
    root, so `/packages` is `Rig.packages_dir`."""
    return Roots.new("/placed", "/units", "/packages")


def plain_unit_text() -> String:
    """A systemd unit wanted by `target_unit()`."""
    return String("[Unit]\nDescription=a test unit\n\n[Service]\nExecStart=/usr/bin/true\n\n[Install]\nWantedBy=") + target_unit() + "\n"


def _there(path: String) -> Bool:
    """Whether anything is at `path`, a link included."""
    try:
        return Bool(lstat(path))
    except:
        return False


def _put(path: String, text: String) raises:
    """Writes `text` at `path` as `fs::write` does under the tests' umask: mode 0644."""
    write_private(path, text.as_bytes())
    chmod(path, _FILE_MODE)


def _dir_of(path: String) raises:
    """Makes `path` and the directories above it, `path` itself mode 0755."""
    mkdir_p(path)
    chmod(path, _DIR_MODE)


struct RigDir(Copyable, Movable):
    """The scratch directory of a rig: its path, and the owner that removes it when the last copy goes (`Scratch`)."""

    var path: String
    """The directory."""
    var _owner: ArcPointer[Scratch]

    def __init__(out self, var scratch: Scratch):
        self.path = scratch.path.copy()
        self._owner = ArcPointer[Scratch](scratch^)

    def join(self, name: String) -> String:
        """The path `name` below the directory."""
        return join(self.path, name)


struct Rig[H: LauncherHook](Copyable, Movable):
    """A scratch directory with the daemon's directories, its config and fakes for its ports. A handle: copies are the same rig."""

    var dir: RigDir
    """The scratch directory: the root of the rig's host."""
    var config: String
    """The daemon config file the rig wrote."""
    var run_dir: String
    """The run directory the settings name (nothing is ever bound in it)."""
    var state: String
    """The daemon's state directory (not made by the rig)."""
    var packages_dir: String
    """The packages directory (made by the rig's apt host, or by the test that stages a package)."""
    var launcher: ScriptedLauncher[Self.H]
    """The scripted launcher of the daemon's steps."""
    var clock: TestClock
    """The daemon's clock."""
    var store: Versions
    """Native version directories of the rig's packages directory."""
    var packages: FakePackages
    """The package store the daemon fetches a `.pkg` by its pin from."""
    var units: FakeUnitControl
    """The service manager; its calls are in `placed_log`."""
    var placed_log: PlacedLog
    """The writes of placed-path linking and the calls of the service manager, in order."""
    var placed_fs: FaultFs
    """The filesystem placed-path linking goes through: the scratch directory as `/`."""
    var roots: Roots
    """The directories of the host as it names them (`roots()`)."""
    var observer: RigObserver
    """The observer of the installed services, reading the four fakes below."""
    var manager: FakeServiceManager
    """What the service manager says of each unit."""
    var process: FakeProcessProbe
    """The processes the units run."""
    var health: FakeHealthClient
    """What each health URL answers."""
    var expected: FakeExpectedExe
    """The digest each sealed version's executable has."""

    def __init__(
        out self,
        var dir: RigDir,
        var config: String,
        var run_dir: String,
        var state: String,
        var packages_dir: String,
        var launcher: ScriptedLauncher[Self.H],
        var clock: TestClock,
        var store: Versions,
        var packages: FakePackages,
        var units: FakeUnitControl,
        var placed_log: PlacedLog,
        var placed_fs: FaultFs,
        var observer: RigObserver,
        var manager: FakeServiceManager,
        var process: FakeProcessProbe,
        var health: FakeHealthClient,
        var expected: FakeExpectedExe,
    ):
        self.dir = dir^
        self.config = config^
        self.run_dir = run_dir^
        self.state = state^
        self.packages_dir = packages_dir^
        self.launcher = launcher^
        self.clock = clock^
        self.store = store^
        self.packages = packages^
        self.units = units^
        self.placed_log = placed_log^
        self.placed_fs = placed_fs^
        self.roots = roots()
        self.observer = observer^
        self.manager = manager^
        self.process = process^
        self.health = health^
        self.expected = expected^

    @staticmethod
    def new(name: String, var hook: Self.H) raises -> Self:
        """A rig in the scratch directory `name`, its launcher running `hook`: the config written and `placed/` made."""
        var scratch = Scratch.new(name)
        chmod(scratch.path, _DIR_MODE)
        var root = scratch.path.copy()
        var config = join(root, "hostkeeper.toml")
        write_private(config, String(CONFIG).as_bytes())
        var packages = join(root, "packages")
        mkdir(join(root, "placed"))
        var placed_log = PlacedLog.new()
        var manager = FakeServiceManager()
        var process = FakeProcessProbe()
        var health = FakeHealthClient()
        var expected = FakeExpectedExe()
        # The Rust fake clock starts in boot `boot-1`; the rig's clock does too.
        var clock = TestClock.new()
        clock.set_boot_id("boot-1")
        var observer = RigObserver(manager.copy(), process.copy(), health.copy(), expected.copy(), ObserveOptions())
        return Self(
            RigDir(scratch^),
            config^,
            join(root, "run"),
            join(root, "state"),
            packages.copy(),
            ScriptedLauncher[Self.H].new(hook^),
            clock^,
            Versions(packages),
            FakePackages.new(packages),
            FakeUnitControl.new(placed_log.log()),
            placed_log.copy(),
            FaultFs.new(root, placed_log.log()),
            observer^,
            manager^,
            process^,
            health^,
            expected^,
        )

    # ---- the ports and the daemon

    def ports(self) -> TestPorts[Self.H]:
        """The daemon's ports over the rig's fakes: no dead-men, nothing announced, no repository entry, no prune."""
        return TestPorts[Self.H](
            self.launcher.copy(),
            self.clock.copy(),
            self.placed_fs.copy(),
            self.roots.copy(),
            self.units.copy(),
            self.packages.copy(),
            TestPrune.none(),
            TestLockPoint.new(),
            self.observer.copy(),
            Optional[UInt64](),
            Announcement(),
            self.repository_ports(Repositories()),
        )

    def repository_ports(self, var repositories: Repositories) -> RepositoryPorts:
        """The repository installer's ports on the rig's host, with the entries `repositories`: what is staged is given to the
        owner of the scratch directory, the test's own user (`testing_ports.repository_ports`)."""
        return _repository_ports(self.packages_dir, self.dir.path, repositories^)

    def repository_ports(self) -> RepositoryPorts:
        """The repository installer's ports on the rig's host, with no entries."""
        return self.repository_ports(Repositories())

    def daemon_with(self, var ports: TestPorts[Self.H]) raises -> Daemon[TestPorts[Self.H]]:
        """A daemon on the rig's directories over `ports`, with no dead-men unless the ports say so."""
        return Daemon[TestPorts[Self.H]](self.daemon_config(), self.dirs(), ports^, own_version())

    def daemon(self) raises -> Daemon[TestPorts[Self.H]]:
        """A daemon on the rig's directories, with no dead-men."""
        return self.daemon_with(self.ports())

    def daemon_config(self) raises -> DaemonConfig:
        """The daemon config every rule accepts (`CONFIG`, parsed)."""
        return DaemonConfig.parse(String(CONFIG))

    def dirs(self) -> Dirs:
        """Where the daemon keeps and finds things."""
        return Dirs(self.state, self.packages_dir, self.facts_file())

    def maintenance_dir(self) -> String:
        """The directory of the maintenance run record: `MaintenanceStore.beside(state)`, the sibling `maintenance` directory of
        the state directory (it is made by the first turn that writes a record)."""
        return MaintenanceStore.beside(self.state).dir()

    def facts_file(self) -> String:
        """The host's facts file of the rig: beside its packages directory, as on a host."""
        return join(parent_path(self.packages_dir), "facts.json")

    def settings(self) -> Settings:
        """The daemon's settings on the rig's directories, trusting the test's own user."""
        return Settings(
            self.config,
            self.state,
            self.packages_dir,
            self.facts_file(),
            self.run_dir,
            my_uid(),
            DEFAULT_PACKAGE_LOCK_WAIT_SECS,
            DEFAULT_KEEP_VERSIONS,
            DEFAULT_LAUNCHD_UNLOAD_SECS,
        )

    # ---- the host's paths

    def host_path(self, path: String) -> String:
        """Where the host path `path` is on disk: the scratch directory is the rig's host's root."""
        if path.startswith("/"):
            return join(self.dir.path, String(path[byte=1:]))
        return join(self.dir.path, path)

    def there(self, path: String) -> Bool:
        """Whether anything is at the host path `path`, a link included."""
        return _there(self.host_path(path))

    # ---- packages

    def store_add(self, service: String, version: String, manifest: String) raises -> String:
        """The version directory of `service` at `version` for `manifest` (its `target.json` made), unsealed."""
        return self.store.add(service, version, manifest)

    def link(self, service: String, link: String, version: String) raises:
        """Points the link `link` (`current`, `previous`) of `service` at `version`."""
        self.store.link(service, link, version)

    def add_units(
        self,
        service: String,
        version: String,
        units: List[String],
        run: List[String],
        files: List[Tuple[String, String]],
    ) raises -> String:
        """A version of `service` with units, sealed with the package digest `d()`: each of `units` is a file of `units/` wanted
        by `target_unit()`, `run` are the units its manifest starts, and each `(name, path)` of `files` is a file `files/<name>`
        placed at its path."""
        var text = manifest_text(service, version)
        if len(run) > 0:
            var quoted = List[String]()
            for unit in run:
                quoted.append('"' + unit + '"')
            text += "\n[units]\nrun = [" + String(", ").join(quoted) + "]\n"
        for file in files:
            text += '\n[[files]]\nsource = "files/' + file[0] + '"\npath = "' + file[1] + '"\n'
        var dir = self.store.add(service, version, text)
        mkdir_p(join(dir, "units"))
        for unit in units:
            _put(join(join(dir, "units"), unit), plain_unit_text())
        mkdir_p(join(dir, "files"))
        for file in files:
            _put(join(join(dir, "files"), file[0]), plain_unit_text())
        self.store.seal(service, version, d())
        return dir^

    def add(self, service: String, version: String) raises -> String:
        """The package of `service` at `version`, with a manifest every rule accepts. A service with no `current` is installed at
        `BASE` (its package there, `current` naming it), so that an update of it runs; `stage` adds a package and installs
        nothing."""
        var dir = self.stage(service, version)
        if not _there(join(join(self.packages_dir, service), "current")):
            _ = self.stage(service, String(BASE))
            self.store.link(service, "current", String(BASE))
        return dir^

    def stage(self, service: String, version: String) raises -> String:
        """The package of `service` at `version`, with a manifest every rule accepts, and nothing else."""
        return self.store.add(service, version, manifest_text(service, version))

    def running(self, service: String, version: String) raises -> String:
        """`service` runs `version`: its package is there and `current` names it."""
        var dir = self.stage(service, version)
        self.store.link(service, "current", version)
        return dir^

    def add_with(self, service: String, version: String, manifest: String) raises -> String:
        """The package of `service` at `version` with `manifest`, sealed with the package digest `d()`."""
        var dir = self.store.add(service, version, manifest)
        self.store.seal(service, version, d())
        return dir^

    # ---- what a daemon leaves

    def record(self, service: String) raises -> Record:
        """The step record of `service`; raises when there is none the daemon reads and writes."""
        var loaded = RecordStore(join(self.state, service)).load()
        if loaded.kind == Loaded.CURRENT and Bool(loaded.record):
            return loaded.record.value().copy()
        raise Error("no step record of " + service)

    def verdict(self, service: String) raises -> Verdict:
        """How the last update of `service` ended; raises while it is unfinished or there is none."""
        var record = self.record(service)
        if record.state.kind != State.FINISHED:
            raise Error("the update of " + service + " is not finished")
        return record.state.verdict.copy()

    # ---- packages that place things

    def conf_path(self, service: String) -> String:
        """Where the `[[files]]` entry of a package of `service` that `placed` makes is placed, as the host names it."""
        return "/opt/" + service + "/" + service + ".conf"

    def unit_text(self, service: String) -> String:
        """The text of the unit `<service>.service`: its `ExecStart=` through `current`, wanted by `target_unit()`."""
        return (
            String("[Unit]\nDescription=a test unit\n\n[Service]\nExecStart=")
            + self.roots.packages().dir()
            + "/"
            + service
            + "/current/bin/hook serve\n\n[Install]\nWantedBy="
            + target_unit()
            + "\n"
        )

    def placed(self, service: String, version: String, uninstall: Optional[UInt64]) raises -> String:
        """The package of `service` at `version` that places something: `units/<service>.service`, its one `run` unit, and
        `files/<service>.conf` at `conf_path`; with `uninstall = <bound>` in `[hook.timeout_secs]` when `uninstall` is given.
        Sealed with the package digest `d()`. Nothing is installed."""
        var text = manifest_text(service, version)
        if uninstall:
            text += "uninstall = " + String(uninstall.value()) + "\n"
        text += (
            '\n[units]\nrun = ["'
            + service
            + '.service"]\n\n[[files]]\nsource = "files/'
            + service
            + '.conf"\npath = "'
            + self.conf_path(service)
            + '"\n'
        )
        var dir = self.store.add(service, version, text)
        var unit = join(join(dir, "units"), service + ".service")
        var conf = join(join(dir, "files"), service + ".conf")
        _dir_of(join(dir, "units"))
        _dir_of(join(dir, "files"))
        _put(unit, self.unit_text(service))
        _put(conf, service + " " + version + "\n")
        self.store.seal(service, version, d())
        return dir^

    def placed_paths(self, service: String) -> List[String]:
        """The paths a package of `service` from `placed` places, as the host names them: its unit, its `WantedBy=` link and its
        file."""
        var unit = service + ".service"
        var units = self.roots.unit_dir()
        var out = List[String]()
        out.append(join(units, unit))
        out.append(join(join(units, target_unit() + ".wants"), unit))
        out.append(self.conf_path(service))
        return out^

    def placed_record_path(self) -> String:
        """Where `placed.json` is on disk."""
        return self.host_path(self.roots.placed_file())

    def placed_record(self) raises -> PlacedRecord:
        """`placed.json` as it is on disk."""
        return Store[FaultFs](self.placed_fs, self.roots.state_dir()).load()

    def save_placed(self, record: PlacedRecord) raises:
        """Writes `record` as `placed.json`, under its lock."""
        var placer = Placer[FaultFs, FakeUnitControl](self.roots, self.placed_fs, self.units)
        var lock = placer.lock()
        placer.store().save(record, lock)

    # ---- the orders, bound to the rig's package digest

    def update(self, service: String, version: String, try_: UInt64) -> Order:
        """An `update` order with the digest `d()`."""
        return update_order(service, version, d(), try_)

    def install(self, service: String, version: String, try_: UInt64) -> Order:
        """An `install` order with the digest `d()`."""
        return install_order(service, version, d(), try_)

    def uninstall(self, service: String, try_: UInt64) -> Order:
        """An `uninstall` order."""
        return uninstall_order(service, try_)

    def force_rollback(self, service: String, version: String, try_: UInt64) -> Order:
        """A `force_rollback` order with the digest `d()`."""
        return force_rollback_order(service, version, d(), try_)

    def force(self, service: String, version: String, try_: UInt64, halt_generation: UInt64) -> Order:
        """A `force` order with the digest `d()`."""
        return force_order(service, version, d(), try_, halt_generation)


def layout_daemon[H: LauncherHook](rig: Rig[H]) raises -> Daemon[TestPorts[H]]:
    """A daemon on the rig whose prune is the production `LayoutPrune`: what a test of the prune's keeping rules runs."""
    var ports = rig.ports()
    ports.prune = TestPrune.layout()
    return rig.daemon_with(ports^)
