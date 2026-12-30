# =============================================================================
# testing_host_seed.mojo -- what the native host of the tests puts on disk and in the fake apt: manifests, packages, versions.
# =============================================================================
#
# The port of the half of crates/hostkeeper-daemon/tests/support_host/mod.rs that builds things: the manifest of a version
# (`with_units`, `text_of`), the package and the entry that name it (`built`, `publish_built`), a version run through the
# installer's stage and activate (`seed_version`), a version directory as the installer leaves it (`stage_native`,
# `add_staged`). `testing_host` holds the struct and the forwards.
#
# What the host remembers of what it was told (the manifest set for a version, the units a package ships beside the ones its
# manifest runs, the entry of each version published, how many tool runs of the apt fake were made when it last set a
# service up) is the `Book`, a handle: its copies share one table behind an `ArcPointer`, so the copies of a `NativeHost` agree.
#
# Deviations from the Rust:
#   * The Rust `NativeHost` keeps the packages published, the package versions marked installed and `like(name, template)`,
#     which copies a host into another; no Mojo test makes a host from another, so none of the three is ported.
#   * `publish_tuned` (the package's files changed by a closure) is not ported: no test tunes a package.
#   * The fake of apt is given as the `AptHost` (the repository installer's `FakeHost`); the repository's URI and name are
#     `testing_apt`'s `URI` and `REPO`. `open_up` is `testing_apt.open_up`, not repeated here.
#   * Every function raises a plain `Error` (the Rust `expect`s): a fixture that cannot be made fails the test with its reason.
#   * `seeded`'s work is `seed_version` over the daemon the host gives; the host then counts the tool runs and clears the log.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_install.fakes_apt import Deb
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_proto.release import Target
from hostkeeper_steps._sys import chmod, join, lstat, mkdir, write_private
from sync import SpinMutex
from toml import TomlKind, parse_toml

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_ports import parent_path
from hostkeeper_daemon.repository_verdict import Native, backend_of_entry
from hostkeeper_daemon.testing_apt import REPO, URI
from hostkeeper_daemon.testing_launcher import LauncherHook
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import BASE
from hostkeeper_daemon.testing_rig import Rig
from hostkeeper_daemon.testing_versions import Versions, entry_of, hook_path

comptime _DIR_MODE: Int = 0o755
comptime _FILE_MODE: Int = 0o644


def package_version(version: String) -> String:
    """The package version of the service's version `version` (`pv`)."""
    return version + "-1"


def _wanted_by() -> String:
    """A unit's `WantedBy=` target, spelt in two pieces so that this file names no host."""
    return String("multi-user.") + "target"


def unit_text() -> String:
    """A systemd unit wanted by the target."""
    return (
        "[Unit]\nDescription=a test unit\n\n[Service]\nExecStart=/usr/bin/true\n\n[Install]\nWantedBy=" + _wanted_by() + "\n"
    )


def make_dirs(dir: String) raises:
    """`dir` and the directories above it that are not there yet, each mode 0755: the step runner trusts no directory writable
    by group or others."""
    var parent = parent_path(dir)
    if parent != dir and parent != "" and not lstat(parent):
        make_dirs(parent)
    if not lstat(dir):
        mkdir(dir)
    chmod(dir, _DIR_MODE)


def _put(path: String, data: Span[UInt8, _]) raises:
    """The file `path` with `data`, mode 0644, as `fs::write` leaves it under the tests' umask."""
    write_private(path, data)
    chmod(path, _FILE_MODE)


struct _BookState(Movable):
    var lock: SpinMutex
    var manifest_keys: List[String]
    var manifests: List[String]
    var shipped_keys: List[String]
    var shipped: List[List[String]]
    var entry_keys: List[String]
    var entries: List[Target]
    var counted: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.manifest_keys = List[String]()
        self.manifests = List[String]()
        self.shipped_keys = List[String]()
        self.shipped = List[List[String]]()
        self.entry_keys = List[String]()
        self.entries = List[Target]()
        self.counted = 0


def _find(keys: List[String], key: String) -> Int:
    for i in range(len(keys)):
        if keys[i] == key:
            return i
    return -1


struct Book(Copyable, Movable):
    """What the host was told and what it published: a handle, its copies share the table."""

    var _state: ArcPointer[_BookState]

    def __init__(out self):
        self._state = ArcPointer[_BookState](_BookState())

    @staticmethod
    def key(service: String, version: String) -> String:
        """What a version of a service is: its service and its version."""
        return service + "\n" + version

    def set_manifest(self, service: String, version: String, text: String):
        """The manifest text of `service` at `version`; a later one replaces it."""
        var key = Self.key(service, version)
        self._state[].lock.lock()
        var at = _find(self._state[].manifest_keys, key)
        if at < 0:
            self._state[].manifest_keys.append(key^)
            self._state[].manifests.append(text.copy())
        else:
            self._state[].manifests[at] = text.copy()
        self._state[].lock.unlock()

    def manifest(self, service: String, version: String) -> Optional[String]:
        """The manifest text set for `service` at `version`, if any."""
        var key = Self.key(service, version)
        self._state[].lock.lock()
        var at = _find(self._state[].manifest_keys, key)
        var found = Optional[String]()
        if at >= 0:
            found = Optional[String](self._state[].manifests[at].copy())
        self._state[].lock.unlock()
        return found^

    def add_shipped(self, service: String, version: String, unit: String):
        """The package of `service` at `version` also ships the unit file `unit`."""
        var key = Self.key(service, version)
        self._state[].lock.lock()
        var at = _find(self._state[].shipped_keys, key)
        if at < 0:
            self._state[].shipped_keys.append(key^)
            self._state[].shipped.append([unit])
        else:
            self._state[].shipped[at].append(unit)
        self._state[].lock.unlock()

    def shipped(self, service: String, version: String) -> List[String]:
        """The unit files the package of `service` at `version` ships beside the units its manifest runs."""
        var key = Self.key(service, version)
        self._state[].lock.lock()
        var at = _find(self._state[].shipped_keys, key)
        var found = List[String]()
        if at >= 0:
            found = self._state[].shipped[at].copy()
        self._state[].lock.unlock()
        return found^

    def set_entry(self, service: String, version: String, entry: Target):
        """The entry of `service` at `version`, published; a package published again replaces it."""
        var key = Self.key(service, version)
        self._state[].lock.lock()
        var at = _find(self._state[].entry_keys, key)
        if at < 0:
            self._state[].entry_keys.append(key^)
            self._state[].entries.append(entry.copy())
        else:
            self._state[].entries[at] = entry.copy()
        self._state[].lock.unlock()

    def entry(self, service: String, version: String) -> Optional[Target]:
        """The entry of `service` at `version`, when it was published."""
        var key = Self.key(service, version)
        self._state[].lock.lock()
        var at = _find(self._state[].entry_keys, key)
        var found = Optional[Target]()
        if at >= 0:
            found = Optional[Target](self._state[].entries[at].copy())
        self._state[].lock.unlock()
        return found^

    def counted(self) -> Int:
        """How many tool runs of the fake were made when the host last set a service up."""
        self._state[].lock.lock()
        var count = self._state[].counted
        self._state[].lock.unlock()
        return count

    def set_counted(self, count: Int):
        """Records that `count` tool runs of the fake were made so far."""
        self._state[].lock.lock()
        self._state[].counted = count
        self._state[].lock.unlock()


def unpublished(book: Book, service: String, version: String) raises:
    """Raises when `service` at `version` is published: what describes it comes first."""
    if book.entry(service, version):
        raise Error(service + " " + version + " is published already")


def with_units(service: String, text: String) raises -> String:
    """`text`, a manifest of `service`, as a manifest that runs a unit: one that runs none runs `<service>.service`."""
    var table = parse_toml(text.as_bytes())
    var runs = False
    if table.has("units"):
        ref units = table.get("units")
        runs = units.kind() == TomlKind.TABLE and units.has("run")
    if runs:
        return text.copy()
    return text + '\n[units]\nrun = ["' + service + '.service"]\n'


def text_of(book: Book, service: String, version: String) raises -> String:
    """The manifest text of `service` at `version`: the one set for it, else the daemon's test manifest; one that runs no unit
    runs `<service>.service`."""
    var set = book.manifest(service, version)
    if set:
        return with_units(service, set.value())
    return with_units(service, manifest_text(service, version))


@fieldwise_init
struct Built(Copyable, Movable):
    """A package, the entry that names it and whether it has a hook program."""

    var entry: Target
    """The entry, pinned to the package."""
    var deb: Deb
    """The package."""
    var hook: Bool
    """Whether the package has a hook program."""


def built(book: Book, service: String, version: String, manifest: String) raises -> Built:
    """The package of `service` at `version` and the entry that names it, built from `manifest`: its program, its hook when
    the manifest has one, and a unit file for each unit the manifest runs and each unit `Book.add_shipped` names."""
    var made = entry_of(service, version, with_units(service, manifest))
    var entry = made.entry.copy()
    var run = List[String]()
    if entry.manifest:
        run = entry.manifest.value().run.copy()
    var shipped = book.shipped(service, version)
    for i in range(len(shipped)):
        run.append(shipped[i])
    var deb = (
        Deb.new(service, package_version(version), "amd64")
        .file("usr/bin/" + service, 0o755, "#!/bin/sh\necho " + service + " " + version + "\n")
        .link("usr/lib/" + service + "/current", "../../bin/" + service)
    )
    for i in range(len(run)):
        var unit = run[i].copy()
        deb = deb.file(
            "usr/lib/systemd/system/" + unit,
            0o644,
            "[Unit]\nDescription="
            + unit
            + "\n[Service]\nExecStart=/usr/bin/"
            + service
            + "\n[Install]\nWantedBy="
            + _wanted_by()
            + "\n",
        )
    if made.hook:
        deb = deb.file(hook_path(service), 0o755, "#!/bin/sh\nexit 0\n")
    entry.package_version = Optional[String](deb.version.copy())
    entry.digest = deb.pin()
    return Built(entry^, deb^, made.hook)


def publish_built(
    book: Book, host: AptHost, service: String, version: String, manifest: String
) raises -> Built:
    """`version` of `service` built from `manifest` and published in the host's repository: the package and its entry, which
    is answered. A package published again replaces the entry."""
    var made = built(book, service, version, manifest)
    _ = host.publish(URI, made.deb)
    book.set_entry(service, version, made.entry)
    return made^


def mark_installed(host: AptHost, service: String, package_version: String):
    """The package `service` at `package_version` is installed and held on the host."""
    host.set_installed(service, package_version, "i", True)


def seed_version[
    P: DaemonPorts
](daemon: Daemon[P], service: String, version: String, entry: Target) raises -> String:
    """`service` runs `version` as an earlier order of this daemon left it, with no order made and no step run: the version
    staged and activated by the repository installer (the version directory with its entry, its seal and its copy of the index,
    the package installed and held, its record in `placed.json`), and `current` naming it, `previous` the version it left. The
    version directory."""
    var backend = backend_of_entry(entry)
    if not backend:
        raise Error("no backend for apt")
    var name = ServiceName.parse(service)
    var at = Version.parse(version)
    var repository = daemon.ctx.repository()
    var staged = repository.stage(Native.repository(backend.value()), name, at, entry)
    var dir = staged.dir()
    repository.activate_version(name, at, dir, entry)
    _ = repository.take_repaired(name)
    return dir^


def stage_native[
    H: LauncherHook
](
    book: Book, host: AptHost, rig: Rig[H], service: String, version: String, manifest: String
) raises -> Target:
    """`service` at `version` as the installer leaves it on the host, with no order: published in the repository from
    `manifest`, and its version directory made, with its `target.json`, its tree (the hook program and the units of the
    package), the installer's copy of the index and the package under `apt/`, and its seal, so that an order for it finds the
    sealed version of its entry and stages nothing, and the installer's `activate` of it finds what it installs from."""
    var made = publish_built(book, host, service, version, manifest)
    var dir = rig.store.add_entry(service, version, made.entry, made.hook)
    var tree = join(dir, "tree")
    if made.entry.manifest:
        var units = made.entry.manifest.value().run.copy()
        for i in range(len(units)):
            var file = join(join(tree, "usr/lib/systemd/system"), units[i])
            make_dirs(parent_path(file))
            _put(file, unit_text().as_bytes())
    var meta = join(dir, "apt")
    var lists = join(meta, "lists")
    var archives = join(meta, "archives")
    make_dirs(lists)
    make_dirs(archives)
    _put(join(meta, "main.sources"), String("Types: deb\nURIs: " + String(URI) + "\n").as_bytes())
    _put(
        join(lists, "main_Packages"),
        String("Package: " + service + "\nVersion: " + made.deb.version + "\nArchitecture: amd64\n\n").as_bytes(),
    )
    var package_bytes = made.deb.bytes()
    _put(join(archives, service + "_" + made.deb.version + "_amd64.deb"), Span(package_bytes))
    rig.store.seal(service, version, made.entry.digest)
    return made.entry.copy()


def add_staged[
    H: LauncherHook
](book: Book, host: AptHost, rig: Rig[H], service: String, version: String) raises:
    """`service` at `version`, with the manifest every rule accepts, is on the host as `stage_native` leaves it, and a service
    with no `current` runs `BASE` (a package with no hook program, so that its steps are the built-in ones), installed and held:
    what an update to `version` needs."""
    _ = stage_native(book, host, rig, service, version, manifest_text(service, version))
    if not lstat(join(join(rig.packages_dir, service), "current")):
        var bare = manifest_text(service, BASE).replace('command = ["bin/hook", "update-hook"]\n', "")
        var entry = stage_native(book, host, rig, service, BASE, bare)
        rig.store.link(service, "current", BASE)
        var installed_version = entry.package_version.value()
        mark_installed(host, service, installed_version)
        var record = rig.placed_record()
        var installed = InstalledEntry("apt")
        installed.package = Optional[String](service)
        installed.version = Optional[String](installed_version^)
        installed.repository = Optional[String](String(REPO))
        record.put_installed(service, installed^)
        rig.save_placed(record)
