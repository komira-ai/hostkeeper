# =============================================================================
# testing_repository_unit.mojo -- what the tests of the daemon's repository installer share: the records on a scratch host, the
# repository installer on a rig, the entries and the update order those tests build.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/src/repository_tests.rs: `Host` (the `placed.json` records on a scratch host
# whose root is a scratch directory), `record`, `entry`, `apt_entry`, `order`, `ended`, `repository_with_units` and `repository`.
#
# Deviations from the Rust:
#   * The Rust `scratch` helper places the directory under the target directory's `tmp`; here `Scratch.new()` names it below the
#     test's own temporary directory.
#   * `repository_with_units` builds the repository installer of a daemon on a `Rig` (`daemon.ctx.repository()`), whose launcher,
#     package store, clock, filesystem and service manager are the rig's fakes: `RepoHost` keeps the rig (its scratch directory goes
#     with it), the installer, the service manager and the log. A rig's launcher is `Rig[H]`'s, so a test that answers the tool
#     runs gives the hook of its own.
#   * `order` seals the version directory `packages/web/2.0.0` of the rig's scratch directory, as the Rust does, and names the
#     digest `d()`.
#   * An error of a typed `raises` is caught by a helper that returns it (`activate_error`, `back_error`, `load_error` ...), where
#     the Rust says `expect_err`.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_hook import Params
from hostkeeper_install.repository_outcome import Failure
from hostkeeper_install.repository_record import PackageRecord, RecordError
from hostkeeper_placed.fakes import FakeUnitControl, FaultFs, Log
from hostkeeper_placed.placer import Placer
from hostkeeper_placed.rig import json_member
from hostkeeper_proto.release import Blob, Container, InstallerBounds, Location, Manifest, Param, Place, Target
from hostkeeper_steps._sys import chmod, join, mkdir, mkdir_p, read_text, unlink_if_there, write_private
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.order import Bounds, UpdateOrder
from hostkeeper_steps.switch import SwitchError

from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository import Repository
from hostkeeper_daemon.repository_records import PlacedRecords
from hostkeeper_daemon.repository_switch import BackTo
from hostkeeper_daemon.testing_launcher import LauncherHook
from hostkeeper_daemon.testing_orders import d
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_rig import Rig, roots
from hostkeeper_daemon_health.testing_scratch import Scratch


# ---- the records on a scratch host -------------------------------------------------------------------------------------------


comptime Records = PlacedRecords[FaultFs, FakeUnitControl]
"""The `installed` entries of `placed.json` over the rig's fakes."""


def records_on(fs: FaultFs) -> Records:
    """The records of the host over the filesystem `fs` and a service manager of its own."""
    return Records(Placer[FaultFs, FakeUnitControl](roots(), fs, FakeUnitControl.new(Log())))


struct Host(Movable):
    """The records on a host whose root is a scratch directory with a state directory `placed`."""

    var scratch: Scratch
    """The scratch directory."""
    var records: Records
    """The records, over a filesystem that never fails."""

    def __init__(out self, name: String) raises:
        var scratch = Scratch.new(name)
        mkdir(join(scratch.path, "placed"))
        self.records = records_on(FaultFs.new(scratch.path, Log()))
        self.scratch = scratch^

    def placed(self) -> String:
        """The path of `placed.json`."""
        return join(self.scratch.path, "placed/placed.json")

    def member(self, *path: String) raises -> String:
        """The member of `placed.json` the keys `path` name, as canonical JSON text (a string with its quotes)."""
        var text = read_placed(self.placed())
        for key in path:
            text = json_member(text, key)
        return text^


def read_placed(path: String) raises -> String:
    """The text of the file `path`."""
    return read_text(path)


def write_placed(host: Host, json: String) raises:
    """Writes `placed.json` as the text `json`, with the mode `fs::write` gives under the tests' umask."""
    _ = unlink_if_there(host.placed())
    write_private(host.placed(), json.as_bytes())
    chmod(host.placed(), 0o644)


def record(version: String) -> PackageRecord:
    """The record of `web-pkg` at `version` from the repository `main`, pending, with the enablement link of `web.service`."""
    var links = List[String]()
    links.append("/etc/systemd/system/multi-user.target.wants/web.service")
    return PackageRecord("apt", "web-pkg", version, "main", links^, True)


def load_error(records: Records, service: ServiceName) raises -> RecordError:
    """The error of `load`; a load that succeeds is an error of the test."""
    try:
        _ = records.load(service)
    except e:
        return e.copy()
    raise Error("a record error from load, got Ok")


def save_error(records: Records, service: ServiceName, record: PackageRecord) raises -> RecordError:
    """The error of `save`; a save that succeeds is an error of the test."""
    try:
        records.save(service, record)
    except e:
        return e.copy()
    raise Error("a record error from save, got Ok")


def clear_error(records: Records, service: ServiceName) raises -> RecordError:
    """The error of `clear`; a clear that succeeds is an error of the test."""
    try:
        records.clear(service)
    except e:
        return e.copy()
    raise Error("a record error from clear, got Ok")


def holder_error(records: Records, package: String, service: ServiceName) raises -> RecordError:
    """The error of `holder`; a holder that is read is an error of the test."""
    try:
        _ = records.holder(package, service)
    except e:
        return e.copy()
    raise Error("a record error from holder, got Ok")


# ---- the entries and the update order ----------------------------------------------------------------------------------------


def bare_manifest() -> Manifest:
    """A manifest that says nothing (the Rust `Manifest::default()`)."""
    return Manifest(
        Optional[String](),
        None,
        List[String](),
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        String(),
        List[Container](),
        None,
        None,
    )


def entry(installer: String) -> Target:
    """An entry of `installer` that says nothing else (the Rust `Target { installer, ..Target::default() }`)."""
    return Target(
        installer,
        List[Location](),
        String(),
        UInt64(0),
        Optional[Blob](),
        Optional[Manifest](),
        Optional[String](),
        Optional[String](),
    )


def apt_entry(remove_secs: Optional[UInt64]) -> Target:
    """An apt entry of the package `web-pkg` that runs `web.service`, naming no repository, with the purge bound `remove_secs`
    when given."""
    var manifest = bare_manifest()
    manifest.package = Optional[String]("web-pkg")
    manifest.run.append("web.service")
    if remove_secs:
        manifest.installer_bounds = Optional[InstallerBounds](InstallerBounds(UInt64(1), UInt64(1), remove_secs.value()))
    var target = entry("apt")
    target.manifest = Optional[Manifest](manifest^)
    return target^


def apt_entry_without_manifest() -> Target:
    """`apt_entry(None)` with no manifest."""
    var target = apt_entry(None)
    target.manifest = Optional[Manifest]()
    return target^


def order(root: String, service: String, version: String) raises -> UpdateOrder:
    """The update of `service` to `version` whose staged version directory is `packages/web/2.0.0` of the scratch directory
    `root`."""
    var dir = join(root, "packages/web/2.0.0")
    mkdir_p(dir)
    chmod(join(root, "packages"), 0o755)
    chmod(join(root, "packages/web"), 0o755)
    chmod(dir, 0o755)
    return UpdateOrder(
        service,
        version,
        Optional[String](),
        d(),
        Staged.seal(dir),
        Optional[Staged](),
        "bin/hook",
        List[String](),
        None,
        Bounds(1, 1, 1, 1, 1, 1, 1, 0, 1),
        Params(),
        None,
        None,
        True,
    )


def ended(error: SwitchError, code: Int, reason: String) raises:
    """`error` ended the step with the exit `code` and a report whose `reason` is `reason`; any other error is an error of the
    test."""
    if error.kind != SwitchError.ENDED:
        raise Error("not ended: " + String(error))
    if not error.exit.code or error.exit.code.value() != code:
        raise Error("not the exit " + String(code) + ": " + String(error))
    if not error.exit.last_line:
        raise Error("a step with no last line: " + String(error))
    var found = json_member(error.exit.last_line.value(), "reason")
    if found != '"' + reason + '"':
        raise Error("the reason " + found + ", not " + reason)


# ---- the repository installer on a rig ----------------------------------------------------------------------------------------


struct RepoHost[H: LauncherHook](Movable):
    """A repository installer on the scratch host of a rig, with its service manager and the log of it."""

    var rig: Rig[Self.H]
    """The rig: its scratch directory is the host's root, and `packages` exists."""
    var repository: Repository[TestPorts[Self.H]]
    """The repository installer of a daemon on the rig."""
    var units: FakeUnitControl
    """The service manager of the installer."""
    var log: Log
    """The writes and calls of the service manager, in order."""

    def __init__(out self, name: String, var hook: Self.H) raises:
        var rig = Rig[Self.H].new(name, hook^)
        mkdir(rig.packages_dir)
        chmod(rig.packages_dir, 0o755)
        var daemon = rig.daemon()
        self.repository = daemon.ctx.repository()
        self.units = rig.units.copy()
        self.log = rig.placed_log.log()
        self.rig = rig^

    def root(self) -> String:
        """The scratch directory, the host's root."""
        return self.rig.dir.path.copy()


def activate_error[
    P: DaemonPorts
](repository: Repository[P], order: UpdateOrder, entry: Target) raises -> SwitchError:
    """The error of `activate`; an activate that succeeds is an error of the test."""
    try:
        repository.activate(order, entry)
    except e:
        return e.copy()
    raise Error("a switch error from activate, got Ok")


def activate_version_error[
    P: DaemonPorts
](
    repository: Repository[P], service: ServiceName, version: Version, dir: String, entry: Target
) raises -> SwitchError:
    """The error of `activate_version`; one that succeeds is an error of the test."""
    try:
        repository.activate_version(service, version, dir, entry)
    except e:
        return e.copy()
    raise Error("a switch error from activate_version, got Ok")


def back_error[
    P: DaemonPorts
](repository: Repository[P], order: UpdateOrder, entry: Target, previous: Optional[BackTo]) raises -> SwitchError:
    """The error of `back`; a switch back that succeeds is an error of the test."""
    try:
        repository.back(order, entry, previous)
    except e:
        return e.copy()
    raise Error("a switch error from back, got Ok")


def remove_error[P: DaemonPorts](repository: Repository[P], service: ServiceName, entry: Target) raises -> Failure:
    """The failure of `remove`; a remove that succeeds is an error of the test."""
    try:
        repository.remove(service, entry)
    except e:
        return e.copy()
    raise Error("a failure from remove, got Ok")


def drift_error[P: DaemonPorts](repository: Repository[P], service: ServiceName, entry: Target) raises -> Failure:
    """The failure of `drift`; a drift read that succeeds is an error of the test."""
    try:
        _ = repository.drift(service, entry)
    except e:
        return e.copy()
    raise Error("a failure from drift, got Ok")
