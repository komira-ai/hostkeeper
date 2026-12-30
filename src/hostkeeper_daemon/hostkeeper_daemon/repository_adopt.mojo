# =============================================================================
# repository_adopt.mojo -- the adoption of a package the host's package manager already has when an `install` order names it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/repository/adopt.rs (docs/design/packages-lifecycle.md section 6.1, "A package that is
# already installed is adopted"), and of `Repository::adopt` of repository.rs, which `adopt_installed` and the daemon's own
# package (`own_package`) both use.
#
# A host whose package was installed by hand (`dpkg -i`, a package set up with the host) has the package installed and no record
# of it in `placed.json`, so the coordinator orders its first install. Hostkeeper did not install that package, so a failed
# install does not remove it: instead of a first install, whose rollback purges the package, the order is an update from the
# installed version.
#
#   * `adoptable`, in the order's checks and so writing nothing but staged version directories: the version the package manager
#     shows (the package installed whole), staged from the order's repository as a version of the service (`Adoption`), pinned
#     by the signed index that lists it, and its `target.json` the order's entry for that package version with no hook command
#     (the built-in steps). An order for the version that is installed adopts that version, and rolls back to it.
#   * `adopt_installed`, once the order is checked and before its step runs: the package held and recorded as installed by the
#     installer (`adopt`) and `current` made to name the adopted version, so the order's switch finds a release to replace and
#     puts it back when the update fails.
#
# A package `placed.json` already records for the service from a repository is hostkeeper's own, left by an earlier try of the
# install, and is not adopted; one it records with no repository is the adoption's own record, left by an adoption that stopped
# before `current` was made, and is adopted again.
#
# A version the repository does not list, or whose name is no version of the service, cannot be staged: the order ends `Failed`
# with the stage's reason and the package is left as it is.
#
# Deviations from the Rust:
#   * The methods of `Repository` are free functions over `RepositoryParts`; `repository.Repository` forwards to them.
#   * `adopt_installed` takes the `Native` (as `Repository.adopt_installed` in the API) and adopts over its backend.
#   * The Rust `adopt`'s `accept: &dyn Fn(&str) -> bool` is the trait `Accept` of `own_package_rules`; `adopt_installed` passes
#     `_ThisVersion`, the adoption's package version.
#   * `Order { version, package_version, pin: "", ..order }` is a copy of the order with the three fields set.
#   * The Rust `let Ok(order) = ... else { return Ok(None) }` is a `try`/`except` returning none.
#   * The one backend there is is `Apt`: `adopt` and `installed_unrecorded` call `Apt` where the Rust calls the `Backend` trait.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_install.apt import Apt
from hostkeeper_install.repository import Order
from hostkeeper_install.repository_backend import Backend, Installed
from hostkeeper_install.repository_launcher import LauncherTools
from hostkeeper_install.repository_lock import Held
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_record import PackageRecord
from hostkeeper_proto.release import Target
from hostkeeper_steps.artifact import Staged

from hostkeeper_daemon.own_package_rules import Accept
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_ports import DRIFT_QUERY_SECS
from hostkeeper_daemon.repository_records import placer_of, records_of
from hostkeeper_daemon.repository_stage import stage, stage_failed
from hostkeeper_daemon.repository_switch import installer_of, order_of
from hostkeeper_daemon.repository_verdict import Native


struct Adoption(Copyable, Movable):
    """The installed package an `install` order adopts, staged as a version of its service."""

    var package: String
    """The package."""
    var package_version: String
    """The version the package manager shows, as it spells it."""
    var version: Version
    """The version of the service the installed package is."""
    var staged: Staged
    """Its sealed version directory."""

    def __init__(out self, package: String, package_version: String, var version: Version, var staged: Staged):
        self.package = package.copy()
        self.package_version = package_version.copy()
        self.version = version^
        self.staged = staged^


struct _ThisVersion(Accept, Copyable, Movable):
    """The `|found| found == adoption.package_version` closure of `adopt_installed`."""

    var version: String

    def __init__(out self, version: String):
        self.version = version.copy()

    def accepts(self, found: String) -> Bool:
        return found == self.version


def installed_unrecorded[
    P: DaemonPorts
](parts: RepositoryParts[P], service: ServiceName, package: String) raises Failure -> Optional[Installed]:
    """What the package manager shows of `package`, installed whole, under the installer lock, when `placed.json` records no
    package for `service` from a repository; otherwise `None`. A record with no repository is the adoption's own (an adoption
    that stopped before `current` was made is done again)."""
    var held: Held
    try:
        held = parts.ports.lock.hold()
    except e:
        raise Failure(Reason.IO_ERROR, String(e))
    var tools = LauncherTools[P.Launcher].sharing(parts.launcher.copy(), service.as_str(), parts.tool_runs.copy())
    var found = Apt().installed(tools, package, DRIFT_QUERY_SECS)
    if found and not found.value().complete:
        found = None
    # Read only for a package that is installed, so a first install reads nothing more.
    var own = False
    if found:
        try:
            var recorded = records_of(parts).load(service)
            own = Bool(recorded) and recorded.value().repository.byte_length() > 0
        except e:
            raise Failure(Reason.IO_ERROR, String(e))
    if own:
        found = None
    _ = held^
    return found^


def adoptable[
    P: DaemonPorts
](
    parts: RepositoryParts[P],
    backend: Backend,
    service: ServiceName,
    version: Version,
    entry: Target,
    target: Staged,
) raises Reply -> Optional[Adoption]:
    """The package of `entry`, when the host's package manager shows it installed whole, staged as the version of `service` it
    is; `None` for a package that is not installed (a first install), for one `placed.json` records for the service from a
    repository, for an entry that is not a repository entry's, and for an order whose own checks fail (the stage reports them).
    `target` is the order's staged version directory: the version installed may be the order's."""
    var order: Order
    try:
        order = order_of(parts, service, version, entry)
    except:
        return None
    # A package `placed.json` records for the service from a repository is one hostkeeper installed, an earlier try of this
    # install whose rollback did not take it off: its own to remove.
    var found: Optional[Installed]
    try:
        found = installed_unrecorded(parts, service, order.package)
    except failure:
        raise stage_failed(parts, service, failure)
    if not found:
        return None
    var installed = found.take()
    if installed.version == order.package_version:
        return Optional[Adoption](Adoption(order.package, installed.version, version.copy(), target.copy()))
    var adopted: Version
    try:
        adopted = Version.parse(installed.version)
    except e:
        raise stage_failed(
            parts,
            service,
            Failure(
                Reason.MANIFEST_INVALID,
                "the installed " + order.package + " " + installed.version + " is no version of a service: " + String(e),
            ),
        )
    var sealed_for = entry.copy()
    sealed_for.package_version = Optional[String](installed.version.copy())
    # An apt entry's manifest always names a hook (the order's checks refuse one without); the adopted version runs the
    # built-in steps, so its command is empty.
    if sealed_for.manifest and sealed_for.manifest.value().hook:
        sealed_for.manifest.value().hook.value().command.clear()
    # The installed version of the order's own package, asked of the index for its digest: the order's pin names another version
    # and is not read.
    var pinning = order.copy()
    pinning.version = adopted.copy()
    pinning.package_version = installed.version.copy()
    pinning.pin = String()
    var installer = installer_of(parts, service)
    try:
        sealed_for.digest = installer.pin_of(pinning)
    except failure:
        raise stage_failed(parts, service, failure)
    var staged = stage(parts, Native.repository(backend), service, adopted, sealed_for)
    return Optional[Adoption](Adoption(order.package, installed.version, adopted^, staged^))


def adopt[
    P: DaemonPorts, A: Accept
](
    parts: RepositoryParts[P], backend: Backend, service: ServiceName, package: String, accept: A
) raises Failure -> Optional[String]:
    """The adoption of a package the host's setup installed with no record (docs/design/packages-native.md, section 10.4, "The
    bootstrap install is adopted"): under the installer lock, the version of `package` the package manager shows; when it is
    installed whole and `accept` takes its version, the package is held, then recorded as installed by `backend` for `service`,
    from no repository of the host (an empty `repository`), with no link. The version adopted; `None`, and nothing done, when
    the package is not installed, not whole, or at a version `accept` refuses."""
    var held: Held
    try:
        held = parts.ports.lock.hold()
    except e:
        raise Failure(Reason.IO_ERROR, "the installer lock: " + String(e))
    var tools = LauncherTools[P.Launcher].sharing(parts.launcher.copy(), service.as_str(), parts.tool_runs.copy())
    var apt = Apt()
    var found = apt.installed(tools, package, DRIFT_QUERY_SECS)
    if not found or not found.value().complete or not accept.accepts(found.value().version):
        return None
    var installed = found.take()
    apt.hold(tools, package, True, DRIFT_QUERY_SECS)
    var record = PackageRecord(
        backend.installer().as_str(), package, installed.version, String(), List[String](), False
    )
    try:
        records_of(parts).save(service, record)
    except e:
        raise Failure(Reason.IO_ERROR, String(e))
    _ = held^
    return Optional[String](installed.version.copy())


def adopt_installed[
    P: DaemonPorts
](parts: RepositoryParts[P], native: Native, service: ServiceName, adoption: Adoption) raises Reply:
    """The adoption of `adoption`: its package held and recorded as installed by the installer for `service`, then `current`
    made to name its version."""
    var adopted: Optional[String]
    try:
        adopted = adopt(parts, native.backend, service, adoption.package, _ThisVersion(adoption.package_version))
    except failure:
        raise stage_failed(parts, service, failure)
    if not adopted:
        raise stage_failed(
            parts,
            service,
            Failure(
                Reason.DPKG_ERROR,
                adoption.package + " was no longer installed at " + adoption.package_version + " when it was adopted",
            ),
        )
    try:
        _ = placer_of(parts).switch_current(service, adoption.version)
    except e:
        raise Reply.refused(Refusal.LINK_FAILED, String(e))
