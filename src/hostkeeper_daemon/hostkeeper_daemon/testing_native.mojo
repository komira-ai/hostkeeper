# =============================================================================
# testing_native.mojo -- what the tests of hostkeeper's own native package share: a host whose daemon announces apt, hostkeeper's
# binary directory with `V1` staged and `current`, and hostkeeper's `.deb` of each version published in the host's repository.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/support_native/mod.rs (docs/design/packages-native.md, sections 10.4 and 10.6).
# Its versions are above every row of the compiled rollback table (`rollback_floor`), so a rollback between them is not refused
# for its version: `V1` runs, `V2` is ordered, `V3` comes later. Like `testing_selfupdate` this is library code of the package.
#
# Deviations from the Rust:
#   * `NativeRig` is a handle (the rig and the apt fake are), not generic (its hook is `AptHook`).
#   * `succeeded()` (the Rust `succeeded`) is `testing_assert.succeeded`, the one definition; here it is `self_succeeded`, as the
#     API names it. `pv` is `testing_selfupdate.selfupdate_pv`, which `hk_deb_native` and `hk_entry` use.
#   * `ports_with_fs` gives the bundle the filesystem `fs` (`TestPorts.fs`; its `roots` are the rig's, which are the Rust
#     `support::roots()`), where the Rust names a `Placement { roots, fs }`.
#   * `hk_manifest` is not defined: the native entry is `testing_apt.apt_entry` with its manifest's package and run unit changed
#     (`hk_entry`), which is what `Manifest { package, run, ..support_apt::manifest() }` is.
#   * `start` returns the `Started` of the daemon; a start that fails is an error the test sees as a raise, where the Rust
#     `expect` panics.
# =============================================================================

from hostkeeper_placed.fakes import FaultFs
from hostkeeper_placed.store import InstalledEntry
from hostkeeper_proto.agent import Order
from hostkeeper_proto.release import Manifest, Target
from hostkeeper_steps._sys import chmod, join, mkdir_p, readlink, write_atomic
from hostkeeper_steps.record import Loaded, Record, State
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_install.fakes_apt import Deb
from hostkeeper_install.fakes_apt import FakeHost as AptHost

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.start import Started, startup
from hostkeeper_daemon.testing_apt import apt_entry
from hostkeeper_daemon.testing_launcher import AptHook
from hostkeeper_daemon.testing_orders import force_rollback_order, install_order, update_order, with_entry
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import Rig
from hostkeeper_daemon.testing_selfupdate import (
    DEB_UNIT_NAME,
    HK,
    URI,
    apt_ports,
    binary_text,
    own,
    selfupdate_pv,
)

comptime V1 = "1.0.0"
"""The version the host runs."""
comptime V2 = "1.1.0"
"""The version it is ordered to."""
comptime V3 = "1.2.0"
"""A later version."""

comptime DEB_UNIT_PATH = "usr/lib/systemd/system/hostkeeper.service"
"""Where hostkeeper's unit is in its `.deb`."""
comptime _NATIVE_UNIT = "[Unit]\nDescription=hostkeeper\n[Service]\nExecStart=/usr/bin/hostkeeper daemon\n[Install]\nWantedBy=multi-user.target\n"
"""The unit hostkeeper's `.deb` installs: it starts the daemon and is wanted by the multi-user target."""


struct NativeRig(Copyable, Movable):
    """A host that runs hostkeeper at `V1`, set up from its `.deb`: its binary directory with `V1` `current`, as the packaged
    start's seed leaves it, and nothing under the packages directory. A handle: copies share the rig and the apt fake."""

    var rig: Rig[AptHook]
    """The rig (a handle)."""
    var host: AptHost
    """The fake of apt and dpkg the daemon's tool runs go to."""
    var events: Notes
    """The log the fake writes each run to."""

    def __init__(out self, var rig: Rig[AptHook], var host: AptHost, var events: Notes):
        self.rig = rig^
        self.host = host^
        self.events = events^

    @staticmethod
    def new(name: String) raises -> Self:
        """The host, its binary directory staged with `V1`, `current` naming it, the unit directory watched by the fake."""
        var hook = AptHook.new()
        var rig = Rig[AptHook].new(name, hook.copy())
        mkdir_p(rig.packages_dir)
        var events = Notes()
        var host = AptHost(rig.dir.join("installer.lock"), events.copy())
        hook.bridge(host.copy())
        host.watch_units(rig.host_path("/units"), "/units")
        var layout = Layout.new(binary_dir(rig.state))
        var old = rig.dir.join("v1-binary")
        write_atomic(rig.dir.path, "v1-binary", binary_text(V1).as_bytes())
        layout.stage(V1, old)
        layout.switch(V1)
        return Self(rig^, host^, events^)

    def ports(self) raises -> TestPorts[AptHook]:
        """The daemon's ports: apt announced, the entry `main` configured."""
        return apt_ports(self.rig)

    def ports_with_fs(self, fs: FaultFs) raises -> TestPorts[AptHook]:
        """The ports, placement going through `fs` (a filesystem that fails where the test says)."""
        var ports = self.ports()
        ports.fs = fs.copy()
        return ports^

    def root(self) -> String:
        """The scratch directory as `/`, for a `FaultFs`."""
        return self.rig.dir.path

    def daemon_with_fs(self, version: String, fs: FaultFs) raises -> Daemon[TestPorts[AptHook]]:
        """A daemon of `version` whose placement goes through `fs`."""
        return Daemon[TestPorts[AptHook]](
            self.rig.daemon_config(), self.rig.dirs(), self.ports_with_fs(fs), own(version)
        )

    def daemon_at(self, version: String) raises -> Daemon[TestPorts[AptHook]]:
        """A daemon of `version` on the host, the way an order reaches it (no start)."""
        return Daemon[TestPorts[AptHook]](self.rig.daemon_config(), self.rig.dirs(), self.ports(), own(version))

    def start(self, version: String) raises -> Started[TestPorts[AptHook]]:
        """The start of the daemon of `version` on the host: settlement, the `activate` of its own package, the adoption, the
        boot pass. The state directory is made at 0700 first."""
        mkdir_p(self.rig.state)
        chmod(self.rig.state, 0o700)
        return startup(self.rig.settings(), self.ports(), own(version))

    def publish(self, version: String) -> String:
        """Publishes hostkeeper's `.deb` of `version` in the repository, answers its pin."""
        return self.host.publish(URI, hk_deb_native(version))

    def version_dir(self, version: String) -> String:
        """The version directory of `version` of hostkeeper."""
        return join(join(self.rig.packages_dir, HK), version)

    def linked(self, link: String) -> Optional[String]:
        """The version a link of hostkeeper's packages directory (`current`, `previous`) names; none when it is not there."""
        try:
            return Optional[String](readlink(join(join(self.rig.packages_dir, HK), link)))
        except:
            return Optional[String]()

    def layout(self) -> Layout:
        """The binary directory."""
        return Layout.new(binary_dir(self.rig.state))

    def record(self) -> Optional[Record]:
        """hostkeeper's step record; none when there is none or it is not this binary's."""
        try:
            var loaded = RecordStore(join(self.rig.state, HK)).load()
            if loaded.kind == Loaded.CURRENT:
                return loaded.record.copy()
        except:
            pass
        return Optional[Record]()

    def installed(self) raises -> Optional[InstalledEntry]:
        """hostkeeper's `installed` entry of `placed.json`."""
        return self.rig.placed_record().installed_entry(HK)

    def labels_since(self, from_: Int) -> List[String]:
        """The labels of the fake's tool runs from call number `from_` on."""
        var calls = self.host.calls()
        var out = List[String]()
        for i in range(from_, len(calls)):
            out.append(calls[i].label.copy())
        return out^

    def calls(self) -> Int:
        """The number of tool runs so far."""
        return len(self.host.calls())


def hk_deb_native(version: String) -> Deb:
    """hostkeeper's `.deb` of `version`: its binary and its unit, with the maintainer scripts its own package keeps."""
    return (
        Deb.new(HK, selfupdate_pv(version), "amd64")
        .file("usr/bin/hostkeeper", 0o755, binary_text(version))
        .file(DEB_UNIT_PATH, 0o644, _NATIVE_UNIT)
        .member("postinst")
        .member("prerm")
    )


def hk_entry(version: String, pin: String) -> Target:
    """hostkeeper's apt entry of the release `version`, pinned to `pin`: its unit, no hook, the installer's bounds."""
    var entry = apt_entry(selfupdate_pv(version), pin)
    var manifest = entry.manifest.take()
    manifest.package = Optional[String](String(HK))
    var run = List[String]()
    run.append(String(DEB_UNIT_NAME))
    manifest.run = run^
    entry.manifest = Optional[Manifest](manifest^)
    return entry^


def update_hk(version: String, pin: String, order_try: UInt64) -> Order:
    """The `update` of hostkeeper to `version` through its `.deb`, pinned to `pin`."""
    return with_entry(update_order(HK, version, pin, order_try), hk_entry(version, pin))


def install_hk(version: String, pin: String, order_try: UInt64) -> Order:
    """The `install` of hostkeeper at `version` through its `.deb`, pinned to `pin`."""
    return with_entry(install_order(HK, version, pin, order_try), hk_entry(version, pin))


def rollback_hk(version: String, pin: String, order_try: UInt64) -> Order:
    """The `force_rollback` of hostkeeper to `version` through its `.deb`, pinned to `pin`."""
    return with_entry(force_rollback_order(HK, version, pin, order_try), hk_entry(version, pin))


def self_succeeded() -> Reply:
    """A reply that ran to `Succeeded` now, with no reason."""
    return Reply.finished(Verdict.succeeded(False), Optional[String](), False)


def succeeded_state() -> State:
    """The finished state of a record: `Succeeded` with no reason."""
    return State.finished(Verdict.succeeded(False), Optional[String]())


def activate_failed(reason: String) -> State:
    """The finished state of a record whose package's `activate` failed for `reason`."""
    return State.finished(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String](reason))
