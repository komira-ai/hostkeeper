# =============================================================================
# testing_selfupdate.mojo -- what the tests of hostkeeper's own update share: a host that runs hostkeeper at `OLD`, with the
# `.deb` of `NEW` published in its repository, and the replies and records of a self-update.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support/selfupdate.rs (and the `bridge`, `repositories`, `REPO` and `URI` of
# tests/support/apt.rs, which `SelfRig` and `NativeRig` both stand on). A `SelfRig` is a rig whose host runs hostkeeper at `OLD`
# (its version of the packages directory, staged for `apt` as the repository installer leaves it; its binary directory with
# `OLD` staged and `current`), the repository installer's fake of apt and dpkg answering the launcher's tool runs (the rig's
# `AptHook` bridges them), and the entry of each release published, by service and version. An order carries the entry of the
# release it names, pinned to the digest the repository answered for its package. This is library code of the package (Mojo
# tests cannot share a helper file), run by the tests and counted by the coverage gate.
#
# Deviations from the Rust:
#   * `SelfRig` is a handle (copies share the table of published entries, behind an `ArcPointer` and a `SpinMutex`), as are the
#     `Rig` and the apt fake it holds; it is not generic (its hook is `AptHook`).
#   * `pv` is `selfupdate_pv` (`testing_host` also declares a `pv`, which a test that imports both would meet), and the fake of
#     apt is imported `as AptHost` (the cli's fake host is another type).
#   * The fake `AptHost` has no closure that edits its model, so the replacement of a package a repository lists once is
#     `_unpublish`, which drops the package's version from the model and the repository the way `publish_replacing` does.
#   * `SHIPPED_UNIT` is not an `include_str!` of the repository's unit file: `shipped_unit()` reads it at run time from
#     `packaging/linux/units/hostkeeper.service` below the test's working directory, so a test that builds `shipped_release` or
#     `SelfRig.deb` has that file in its `test_data`.
#   * `daemon_running_as` builds the observer over the rig's own fakes (`FakeExpectedExe` is the sealed-digest port of the
#     test ports, not `SealedExe`): the unit it runs is named by `with_run_of`, and `runs` seals the binary's digest for the
#     version in the rig's `expected`, which is what `SealedExe` reads from the binary directory in the Rust.
#   * `Rig` fields and methods this module reads that API_core does not list are named in the report of this layer
#     (the `store`, `manager`, `process`, `expected`, `health`, `host_path` and `placed_record` of `rig`).
# =============================================================================

from std.memory import ArcPointer

from libc.at_calls import OpenFlags, at_cwd, openat
from sync import SpinMutex

from hostkeeper_config.hostkeeper_version import HostkeeperVersion
from hostkeeper_hook import Class, Phase, Step, Verdict
from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.fakes_apt import Deb, Entry
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_install.repository_config import Repositories, Repository, parse
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe, FakeServiceManager
from hostkeeper_observe.observe import ObserveOptions
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ActiveState, ExeStat
from hostkeeper_observe.proc import digest_open_file
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import (
    Blob,
    Container,
    Hook,
    InstallerBounds,
    Location,
    Manifest,
    Param,
    Place,
    StepBounds,
    Target,
)
from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import chmod, join, mkdir_p, read_text, symlink, write_atomic
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record import SCHEMA, AwaitingRestart, HookSel, Loaded, Progress, Record, State
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_consts import APT_RELEASE_BINARY, REASON_AWAITING_RESTART, binary_dir
from hostkeeper_daemon.testing_launcher import AptHook
from hostkeeper_daemon.testing_manifest import manifest_text
from hostkeeper_daemon.testing_orders import (
    BASE,
    d,
    force_order,
    force_rollback_order,
    install_order,
    update_order,
    with_entry,
)
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import Rig
from hostkeeper_daemon.testing_versions import entry_of, hook_path

comptime HK = "hostkeeper"
"""The service of hostkeeper itself."""
comptime OLD = "0.1.0"
"""The version the host runs: the daemon under test."""
comptime NEW = "0.2.0"
"""The version it is ordered to."""
comptime LATER = "0.3.0"
"""A later version."""

comptime REPO = "komira-stable"
"""The repository the host's entry names."""
comptime URI = "file:/srv/hostkeeper-apt"
"""Its URI: a directory of the host."""

comptime DEB_UNIT = "/usr/lib/systemd/system/hostkeeper.service"
"""Where the deb installs the unit."""
comptime DEB_WANTS = "/units/multi-user.target.wants/hostkeeper.service"
"""The `WantedBy=` link of the deb's `systemctl enable`, in the rig's unit directory."""
comptime DEB_UNIT_NAME = "hostkeeper.service"
"""The unit hostkeeper's package runs."""
comptime _DEB_UNIT_PATH = "usr/lib/systemd/system/hostkeeper.service"
"""Where the unit is in hostkeeper's package."""
comptime _SHIPPED_UNIT_FILE = "packaging/linux/units/hostkeeper.service"
"""The unit hostkeeper's package carries, below the test's working directory (a `test_data` key)."""
comptime _TEST_UNIT = "[Unit]\nDescription=hostkeeper\n[Service]\nExecStart=/usr/bin/hostkeeper daemon\n[Install]\nWantedBy=multi-user.target\n"
"""The unit a test `.deb` of hostkeeper carries: it starts the daemon and is wanted by the multi-user target."""


def own(text: String) raises -> HostkeeperVersion:
    """`text`, a `major.minor.patch`, as a daemon's own version."""
    return HostkeeperVersion.parse(text)


def selfupdate_pv(version: String) -> String:
    """The package version of the release `version` in the repository."""
    return version + "-1"


def binary_text(version: String) -> String:
    """The text of hostkeeper's binary of `version` in the tests."""
    return "#!hostkeeper " + version + "\n"


def shipped_unit() raises -> String:
    """The unit file hostkeeper's package carries, read from the repository's copy."""
    return read_text(_SHIPPED_UNIT_FILE)


def hk_deb(version: String, unit: String) -> Deb:
    """hostkeeper's `.deb` of `version`: its binary and the unit `unit`, with the maintainer scripts its own package keeps."""
    return (
        Deb.new(HK, selfupdate_pv(version), "amd64")
        .file("usr/bin/hostkeeper", 0o755, binary_text(version))
        .file(_DEB_UNIT_PATH, 0o644, unit)
        .member("postinst")
        .member("prerm")
    )


def hk_manifest(floor: String) -> Manifest:
    """The manifest of hostkeeper's entry: its unit, no hook program (its steps are built in), the floor `floor`, the installer's
    bounds."""
    var bounds = StepBounds(UInt64(60), UInt64(60), UInt64(60), UInt64(60), UInt64(60), None)
    var hook = Hook(
        List[String](),
        Optional[String](),
        Optional[StepBounds](bounds^),
        UInt64(300),
        None,
        None,
        Optional[String](),
        Optional[String](),
        None,
    )
    var run = List[String]()
    run.append(String(DEB_UNIT_NAME))
    return Manifest(
        Optional[String](String(HK)),
        Optional[Hook](hook^),
        run^,
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        floor,
        List[Container](),
        Optional[InstallerBounds](InstallerBounds(UInt64(60), UInt64(60), UInt64(60))),
        None,
    )


def _apt_entry(var manifest: Manifest, version: String, pin: String) -> Target:
    """The apt entry of `manifest`, at the package version of `version`, pinned to `pin`, from the repository `REPO`."""
    return Target(
        Installer.APT.as_str(),
        List[Location](),
        pin,
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](manifest^),
        Optional[String](String(REPO)),
        Optional[String](selfupdate_pv(version)),
    )


def _service_manifest(service: String, version: String) -> String:
    """The manifest of a service the rig publishes: the daemon's test double (`testing_manifest.manifest_text`) with its one run
    unit, which the repository installer's entries require."""
    return manifest_text(service, version) + "\n[units]\nrun = [\"" + service + ".service\"]\n"


def _service_unit(service: String) -> String:
    """The unit file of a service the rig publishes: it starts the program under the service's package and is wanted by the
    multi-user target."""
    return (
        "[Unit]\nDescription="
        + service
        + "\n[Service]\nExecStart=/usr/bin/"
        + service
        + "\n[Install]\nWantedBy=multi-user.target\n"
    )


def repositories(keys: String) raises -> Repositories:
    """The host's repository entries: `main`, at `URI`, its key in `keys`."""
    mkdir_p(keys)
    var text = "Types: deb\nURIs: " + String(URI) + "\nSuites: stable\nComponents: main\nSigned-By: " + join(keys, "main.gpg") + "\n"
    var entries = List[Repository]()
    entries.append(parse(REPO, text, keys))
    return Repositories(entries^)


def apt_ports(rig: Rig[AptHook]) raises -> TestPorts[AptHook]:
    """The ports of the daemon on `rig`: apt announced, the repository entry `main` configured."""
    var ports = rig.ports()
    var installers = List[Installer]()
    installers.append(Installer.APT)
    ports.announcement = Announcement(installers^, Optional[Family](Family.DEB))
    ports.repository = rig.repository_ports(repositories(rig.dir.join("keys")))
    return ports^


def _unpublish(host: AptHost, package: String, version: String):
    """Drops the package `package` at `version` from the fake's model and from every repository that lists it: a repository
    lists a version once, so a release published again replaces the one before (the Rust `publish_replacing`'s `edit`)."""
    var debs = List[Deb]()
    for i in range(len(host._state[].debs)):
        ref old = host._state[].debs[i]
        if not (old.package == package and old.version == version):
            debs.append(old.copy())
    host._state[].debs = debs^
    for r in range(len(host._state[].repos)):
        var entries = List[Entry]()
        for i in range(len(host._state[].repos[r].repo.entries)):
            ref old = host._state[].repos[r].repo.entries[i]
            if not (old.package == package and old.version == version):
                entries.append(old.copy())
        host._state[].repos[r].repo.entries = entries^


def awaiting(resent: Bool) -> Reply:
    """The reply of an update whose new binary has not run yet."""
    return Reply.finished(Verdict.deferred(Optional[UInt64]()), Optional[String](String(REASON_AWAITING_RESTART)), resent)


def refused_before_commit(class_: Class, reason: String) -> Reply:
    """The reply of an update that ran to `Failed` before the commit, blamed on `class_`, with `reason`, now."""
    return Reply.finished(Verdict.failed(Phase.BEFORE_COMMIT, class_), Optional[String](reason), False)


def fell_back() -> Tuple[Verdict, Optional[String]]:
    """The verdict of a version whose new binary fell back, with its reason."""
    return (Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String](String("self_update_fallback")))


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def record_of(service: String, var state: State) -> Record:
    """A step record of `service` in `state`, of the update to `2.0`, try 1."""
    var rec = Record(
        SCHEMA,
        service,
        "2.0",
        _repeat("ab", 32),
        d(),
        Optional[String](_repeat("ef", 32)),
        UInt64(1),
        "/state/" + service + "/params.toml",
        Step.VERIFY,
        UInt32(1),
        state^,
        HookSel.NEW,
        Progress(),
    )
    rec.order_try = Optional[UInt64](UInt64(1))
    return rec^


def put_record(rig: Rig[AptHook], service: String, rec: Record) raises:
    """Writes `rec` as the step record of `service` under the rig's state directory."""
    var dir = join(rig.state, service)
    mkdir_p(dir)
    chmod(dir, 0o700)
    RecordStore(dir).save(rec)


struct _Entries(Movable):
    """The releases a `SelfRig` published: the key is `<service> <version>`."""

    var lock: SpinMutex
    var keys: List[String]
    var entries: List[Target]

    def __init__(out self):
        self.lock = SpinMutex()
        self.keys = List[String]()
        self.entries = List[Target]()


struct SelfRig(Copyable, Movable):
    """A rig whose host runs hostkeeper at `OLD`: its package installed (`current` names it), its binary directory with `OLD`
    staged and `current`, and the release of `NEW`, with its binary, published in the repository (`new`); or the same with no
    package of hostkeeper installed (`bootstrapped`). A handle: copies share the rig, the apt fake and the published entries."""

    var rig: Rig[AptHook]
    """The rig (a handle)."""
    var host: AptHost
    """The fake of apt, dpkg and dpkg-deb the daemon's tool runs go to."""
    var _entries: ArcPointer[_Entries]

    def __init__(out self, var rig: Rig[AptHook], var host: AptHost):
        self.rig = rig^
        self.host = host^
        self._entries = ArcPointer[_Entries](_Entries())

    @staticmethod
    def new(name: String) raises -> Self:
        """`bootstrapped`, with hostkeeper's package installed at `OLD`."""
        var s = Self.bootstrapped(name)
        s._installed_hk(String(OLD))
        return s^

    def _installed_hk(self, version: String) raises:
        """The version `version` of hostkeeper in the packages directory as the repository installer leaves one, `current` naming
        it."""
        var entry = _apt_entry(hk_manifest("0.1.0"), version, d())
        var dir = self.rig.store.add_entry(HK, version, entry, False)
        var binary = join(dir, APT_RELEASE_BINARY)
        var cut = binary.rfind("/").or_else(-1)
        var parent = String(binary[byte=:cut])
        var leaf = String(binary[byte = cut + 1 :])
        mkdir_p(parent)
        write_atomic(parent, leaf, binary_text(version).as_bytes())
        chmod(binary, 0o755)
        self.rig.store.seal(HK, version, d())
        self.rig.store.link(HK, "current", version)

    @staticmethod
    def recorded(name: String) raises -> Self:
        """`new` on a host whose `placed.json` also records hostkeeper's package, as the installer wrote it when it installed
        `OLD` (and the package manager holds it at that version): the host reports `apt` as the installer hostkeeper runs with, so
        that the coordinator orders it an update."""
        var s = Self.new(name)
        s.host.set_installed(HK, selfupdate_pv(OLD), "i", True)
        var record = s.rig.placed_record()
        var entry = InstalledEntry(Installer.APT.as_str())
        entry.package = Optional[String](String(HK))
        entry.version = Optional[String](selfupdate_pv(OLD))
        entry.repository = Optional[String](String(REPO))
        record.put_installed(HK, entry^)
        s.rig.save_placed(record)
        return s^

    @staticmethod
    def bootstrapped(name: String) raises -> Self:
        """A rig whose host runs hostkeeper at `OLD` as the deb or the pkg installs it: its binary directory with `OLD` staged and
        `current`, as the packaged start's seed leaves it at the first start, and no package of hostkeeper installed (nothing
        under the packages directory names it `current`). The release of `NEW`, with its binary, is published in the
        repository."""
        var hook = AptHook.new()
        var rig = Rig[AptHook].new(name, hook.copy())
        # The packages directory, as the daemon's start makes it.
        mkdir_p(rig.packages_dir)
        var host = AptHost(rig.dir.join("installer.lock"), Notes())
        hook.bridge(host.copy())
        var layout = Layout.new(binary_dir(rig.state))
        var old = rig.dir.join("old-binary")
        write_atomic(rig.dir.path, "old-binary", binary_text(OLD).as_bytes())
        layout.stage(OLD, old)
        layout.switch(OLD)
        var s = Self(rig^, host^)
        _ = s.release(String(NEW))
        return s^

    @staticmethod
    def deb(name: String) raises -> Self:
        """A rig whose host runs hostkeeper at `OLD` as the deb leaves it (`bootstrapped`), its unit enabled the way the deb's
        `systemctl enable` enables it: the `WantedBy=` link in the unit directory points at the unit the deb installed under
        `/usr/lib`, and `placed.json` lists nothing. The release of `NEW` is hostkeeper's as CI packages it (`shipped_release`)."""
        var s = Self.bootstrapped(name)
        _ = s.shipped_release(String(NEW))
        var wants = s.rig.host_path(DEB_WANTS)
        var cut = wants.rfind("/").or_else(-1)
        mkdir_p(String(wants[byte=:cut]))
        symlink(DEB_UNIT, wants)
        return s^

    def ports(self) raises -> TestPorts[AptHook]:
        """The ports of the daemon on the rig: apt announced, the repository entry `main` configured."""
        return apt_ports(self.rig)

    def _remember(self, service: String, version: String, entry: Target):
        var key = service + " " + version
        self._entries[].lock.lock()
        var at = -1
        for i in range(len(self._entries[].keys)):
            if self._entries[].keys[i] == key:
                at = i
                break
        if at >= 0:
            self._entries[].entries[at] = entry.copy()
        else:
            self._entries[].keys.append(key)
            self._entries[].entries.append(entry.copy())
        self._entries[].lock.unlock()

    def _publish_replacing(self, var deb: Deb) -> String:
        """Publishes `deb` in the repository in place of the package of its name and version that was published before, if any (a
        repository lists a version once); answers its pin."""
        _unpublish(self.host, deb.package, deb.version)
        return self.host.publish(URI, deb)

    def _publish_as(self, service: String, version: String, var deb: Deb, var manifest: Manifest) -> Target:
        """Publishes `deb` of `service` at `version` in the repository, with the manifest `manifest`: the entry the orders of that
        release carry."""
        var pin = self._publish_replacing(deb^)
        var entry = _apt_entry(manifest^, version, pin)
        self._remember(service, version, entry)
        return entry^

    def release(self, version: String) raises -> Target:
        """The release of hostkeeper at `version`, with its binary, published in the repository."""
        return self.release_with_floor(version, "0.1.0")

    def release_with_floor(self, version: String, floor: String) raises -> Target:
        """The release of hostkeeper at `version` whose package declares the floor `floor`, with its binary, published in the
        repository."""
        return self._publish_as(HK, version, hk_deb(version, _TEST_UNIT), hk_manifest(floor))

    def release_without_binary(self, version: String) raises -> Target:
        """The release of hostkeeper at `version` published with no hostkeeper binary."""
        return self._publish_as(HK, version, hk_deb(version, _TEST_UNIT).without("usr/bin/hostkeeper"), hk_manifest("0.1.0"))

    def shipped_release(self, version: String) raises -> Target:
        """The release of hostkeeper at `version` as CI packages it: its binary and the unit hostkeeper's package carries,
        `usr/lib/systemd/system/hostkeeper.service`, which its manifest runs."""
        return self._publish_as(HK, version, hk_deb(version, shipped_unit()), hk_manifest("0.1.0"))

    def publish_service(self, service: String, version: String) raises -> Target:
        """The package of `service` at `version`, published in the repository, with the manifest the daemon's test doubles write
        (`testing_manifest.manifest_text`): a hook program in its tree, which the rig's launcher answers for."""
        var parsed = entry_of(service, version, _service_manifest(service, version))
        var entry = parsed.entry.copy()
        var deb = Deb.new(service, selfupdate_pv(version), "amd64").file(
            "usr/lib/systemd/system/" + service + ".service", 0o644, _service_unit(service)
        )
        if parsed.hook:
            deb = deb.file(hook_path(service), 0o755, "#!hook\n")
        entry.digest = self._publish_replacing(deb^)
        self._remember(service, version, entry)
        return entry^

    def installed_service(self, service: String) raises:
        """`service` runs at `BASE` with a package the installer staged, `current` naming it."""
        var parsed = entry_of(service, String(BASE), _service_manifest(service, String(BASE)))
        _ = self.rig.store.add_entry(service, String(BASE), parsed.entry, parsed.hook)
        self.rig.store.seal(service, String(BASE), d())
        self.rig.store.link(service, "current", String(BASE))

    def entry_of(self, service: String, version: String) raises -> Target:
        """The entry of the release of `service` at `version` published on the rig."""
        var key = service + " " + version
        self._entries[].lock.lock()
        for i in range(len(self._entries[].keys)):
            if self._entries[].keys[i] == key:
                var found = self._entries[].entries[i].copy()
                self._entries[].lock.unlock()
                return found^
        self._entries[].lock.unlock()
        raise Error("no release of " + service + " " + version + " was published")

    def pin(self, version: String) raises -> String:
        """The pin of the release of hostkeeper at `version` the repository answered."""
        return self.entry_of(HK, version).digest

    def update_of(self, service: String, version: String, order_try: UInt64) raises -> Order:
        """An `update` of `service` to `version`, try `order_try`, carrying the entry of its release."""
        var entry = self.entry_of(service, version)
        return with_entry(update_order(service, version, entry.digest, order_try), entry)

    def install_order(self, version: String, order_try: UInt64) raises -> Order:
        """An `install` of hostkeeper at `version`, try `order_try`."""
        var entry = self.entry_of(HK, version)
        return with_entry(install_order(HK, version, entry.digest, order_try), entry)

    def rollback_order(self, version: String, order_try: UInt64) raises -> Order:
        """A `force_rollback` of hostkeeper to `version`, try `order_try`."""
        var entry = self.entry_of(HK, version)
        return with_entry(force_rollback_order(HK, version, entry.digest, order_try), entry)

    def force_order(self, version: String, order_try: UInt64, generation: UInt64) raises -> Order:
        """A `force` of hostkeeper at `version`, try `order_try`, halt generation `generation`."""
        var entry = self.entry_of(HK, version)
        return with_entry(force_order(HK, version, entry.digest, order_try, generation), entry)

    def order(self, version: String, order_try: UInt64) raises -> Order:
        """An `update` of hostkeeper to `version`, try `order_try`."""
        return self.update_of(HK, version, order_try)

    def tool_runs(self) -> Int:
        """The tool runs of the fake of apt and dpkg so far: what staging and activating a version cost, none for an order that
        stopped before them."""
        return len(self.host.calls())

    def hk_steps(self) -> List[Step]:
        """Every step of hostkeeper the launcher ran, in order. The steps of hostkeeper's own package are built in (it has no hook
        program), so the launcher runs none of them."""
        return self.rig.launcher.steps(HK)

    def daemon_at(self, version: String) raises -> Daemon[TestPorts[AptHook]]:
        """A daemon of version `version` on the rig."""
        return Daemon[TestPorts[AptHook]](self.rig.daemon_config(), self.rig.dirs(), self.ports(), own(version))

    def daemon(self) raises -> Daemon[TestPorts[AptHook]]:
        """The daemon of `OLD`."""
        return self.daemon_at(String(OLD))

    def daemon_running_as(self, version: String, unit: String) raises -> Daemon[TestPorts[AptHook]]:
        """A daemon of version `version` on the rig, observed as the host observes it: the daemon's own observer over the rig's
        service manager and processes, the daemon running as `unit` (its unit is `hostkeeper`'s when the manifest names none)."""
        var units = List[String]()
        units.append(unit.copy())
        var observer = Observer[FakeServiceManager, FakeProcessProbe, FakeHealthClient, FakeExpectedExe](
            self.rig.manager.copy(),
            self.rig.process.copy(),
            self.rig.health.copy(),
            self.rig.expected.copy(),
            ObserveOptions(),
        ).with_run_of(String(SELF_SERVICE), units^)
        var ports = self.ports()
        ports.observer = observer^
        return Daemon[TestPorts[AptHook]](self.rig.daemon_config(), self.rig.dirs(), ports^, own(version))

    def runs(self, unit: String, version: String, pid: UInt32) raises:
        """The service manager runs `unit` as the process `pid`, whose executable is the binary directory's file of `version`."""
        var fd = openat(at_cwd(), self.layout().version_path(version), OpenFlags.READ_ONLY)
        var digest = digest_open_file(fd)
        var stat = ExeStat(UInt64(1), Int64(pid), Int64(0))
        self.rig.process.set(pid, UInt64(pid), stat, digest.copy())
        self.rig.manager.set(unit, ActiveState.ACTIVE, Optional[UInt32](pid))
        self.rig.expected.seal(HK, version, digest)

    def switch_the_old_way(self, version: String) raises:
        """Turns the hand-over an order of hostkeeper to `version` left (`next` linked, the wait naming it with a start count) into
        what a release before the hand-over wrote: `current` switched to `version`, `previous` the old binary, no `next`, and a wait
        with no `next` and no count."""
        var layout = self.layout()
        layout.switch(version)
        layout.remove_next()
        var store = RecordStore(self.hk_state())
        var loaded = store.load()
        if loaded.kind != Loaded.CURRENT:
            raise Error("no record")
        var rec = loaded.record.take()
        if not rec.progress.awaiting_restart:
            raise Error("a wait")
        var wait = rec.progress.awaiting_restart.take()
        wait.next = Optional[String]()
        wait.starts = Optional[UInt32]()
        rec.progress.awaiting_restart = Optional[AwaitingRestart](wait^)
        store.save(rec)

    def layout(self) -> Layout:
        """The binary directory."""
        return Layout.new(binary_dir(self.rig.state))

    def current(self) raises -> Optional[String]:
        """The version `current` of the binary directory names."""
        return self.layout().current()

    def hk_state(self) -> String:
        """The state directory of the service `hostkeeper`."""
        return join(self.rig.state, HK)
