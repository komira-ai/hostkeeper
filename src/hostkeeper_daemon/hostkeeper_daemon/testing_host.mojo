# =============================================================================
# testing_host.mojo -- the native rig of the daemon's tests: a host whose daemon announces apt and whose services are packages
# of its repository.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support_host/mod.rs. The repository installer's fake of apt, dpkg and dpkg-deb
# (`hostkeeper_install.fakes_apt.FakeHost`, in the `AptRig` of `testing_apt`) answers the daemon's tool runs; the launcher's
# scripted steps stand for the hook program of each package.
#
# A version is published from the text of a manifest (`testing_manifest.manifest_text`): `publish_manifest` builds the package
# `<service>` at `<version>-1` (a program, a unit file for each unit the manifest runs, and the hook program at its fixed path when
# the manifest has a `[hook] command`) and the entry that names it, pinned to the package's SHA-256. A manifest that runs no unit
# runs `<service>.service`. A version no test published is published, with the manifest set for it with `manifest` or else the
# daemon's test manifest, the first time an order or the host names it.
#
# The orders `install`, `update`, `force_rollback` and `force` carry the entry of the version they name, so the daemon stages the
# version from the repository as it does on a host. A version is on the host before any order in one of two ways: `seeded` runs
# it through the installer's stage and activate, and `add_staged` makes its version directory as the installer leaves it, sealed,
# so that an order for it stages nothing. What builds a package or a directory is in `testing_host_seed`.
#
# Deviations from the Rust:
#   * The Rust `NativeHost` derefs to its `Rig`. Mojo has no `Deref`: the host holds the `Rig` (`rig`) and a copy of each handle a
#     test reads (`launcher`, `clock`, `state`, `packages_dir`, `packages`, `placed_log`, `units`, `hook`), and forwards the
#     methods the tests call one by one. Every handle is a handle (copies share), so a copy of the host is the same host.
#   * The generic host: `NativeHost[H]` over the hook `H` of the scripted launcher; `StdHost` is the one over `AptHook` and
#     `TestDaemon` the daemon of its ports. `with_hook` makes a host whose launcher runs a test's own hook, which delegates to
#     the host's `AptHook` for the tool runs.
#   * The Rust `daemon_on(fs, prune)` and `daemon_with(fs, units)` are `daemon_on_fs`, `daemon_layout_prune`, `daemon_recording`,
#     `daemon_refusing_units`, `daemon_with_point` and `daemon_with`: a prune is the data `TestPrune` (`testing_prune`), not a
#     trait object, so every variant is a `TestDaemon`.
#   * `like`, `publish_tuned`, `daemon_waiting` are not ported: no Mojo test uses them. `mark_installed`/`debs`/`installed` of the
#     Rust struct served `like` alone.
#   * The four order builders and the daemons stop the test with the reason (`abort`) when a version cannot be published, where
#     the Rust `expect`s panic: a builder returns an `Order`, and the tests call them from helpers that do not raise.
# =============================================================================

from std.os import abort
from std.testing import assert_equal

from hostkeeper_config import Platform
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_hook import Verdict
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_install.fakes_apt import Health
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs, Log
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import join, lstat, mkdir_p
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.record import Record

from hostkeeper_daemon.boot_types import BootReport
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import Dirs
from hostkeeper_daemon.settings import Settings
from hostkeeper_daemon.signal import Signal
from hostkeeper_daemon.testing_apt import URI, AptRig
from hostkeeper_daemon.testing_apt import open_up as open_up_tree
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_host_seed import (
    Book,
    add_staged as seed_add_staged,
    package_version,
    publish_built,
    seed_version,
    stage_native as seed_stage_native,
    text_of,
    unpublished,
)
from hostkeeper_daemon.testing_launcher import AptHook, LauncherHook, PlacedLog, ScriptedLauncher
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import (
    BASE,
    force_order,
    force_rollback_order,
    install_order,
    update_order,
    with_entry,
)
from hostkeeper_daemon.testing_packages import FakePackages
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_prune import RecordingPrune, TestLockPoint, TestPrune
from hostkeeper_daemon.testing_rig import Rig
from hostkeeper_daemon.testing_rig_boot import booted_on, reboot

comptime TestDaemon = Daemon[TestPorts[AptHook]]
"""The daemon of `StdHost`'s ports: what a test helper names to return or take a daemon."""
comptime StdHost = NativeHost[AptHook]
"""The host whose launcher's hook is the apt bridge alone."""
comptime _DOWNLOAD = "apt-get download"
"""The label of a tool run that downloads a package."""


def pv(version: String) -> String:
    """The package version of the service's version `version`."""
    return package_version(version)


def unit_for(platform: Platform, service: String, part: String) -> String:
    """The run unit `part` of `service`, spelled for `platform`: `<service>-<part>.service` for a systemd host, the launchd label
    `<service>.<part>` for a Mac, whose daemon refuses a `run` entry that is not a label of the service. (`<service>.service` is
    both.)"""
    if platform == Platform.MACOS_ARM64:
        return service + "." + part
    return service + "-" + part + ".service"


def unit(service: String, part: String) -> String:
    """`unit_for` the platform this test is built for, the one the daemon checks the manifest for."""
    return unit_for(Platform.current(), service, part)


def runs(service: String, version: String, run: List[String]) -> String:
    """The manifest text of `service` at `version` (the daemon's test double of it) that runs the units `run`."""
    var listed = String()
    for i in range(len(run)):
        if i > 0:
            listed += ", "
        listed += '"' + run[i] + '"'
    return manifest_text(service, version) + "\n[units]\nrun = [" + listed + "]\n"


def placed_manifest(service: String, version: String, uninstall: Optional[UInt64]) -> String:
    """`service`'s manifest at `version` with the bound of its `uninstall` step when `uninstall` is given, running the unit
    `<service>.service`."""
    var text = manifest_text(service, version)
    if uninstall:
        text += "uninstall = " + String(uninstall.value()) + "\n"
    text += '\n[units]\nrun = ["' + service + '.service"]\n'
    return text^


struct NativeHost[H: LauncherHook](Copyable, Movable):
    """The rig of an apt host with services of any name: a handle, its copies are the same host."""

    comptime Ports = TestPorts[Self.H]
    """The ports of the host's daemon."""

    var apt: AptRig[Self.H]
    """The apt rig the host is built on: its fake of apt (the `host` of `apt`), its hook (the `hook` of `apt`) and its rig."""
    var rig: Rig[Self.H]
    """The rig under the host (the Rust `Deref` target)."""
    var launcher: ScriptedLauncher[Self.H]
    """The scripted launcher the daemon runs its steps through."""
    var clock: TestClock
    """The daemon's clock."""
    var state: String
    """The daemon's state directory."""
    var packages_dir: String
    """The daemon's packages directory."""
    var packages: FakePackages
    """The package store the daemon fetches a `.pkg` by its pin from."""
    var placed_log: PlacedLog
    """The writes of placed-path linking and the calls of the service manager, in order."""
    var units: FakeUnitControl
    """The service manager; its calls are in `placed_log`."""
    var hook: AptHook
    """The hook that answers the tool runs with the apt fake."""
    var book: Book
    """What the host was told and what it published."""

    def __init__(out self, var apt: AptRig[Self.H]):
        """The host over `apt`."""
        self.rig = apt.rig.copy()
        self.launcher = apt.rig.launcher.copy()
        self.clock = apt.rig.clock.copy()
        self.state = apt.rig.state.copy()
        self.packages_dir = apt.rig.packages_dir.copy()
        self.packages = apt.rig.packages.copy()
        self.placed_log = apt.rig.placed_log.copy()
        self.units = apt.rig.units.copy()
        self.hook = apt.hook.copy()
        self.book = Book()
        self.apt = apt^

    @staticmethod
    def new(name: String) raises -> NativeHost[AptHook]:
        """A host named `name` (its scratch directory), whose launcher answers the tool runs with its fake of apt."""
        return NativeHost[AptHook](AptRig[AptHook].new(name))

    @staticmethod
    def with_hook(name: String, var hook: Self.H, apt: AptHook) raises -> Self:
        """A host whose launcher runs `hook`; `apt` is the `AptHook` that `hook` delegates its tool runs to, and the host bridges
        it to its fake of apt as `new` does for its own."""
        var rig = Rig[Self.H].new(name, hook^)
        mkdir_p(rig.packages_dir)
        var events = Notes()
        var host = AptHost(rig.dir.join("installer.lock"), events.copy())
        apt.bridge(host.copy())
        host.watch_units(rig.host_path("/units"), "/units")
        return Self(AptRig[Self.H](rig^, host^, apt.copy(), events^))

    # --- the daemon

    def ports(self) -> Self.Ports:
        """The daemon's ports: apt announced, the entry `main` configured."""
        try:
            return self.apt.ports()
        except e:
            abort("the ports of the host " + String(self.state) + ": " + String(e))

    def _daemon_on(self, var ports: Self.Ports) -> Daemon[Self.Ports]:
        """The daemon on the rig's directories over `ports`, with no dead-men."""
        try:
            return self.rig.daemon_with(ports^)
        except e:
            abort("the daemon of the host " + String(self.state) + ": " + String(e))

    def daemon(self) -> Daemon[Self.Ports]:
        """A daemon on the rig's directories, with no dead-men."""
        return self._daemon_on(self.ports())

    def daemon_with_ports(self, var ports: Self.Ports) -> Daemon[Self.Ports]:
        """A daemon on the rig's directories over `ports`, which a test made from `ports()` field by field."""
        return self._daemon_on(ports^)

    def daemon_running(self, version: HostkeeperVersion) -> Daemon[Self.Ports]:
        """The daemon of `daemon()` whose own version is `version`."""
        try:
            return Daemon[Self.Ports](self.rig.daemon_config(), self.rig.dirs(), self.ports(), version)
        except e:
            abort("the daemon of the host " + String(self.state) + ": " + String(e))

    def daemon_layout_prune(self) -> Daemon[Self.Ports]:
        """A daemon whose old versions are pruned as the host prunes them (the production `LayoutPrune`)."""
        var ports = self.ports()
        ports.prune = TestPrune.layout()
        return self._daemon_on(ports^)

    def daemon_recording(self, pruner: RecordingPrune) -> Daemon[Self.Ports]:
        """A daemon whose prune is `pruner`: it deletes as the host's prune does and records the service of each call."""
        var ports = self.ports()
        ports.prune = TestPrune.recording(pruner.copy())
        return self._daemon_on(ports^)

    def daemon_with_point(self, point: TestLockPoint) -> Daemon[Self.Ports]:
        """The daemon of `daemon_layout_prune()` whose force lock point is `point`."""
        var ports = self.ports()
        ports.prune = TestPrune.layout()
        ports.lock_point = point.copy()
        return self._daemon_on(ports^)

    def daemon_refusing_units(self, pruner: RecordingPrune) -> Daemon[Self.Ports]:
        """The daemon of `daemon_recording(pruner)` whose service manager records every call in a log of its own and fails it."""
        var ports = self.ports()
        ports.prune = TestPrune.recording(pruner.copy())
        ports.units = FakeUnitControl.failing(Log())
        return self._daemon_on(ports^)

    def daemon_on_fs(self, var fs: FaultFs) -> Daemon[Self.Ports]:
        """A daemon whose placement goes through `fs` and whose old versions are pruned as the host prunes them."""
        var ports = self.ports()
        ports.fs = fs^
        ports.prune = TestPrune.layout()
        return self._daemon_on(ports^)

    def daemon_with(self, fs: FaultFs, units: FakeUnitControl) -> Daemon[Self.Ports]:
        """A daemon of the host whose placement goes through `fs` and whose service manager is `units`."""
        var ports = self.ports()
        ports.fs = fs.copy()
        ports.units = units.copy()
        return self._daemon_on(ports^)

    def fault_fs(self) -> FaultFs:
        """A filesystem that fails nothing over the rig's scratch directory, writing the rig's placed log."""
        return FaultFs.new(self.rig.dir.path, self.placed_log.log())

    def booted(self) raises -> Tuple[Daemon[Self.Ports], BootReport]:
        """A daemon on the rig whose start pass ran: the boot id of the rig's clock is written."""
        return booted_on(self.state, self.daemon())

    def reboot(self):
        """The host booted again: the clock's boot id is `boot-2`."""
        reboot(self.rig)

    # --- what the rig forwards

    def dirs(self) -> Dirs:
        """The directories of the daemon."""
        return self.rig.dirs()

    def daemon_config(self) raises -> DaemonConfig:
        """The daemon config of the tests, parsed."""
        return self.rig.daemon_config()

    def settings(self) raises -> Settings:
        """The settings `hostkeeper daemon` would start with on the rig's directories."""
        return self.rig.settings()

    def placed_record_path(self) -> String:
        """Where `placed.json` is on disk."""
        return self.rig.placed_record_path()

    def stage(self, service: String, version: String) raises:
        """The package of `service` at `version`, with a manifest every rule accepts, and nothing else."""
        self.rig.stage(service, version)

    def running(self, service: String, version: String) raises:
        """`service` runs `version`: its package is there and `current` names it."""
        self.rig.running(service, version)

    def add_with(self, service: String, version: String, manifest: String) raises:
        """The package of `service` at `version` with `manifest`, sealed with the package digest `d()`."""
        self.rig.add_with(service, version, manifest)

    def link(self, service: String, link: String, version: String) raises:
        """Points the link `link` (`current`, `previous`) of `service` at `version`."""
        self.rig.store.link(service, link, version)

    def seal(self, service: String, version: String, package_digest: String) raises:
        """Writes the seal of `service` at `version`: the tree digest of its directory as it is now, and `package_digest`."""
        self.rig.store.seal(service, version, package_digest)

    def record(self, service: String) raises -> Record:
        """The step record of `service`; raises when there is none."""
        return self.rig.record(service)

    def verdict(self, service: String) raises -> Verdict:
        """How the last update of `service` ended; raises while it is unfinished or there is none."""
        return self.rig.verdict(service)

    # --- the fake of apt

    def tools(self) -> List[String]:
        """The tools the package manager was run with since the host last set a service up, by label: what an order that stages
        nothing leaves empty."""
        return self.apt_labels_since(self.book.counted())

    def downloads(self) -> Int:
        """How many packages the host's package manager was asked to download."""
        var count = 0
        var labels = self.tools()
        for i in range(len(labels)):
            if labels[i] == _DOWNLOAD:
                count += 1
        return count

    def apt_calls(self) -> Int:
        """How many tool runs the fake of apt has answered, all of them."""
        return len(self.apt.host.labels())

    def apt_labels_since(self, from_: Int) -> List[String]:
        """The labels of the tool runs after the first `from_`."""
        var labels = self.apt.host.labels()
        var out = List[String]()
        for i in range(from_, len(labels)):
            out.append(labels[i].copy())
        return out^

    def apt_installed(self, service: String) -> Optional[String]:
        """The version of the package `service` the fake has installed; `None` when it is not."""
        var found = self.apt.host.installed(service)
        if found:
            return Optional[String](found.value().version.copy())
        return Optional[String]()

    def make_repository_unreachable(self):
        """Every fetch from the host's repository fails."""
        self.apt.host.set_health(String(URI), Health.unreachable())

    def asked(self) -> Signal[String]:
        """A signal of each package the host's package manager is asked to download from now on, as `<package>=<version>`: an
        order that has got as far as its stage."""
        var signal = Signal[String]()
        self.hook.notify_downloads(signal.notice())
        return signal^

    def open_up(self) raises:
        """Makes every directory of the packages directory writable by its owner: an uninstall deletes the sealed, read-only
        version directories, which root does through its mode on a host and the test's own user cannot."""
        open_up_tree(self.packages_dir)

    # --- manifests, packages and entries

    def manifest(self, service: String, version: String, text: String) raises:
        """Sets the manifest text of `service` at `version`, before it is named."""
        unpublished(self.book, service, version)
        self.book.set_manifest(service, version, text)

    def ship(self, service: String, version: String, unit: String) raises:
        """The package of `service` at `version` also ships the unit file `unit`, which its manifest does not run; set before
        the version is named."""
        unpublished(self.book, service, version)
        self.book.add_shipped(service, version, unit)

    def text(self, service: String, version: String) raises -> String:
        """The manifest text of `service` at `version`: the one set for it, else the daemon's test manifest; one that runs no
        unit runs `<service>.service`."""
        return text_of(self.book, service, version)

    def publish_manifest(self, service: String, version: String, manifest: String) raises -> Target:
        """`version` of `service`, built from the manifest text `manifest` and published."""
        var made = publish_built(self.book, self.apt.host, service, version, manifest)
        return made.entry.copy()

    def publish(self, service: String, version: String) raises -> Target:
        """`version` of `service` published with the manifest set for it, else the daemon's test manifest."""
        return self.publish_manifest(service, version, self.text(service, version))

    def publish_placed(self, service: String, version: String, uninstall: Optional[UInt64]) raises -> Target:
        """`version` of `service` published with the unit `<service>.service` it runs, and, when `uninstall` is given, that bound
        for the `uninstall` step (`placed_manifest`)."""
        return self.publish_manifest(service, version, placed_manifest(service, version, uninstall))

    def entry(self, service: String, version: String) raises -> Target:
        """The entry of `service` at `version`: its manifest, pinned to its package, which is published the first time it is
        asked."""
        var known = self.book.entry(service, version)
        if known:
            return known.value().copy()
        return self.publish(service, version)

    def pin(self, service: String, version: String) raises -> String:
        """The pin of `service` at `version`: the digest of its package."""
        return self.entry(service, version).digest.copy()

    def _entry_or_stop(self, service: String, version: String) -> Target:
        """The entry of `service` at `version`; a version that cannot be published stops the test."""
        try:
            return self.entry(service, version)
        except e:
            abort("the entry of " + service + " " + version + ": " + String(e))

    # --- the orders

    def update(self, service: String, version: String, order_try: UInt64) -> Order:
        """An `update` order carrying the entry of `version`."""
        var entry = self._entry_or_stop(service, version)
        return with_entry(update_order(service, version, entry.digest, order_try), entry)

    def install(self, service: String, version: String, order_try: UInt64) -> Order:
        """An `install` order carrying the entry of `version`."""
        var entry = self._entry_or_stop(service, version)
        return with_entry(install_order(service, version, entry.digest, order_try), entry)

    def force_rollback(self, service: String, version: String, order_try: UInt64) -> Order:
        """A `force_rollback` order carrying the entry of `version`."""
        var entry = self._entry_or_stop(service, version)
        return with_entry(force_rollback_order(service, version, entry.digest, order_try), entry)

    def force(self, service: String, version: String, order_try: UInt64, halt_generation: UInt64) -> Order:
        """A `force` order of the halt generation `halt_generation`, carrying the entry of `version`."""
        var entry = self._entry_or_stop(service, version)
        return with_entry(force_order(service, version, entry.digest, order_try, halt_generation), entry)

    def forced(self, daemon: Daemon[Self.Ports], version: String, order_try: UInt64) raises:
        """`daemon` forces `web` to `version` with `order_try`, and that runs to `Succeeded`; then the log of placed writes and
        unit calls is cleared."""
        var reply = daemon.order(self.force("web", version, order_try, 0))
        assert_equal(reply, succeeded(), "the force of " + version)
        self.placed_log.log().clear()

    # --- versions on the host

    def version_dir(self, service: String, version: String) -> String:
        """Where the version directory of `service` at `version` is."""
        return join(join(self.packages_dir, service), version)

    def seeded(self, service: String, version: String) raises:
        """`service` runs `version` as an earlier order of this daemon left it, with no order made and no step run: the version
        staged and activated by the repository installer (the version directory with its entry, its seal and its copy of the
        index, the package installed and held, its record in `placed.json`), and `current` naming it, `previous` the version it
        left. The tools it ran are not counted by `tools`, nor its writes by `placed_log`."""
        var entry = self.entry(service, version)
        _ = seed_version(self.daemon(), service, version, entry)
        self.book.set_counted(self.apt_calls())
        self.placed_log.log().clear()

    def add(self, service: String, version: String) raises:
        """`service` at `version` is for an order to install; a service with no `current` is `seeded` at `BASE` first, so that
        an update of it runs."""
        _ = self.pin(service, version)
        if not lstat(join(join(self.packages_dir, service), "current")):
            self.seeded(service, String(BASE))

    def stage_native(self, service: String, version: String, manifest: String) raises -> Target:
        """`service` at `version` as the installer leaves it on the host, with no order: published from `manifest`, its version
        directory made and sealed, so that an order for it finds the sealed version of its entry and stages nothing."""
        return seed_stage_native(self.book, self.apt.host, self.rig, service, version, manifest)

    def add_staged(self, service: String, version: String) raises:
        """`service` at `version`, with the manifest every rule accepts, is on the host as `stage_native` leaves it, and a
        service with no `current` runs `BASE` (a package with no hook program), installed and held: what an update to `version`
        needs."""
        seed_add_staged(self.book, self.apt.host, self.rig, service, version)
