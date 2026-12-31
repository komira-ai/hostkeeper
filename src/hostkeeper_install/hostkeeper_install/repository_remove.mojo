# =============================================================================
# repository_remove.mojo -- `remove` and the observer's drift check of the repository installer (packages-repositories.md
# section 4.4): the package is released and purged whatever version is installed, and a version hostkeeper did not set is
# reported, never refused. The release and the purge wait for the package manager's lock (`repository_wait`).
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/remove.rs.
#
# Deviations from the Rust: the steps are free functions of `Ports` (`repository_wait`).
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_install.apt import Apt
from hostkeeper_install.repository import Drift, Removed, io_failure
from hostkeeper_install.repository_activate import drift_of, links_of, load_record, record_failure, reload
from hostkeeper_install.repository_backend import Installed
from hostkeeper_install.repository_enable import remove_link
from hostkeeper_install.repository_lock import Held
from hostkeeper_install.repository_mirror import Mirror
from hostkeeper_install.repository_outcome import Failure
from hostkeeper_install.repository_policy import Guard
from hostkeeper_install.repository_record import PackageRecord, Records
from hostkeeper_install.repository_tools import Pause, Tools
from hostkeeper_install.repository_wait import Once, Ports, hold_waiting, waiting


def _found(installed: Optional[Installed]) -> Optional[String]:
    """The version the database shows, if the package is installed."""
    if installed:
        return Optional[String](installed.value().version.copy())
    return None


def remove[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], service: ServiceName, remove_secs: UInt64) raises Failure -> Removed:
    """Takes `service`'s package off the host, as its record names it, each tool run within `remove_secs` and each wait for
    the lock within `lock_wait_secs`. Nothing to do without a record: nothing was installed."""
    var apt = Apt()
    var held: Held
    try:
        held = ports.lock.hold()
    except e:
        raise io_failure("the installer lock", e)
    var loaded = load_record(ports, service)
    if not loaded:
        return Removed(None)
    var record = loaded.take()
    var package = record.package.copy()
    var installed = apt.installed(ports.tools, package, remove_secs)
    var drift = drift_of(Optional[PackageRecord](record.copy()), _found(installed))
    var is_installed = Bool(installed)
    if is_installed:
        hold_waiting(ports, package, False, remove_secs)
    _purge_or_hold(ports, package, remove_secs, is_installed)
    for link in links_of(Optional[PackageRecord](record.copy())):
        try:
            remove_link(ports.dirs.root, link)
        except e:
            raise io_failure("the units' enablement links", e)
    reload(ports, remove_secs)
    try:
        ports.records.clear(service)
    except e:
        raise record_failure(e)
    _ = held^
    return Removed(drift^)


def _purge_or_hold[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], package: String, remove_secs: UInt64, held: Bool) raises Failure:
    """Purges `package`, tried again while the lock is held. A purge that fails leaves the package installed, so a package
    that was held is held again, in one try (a lock still held is not waited for a second time): nothing but hostkeeper may
    move it while its removal waits."""
    var apt = Apt()
    var failure = Optional[Failure]()
    try:
        _purge(ports, package, remove_secs)
        return
    except f:
        failure = Optional[Failure](f^)
    # A database that cannot be read may still hold the package: held again all the same.
    var still = True
    try:
        still = Bool(apt.installed(ports.tools, package, remove_secs))
    except:
        still = True
    if held and still:
        apt.hold(ports.tools, package, True, remove_secs)
    raise failure.take()


def _purge[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], package: String, remove_secs: UInt64) raises Failure:
    """The purge and its tries (dpkg has no lock timeout of its own)."""
    # Held across every try, the pauses between them included.
    var policy: Guard
    try:
        policy = Guard.hold(ports.dirs.root)
    except e:
        raise io_failure("the policy-rc.d file", e)
    waiting(ports, Once(Once.PURGE, package, False, remove_secs))
    _ = policy^


def drift[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], service: ServiceName, package: String, bound: UInt64) raises Failure -> Optional[Drift]:
    """The drift of `service`, whose manifest names `package`, at this heartbeat: what the database shows against what the
    record names. `None` while an install is pending."""
    var record = load_record(ports, service)
    var named = package.copy()
    if record:
        named = record.value().package.copy()
    var installed = Apt().installed(ports.tools, named, bound)
    return drift_of(record, _found(installed))
