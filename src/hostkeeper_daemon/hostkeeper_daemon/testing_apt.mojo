# =============================================================================
# testing_apt.mojo -- a daemon whose host has apt: the repository installer's fake of apt, dpkg and dpkg-deb answers every tool
# run of the daemon's step launcher.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support_apt/mod.rs (its `AptRig`, its packages, its manifest and entry, its `seen`
# readers). The fake (`hostkeeper_install.fakes_apt.FakeHost`, imported `as AptHost`: the cli's fake host is another type) answers
# each tool run through the launcher's own call (`AptHook.bridge`), so the daemon's tools port is the one a host runs. The host's
# one repository entry, `komira-stable` (the channel of the coordinator's `komira` with the suite `stable`), is a `file:`
# repository.
#
# Deviations from the Rust:
#   * `AptRig` is a handle (every field is one, so its copies share the rig, the fake and the events); its `hook` is the `AptHook`
#     the rig's launcher holds, which `bridge` was called on, so a test can arm it (`refuse_reloads`) after the rig is made.
#   * `AptRig.new()` makes the `AptRig[AptHook]` (`StdApt`): a test never names `AptRig[...]`; `with_hook` is the one that takes a
#     test's own hook (`testing_host.NativeHost.with_hook`). `daemon` and `ports` raise what the Rust `expect`s (the keys directory
#     that cannot be made). `daemon_waiting` is ported though no Mojo test uses it yet.
#   * `SERVICE` of the Rust is `APT_SERVICE` (the tests import it beside their own `SERVICE`), and `entry` is `apt_entry` (the
#     name `entry` is a local of nearly every test).
#   * `Manifest { .. }` and `Target { .. }` are built field by field in the generated structs' order.
#   * `seen::failed`, `seen::deferred`, `seen::succeeded`, `seen::web` and `seen::shared` are not here: `testing_assert` holds the
#     reply builders and `name`, and a `Daemon` is a handle (`shared` has nothing to wrap). `install_of`, `update_of` and the other
#     order builders of `seen` are `testing_apt_services`'s (they take the `StdApt` this module defines).
#   * `unit_calls` gives the calls as text (`stop <unit>`, `start <unit>`), where the Rust gives `UnitCall`s; `recorded` takes any
#     daemon, `held` gives the `Inst` of the fake.
#   * `open_up` raises what the Rust `expect`s, and takes the directory as text.
#   * `TestDaemon` is the daemon type of every apt rig; `testing_host` imports it from here.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_install.announce import Announcement, Family
from hostkeeper_install.fakes_apt import Deb
from hostkeeper_install.fakes_apt import FakeHost as AptHost
from hostkeeper_install.fakes_apt import Inst
from hostkeeper_install.repository_config import Repositories, Repository, parse
from hostkeeper_placed.fakes import Event, UnitCall
from hostkeeper_placed.store import InstalledEntry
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
from hostkeeper_steps._sys import chmod, join, list_names, lstat, mkdir_p, readlink
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.testing_launcher import AptHook, LauncherHook
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import Rig

comptime REPO = "komira-stable"
"""The repository the host's entry names."""
comptime URI = "file:/srv/hostkeeper-apt"
"""Its URI: a directory of the host."""
comptime APT_SERVICE = "web"
"""The service and its package."""
comptime UNIT = "web.service"
"""The unit the service runs."""
comptime PROGRAM = "usr/bin/web"
"""What the package installs as its program."""
comptime HOOK_PROGRAM = "usr/lib/web/web"
"""Where the hooked package installs its hook program."""

comptime TestDaemon = Daemon[TestPorts[AptHook]]
"""The daemon of every apt rig, and of every native host built on one."""


def repositories(keys: String) raises -> Repositories:
    """The host's repository entries: `komira-stable`, at `URI`, its key in `keys` (made when it is not there)."""
    mkdir_p(keys)
    var text = "Types: deb\nURIs: " + String(URI) + "\nSuites: stable\nComponents: main\nSigned-By: " + join(keys, "main.gpg") + "\n"
    var entries = List[Repository]()
    entries.append(parse(String(REPO), text, keys))
    return Repositories(entries^)


struct AptRig[H: LauncherHook](Copyable, Movable):
    """A rig whose daemon announces apt, with the fake answering its tool runs. A handle: copies share the rig and the fake."""

    var rig: Rig[Self.H]
    """The rig: the directories, the fakes of the daemon's ports."""
    var host: AptHost
    """The fake of apt, dpkg and dpkg-deb the launcher's tool runs go to."""
    var hook: AptHook
    """The hook the rig's launcher holds: the bridge to `host`, and what a test arms on it."""
    var events: Notes
    """What the fake notes of its runs (the lines it is given at its start)."""

    def __init__(out self, var rig: Rig[Self.H], var host: AptHost, var hook: AptHook, var events: Notes):
        self.rig = rig^
        self.host = host^
        self.hook = hook^
        self.events = events^

    @staticmethod
    def with_hook(name: String, var hook: Self.H, apt: AptHook) raises -> Self:
        """A rig named `name` whose launcher runs `hook`; `apt` is the `AptHook` that `hook` delegates its tool runs to, and it is
        bridged to the fake here as `new` does for its own. The packages directory is made (as the daemon's start makes it) and
        the fake watches the unit directory."""
        var rig = Rig[Self.H].new(name, hook^)
        mkdir_p(rig.packages_dir)
        var events = Notes()
        var host = AptHost(rig.dir.join("installer.lock"), events.copy())
        apt.bridge(host.copy())
        host.watch_units(rig.host_path("/units"), "/units")
        return Self(rig^, host^, apt.copy(), events^)

    @staticmethod
    def new(name: String) raises -> AptRig[AptHook]:
        """A rig named `name` whose launcher answers every tool run with the fake."""
        var hook = AptHook.new()
        return AptRig[AptHook].with_hook(name, hook.copy(), hook)

    def ports(self) raises -> TestPorts[Self.H]:
        """The daemon's ports: apt announced, the entry `main` configured."""
        var keys = self.rig.dir.join("keys")
        var ports = self.rig.ports()
        var installers = List[Installer]()
        installers.append(Installer.APT)
        ports.announcement = Announcement(installers^, Optional[Family](Family.DEB))
        ports.repository = self.rig.repository_ports(repositories(keys))
        return ports^

    def daemon(self) raises -> Daemon[TestPorts[Self.H]]:
        """A daemon on the rig's directories with the apt ports."""
        return self.rig.daemon_with(self.ports())

    def daemon_waiting(self, secs: UInt64) raises -> Daemon[TestPorts[Self.H]]:
        """The daemon of `daemon`, whose steps wait `secs` at most for the package manager's lock (`--package-lock-wait-secs`)."""
        var ports = self.ports()
        var repository = ports.repository.copy().with_lock_wait_secs(secs)
        ports.repository = repository^
        return self.rig.daemon_with(ports^)

    def publish(self, deb: Deb) -> String:
        """Publishes `deb` in the repository and answers its pin."""
        return self.host.publish(String(URI), deb)

    def version_dir(self, version: String) -> String:
        """The version directory of `version` of the service."""
        return join(join(self.rig.packages_dir, String(APT_SERVICE)), version)


comptime StdApt = AptRig[AptHook]
"""The apt rig every test builds (`StdApt.new(name)`)."""


def package(version: String) -> Deb:
    """The package of the service at `version`: its program, which prints `version`, and its unit, which starts the program and is
    wanted by `multi-user.target`."""
    return (
        Deb.new(String(APT_SERVICE), version, "amd64")
        .file(String(PROGRAM), 0o755, "#!/bin/sh\necho " + version + "\n")
        .file(
            "usr/lib/systemd/system/" + String(UNIT),
            0o644,
            "[Unit]\nDescription=web\n[Service]\nExecStart=/usr/bin/web\n[Install]\nWantedBy=multi-user.target\n",
        )
        .link("usr/lib/web/current", "../../bin/web")
    )


def hooked_package(version: String) -> Deb:
    """The package of the service at `version` whose hook program is `HOOK_PROGRAM`, and which installs `/usr/bin/web` as a link
    to it (so the manifest may name either path)."""
    return (
        package(version)
        .without(String(PROGRAM))
        .file(String(HOOK_PROGRAM), 0o755, "#!/bin/sh\nexit 0\n")
        .link(String(PROGRAM), "/usr/lib/web/web")
    )


def unlinked_package(version: String) -> Deb:
    """The package of the service at `version` with no `[Install]` section in its unit."""
    return package(version).file(
        "usr/lib/systemd/system/" + String(UNIT),
        0o644,
        "[Unit]\nDescription=web\n[Service]\nExecStart=/usr/bin/web\n",
    )


def manifest() -> Manifest:
    """The manifest of an entry of the service: its unit, the built-in steps (no hook command), the installer's bounds."""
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
    run.append(String(UNIT))
    return Manifest(
        Optional[String](String(APT_SERVICE)),
        Optional[Hook](hook^),
        run^,
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        String("0.1.0"),
        List[Container](),
        Optional[InstallerBounds](InstallerBounds(UInt64(60), UInt64(60), UInt64(60))),
        None,
    )


def apt_entry(package_version: String, pin: String) -> Target:
    """The apt entry of `package_version`, pinned to `pin`, from the repository `komira-stable`."""
    return Target(
        Installer.APT.as_str(),
        List[Location](),
        pin,
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](manifest()),
        Optional[String](String(REPO)),
        Optional[String](package_version),
    )


def hooked_entry(package_version: String, pin: String, command: List[String]) -> Target:
    """`apt_entry` whose manifest names `command` as its hook."""
    var target = apt_entry(package_version, pin)
    var made = target.manifest.take()
    if made.hook:
        var hook = made.hook.take()
        hook.command = command.copy()
        made.hook = Optional[Hook](hook^)
    target.manifest = Optional[Manifest](made^)
    return target^


def open_up(dir: String) raises:
    """Makes every directory under `dir` writable by its owner: an uninstall deletes the sealed, read-only version directories,
    which root does through their mode on a host and the test's own user cannot. Only the owner's bits are added: a directory that
    has them keeps its mode, which the digest of a sealed tree holds."""
    var found = lstat(dir)
    if not found or found.value().kind != FileKind.DIRECTORY:
        return
    chmod(dir, found.value().mode | 0o700)
    for name in list_names(dir):
        open_up(join(dir, name))


# ---- what the apt tests read of the daemon and of the host after an order -------------------------------------------------------


def held(version: String) -> Optional[Inst]:
    """The package as installed and held at `version`."""
    return Optional[Inst](Inst(String(APT_SERVICE), version, "i", True))


def linked(apt: AptRig[AptHook], link: String) -> Optional[String]:
    """The version `link` (`current` or `previous`) of the service names; none when there is no such link."""
    try:
        return Optional[String](readlink(join(join(apt.rig.packages_dir, String(APT_SERVICE)), link)))
    except:
        return None


def recorded[P: DaemonPorts](daemon: Daemon[P]) raises -> Optional[InstalledEntry]:
    """The `installed` entry of the service in `placed.json`."""
    var record = daemon.ctx.placer().store().load()
    return record.installed_entry(String(APT_SERVICE))


def unit_calls(apt: AptRig[AptHook]) -> List[String]:
    """The units the daemon asked the service manager to stop and start, in order: `stop <unit>` and `start <unit>`."""
    var out = List[String]()
    var events = apt.rig.placed_log.log().events()
    for i in range(len(events)):
        if events[i].kind != Event.UNIT:
            continue
        if events[i].call.kind == UnitCall.STOP:
            out.append("stop " + events[i].call.unit)
        elif events[i].call.kind == UnitCall.START:
            out.append("start " + events[i].call.unit)
    return out^


def labels_since(apt: AptRig[AptHook], from_: Int) -> List[String]:
    """The labels of the fake's tool runs from call number `from_` on."""
    var out = List[String]()
    var calls = apt.host.calls()
    for i in range(from_, len(calls)):
        out.append(calls[i].label.copy())
    return out^
