# =============================================================================
# repository_activate.mojo -- `activate` of the repository installer (packages-repositories.md sections 4.3 and 4.4): the
# install of a staged version from its own copy of the index and the package, with no fetch. An update, a rollback (the kept
# previous version's directory) and a repair of drift are all this one step.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/activate.rs, and of the drift rule `drift_of` that `remove` and the
# observer's check (`repository_remove`) share.
#
# Deviations from the Rust: the steps are free functions of `Ports` (`repository_wait`); the set of links is a `List[String]`
# sorted by bytes, each once.
# =============================================================================

from hostkeeper_config.names import ServiceName

from hostkeeper_install._path import insert_sorted
from hostkeeper_install._sys import join
from hostkeeper_install.apt import Apt
from hostkeeper_install.repository import Activated, Drift, Order, fresh_work, io_failure
from hostkeeper_install.repository_enable import apply, missing, wanted as wanted_links
from hostkeeper_install.repository_lock import Held
from hostkeeper_install.repository_mirror import Mirror
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_policy import Guard
from hostkeeper_install.repository_record import PackageRecord, RecordError, Records
from hostkeeper_install.repository_stage import TREE
from hostkeeper_install.repository_tools import Pause, Run, Tool, ToolOutput, Tools
from hostkeeper_install.repository_wait import Ports, hold_waiting


def record_failure(error: RecordError) -> Failure:
    """A failure of the record's port."""
    return Failure(Reason.IO_ERROR, String(error))


def load_record[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], service: ServiceName) raises Failure -> Optional[PackageRecord]:
    """The record of `service`, a failure of the port being the host's."""
    try:
        return ports.records.load(service)
    except e:
        raise record_failure(e)


def save_record[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], service: ServiceName, record: PackageRecord) raises Failure:
    """Writes the record of `service`."""
    try:
        ports.records.save(service, record)
    except e:
        raise record_failure(e)


def drift_of(record: Optional[PackageRecord], found: Optional[String]) -> Optional[Drift]:
    """The drift between what the record names and what the database shows, if any (section 4.4). A pending record names a
    version being installed, which is not drift: the install it belongs to is being run again."""
    if record and record.value().pending:
        return None
    var recorded = Optional[String]()
    if record:
        recorded = Optional[String](record.value().version.copy())
    var same = Bool(recorded) == Bool(found)
    if same and recorded:
        same = recorded.value() == found.value()
    if same:
        return None
    return Optional[Drift](Drift(found.copy(), recorded^))


def links_of(record: Optional[PackageRecord]) -> List[String]:
    """The links of `record`, none without one."""
    if record:
        return record.value().links.copy()
    return List[String]()


def reload[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], bound: UInt64) raises Failure:
    """Reloads the service manager after the units or their links changed."""
    var args: List[String] = ["daemon-reload"]
    var output: ToolOutput
    try:
        output = ports.tools.run(Run.offline(Tool.SYSTEMCTL, args^, bound))
    except e:
        raise Failure(Reason.IO_ERROR, "systemctl daemon-reload: " + String(e))
    if not output.succeeded():
        raise Failure(Reason.IO_ERROR, "systemctl daemon-reload failed: " + output.last_line())


def activate[
    T: Tools, R: Records, P: Pause, M: Mirror
](ports: Ports[T, R, P, M], order: Order, dir: String) raises Failure -> Activated:
    """Makes the version of `order`, staged in `dir`, the installed one. Idempotent: run again after a crash, it finds the
    version installed and does the hold and the enablement again."""
    var apt = Apt()
    var bound = order.bounds.activate
    var package = order.package.copy()
    var version = order.package_version.copy()
    var held: Held
    try:
        held = ports.lock.hold()
    except e:
        raise io_failure("the installer lock", e)
    var record = load_record(ports, order.service)
    var installed = apt.installed(ports.tools, package, bound)
    var seen = Optional[String]()
    if installed:
        seen = Optional[String](installed.value().version.copy())
    var drift = drift_of(record, seen)
    var work = fresh_work(ports.dirs, order.service)
    try:
        apt.restore(join(dir, apt.meta_dir()), work)
    except e:
        raise io_failure("the version's copy of the index", e)
    var wanted: Dict[String, String]
    try:
        wanted = wanted_links(join(dir, TREE), order.run)
    except e:
        raise io_failure("the units' unit files", e)
    # The pending record claims the links this run is about to write, so a run found pending after a crash owns the links
    # the crashed run wrote; a link already there is not claimed.
    var links = links_of(record)
    for link in missing(ports.dirs.root, wanted):
        insert_sorted(links, link)
    var next = PackageRecord(apt.installer().as_str(), package, version, order.repository, links, True)
    save_record(ports, order.service, next)
    # The policy file is in place for the install alone, and out again before the lock is let go.
    var policy: Guard
    try:
        policy = Guard.hold(ports.dirs.root)
    except e:
        raise io_failure("the policy-rc.d file", e)
    apt.install(ports.tools, work, package, version, bound, ports.lock_wait_secs)
    _ = policy^
    var after = apt.installed(ports.tools, package, bound)
    var shown = String("no version")
    var good = False
    if after:
        good = after.value().complete and after.value().version == version
        var state = String("not fully installed")
        if after.value().complete:
            state = "installed"
        shown = after.value().version + " (" + state + ")"
    if not good:
        raise Failure(
            Reason.DPKG_ERROR,
            "after the install the database shows " + package + " at " + shown + ", not " + version,
        )
    hold_waiting(ports, package, True, bound)
    try:
        next.links = apply(ports.dirs.root, wanted, next.links)
    except e:
        raise io_failure("the units' enablement links", e)
    reload(ports, bound)
    next.pending = False
    save_record(ports, order.service, next)
    _ = held^
    return Activated(drift^)
