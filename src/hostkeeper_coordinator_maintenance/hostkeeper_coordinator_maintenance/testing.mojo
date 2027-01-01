# =============================================================================
# testing.mojo -- what the tests of the maintenance package share.
# =============================================================================
#
# The builders of the helpers of crates/hostkeeper-coordinator/src/maintenance_runs_tests.rs (`host`, `run`, `numbered`),
# maintenance_effective_tests.rs (`group_with`, over the group `web()` of host_groups' tests), maintenance_tests.rs (`report`) and
# maintenance_mac_tests.rs (`item`, `minor`, `major`) and maintenance_calls_tests.rs (`clean_mac`), written for the Mojo
# messages, which take every field positionally and have no default (hostkeeper_proto README). A public module, since a test
# cannot import a sibling test file.
# =============================================================================

from hostkeeper_proto.agent_maintenance import (
    DueItem,
    FileVaultState,
    MacUpdateFacts,
    MaintenanceHost,
    MaintenanceKind,
    MaintenanceReport,
    UpdateAccountState,
)

from hostkeeper_coordinator_store.host_groups import GroupDesired, HostGroup
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy
from hostkeeper_coordinator_store.policy_maintenance import Maintenance

from hostkeeper_daemon_maintenance.collect_proto import new_due, new_host, new_mac, new_report

comptime NOW: UInt64 = 1_900_000_000
"""The time of the tests of the runs."""


def host(id: String, group: String, step: Step, since: UInt64) -> RunHost:
    """A host's turn at `step` since `since`, of the group `group`, with every other field at its default (`host` of the Rust
    tests)."""
    var out = RunHost(id.copy(), step, since)
    out.host_group = group.copy()
    return out^


def same_host(a: RunHost, b: RunHost) -> Bool:
    """Whether two turns are equal field for field (the Rust `assert_eq!` of two `RunHost`s)."""
    return a == b


def run(id: String) -> Run:
    """A run with no host, scheduled at 500 by `who` for `why` (`run` of the Rust tests, with no hosts)."""
    return Run(id.copy(), "why", "who", 500)


def add(mut run: Run, id: String, group: String, step: Step, since: UInt64):
    """Adds to `run` the host `id` of `group` at `step` since `since`."""
    run.hosts.append(host(id, group, step, since))


def numbered(n: Int, ended: Bool) -> Run:
    """A run `run-<n>` with a waiting host, or, when `ended`, cancelled (`numbered` of the Rust tests)."""
    var out = run("run-" + String(n))
    add(out, "host-a", "web", Step.WAITING, 0)
    if ended:
        out.cancelled_unix = Optional[UInt64](UInt64(10))
    return out^


def web_group() -> HostGroup:
    """A group of the packages `tierstore` and `hostkeeper` at generation 3, with the default policy (`web()` of the Rust tests)."""
    var packages: List[String] = ["tierstore", "hostkeeper"]
    return HostGroup(packages^, Policy(), 3, "alice", 1_800_000_000, OrderedMap[GroupDesired]())


def group_with(var table: Maintenance) -> HostGroup:
    """`web_group` whose maintenance table is `table`."""
    var group = web_group()
    group.policy.maintenance = table^
    return group^


def item(kind: Int, from_: String, to: String) -> DueItem:
    """A due item of `kind` (a `MaintenanceKind` value) from the version `from_` to `to`, labelled `pkg`."""
    return new_due(MaintenanceKind(kind), from_, to, False, "pkg", False)


def minor_macos() -> DueItem:
    """A minor update of macOS due: 26.1 to 26.2."""
    return item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "26.1", "26.2")


def major_macos() -> DueItem:
    """A major upgrade of macOS due: 26.1 to 27.0."""
    return item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "26.1", "27.0")


def report(due: Int, looked: UInt64) -> MaintenanceReport:
    """A report of an Ubuntu host with `due` security updates due, last looked at `looked` (`report` of maintenance_tests.rs)."""
    var out = new_report()
    out.host = Optional[MaintenanceHost](new_host("ubuntu", "24.04"))
    for n in range(due):
        out.due.append(
            new_due(
                MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX), "1.0", "1.1", False, "package-" + String(n), True
            )
        )
    out.looked_unix = looked
    return out^


def clean_mac() -> MacUpdateFacts:
    """The Mac facts of a Mac that may be ordered `macos`: no device-management conflict, an update account that is present, an
    administrator and holds a Secure Token, and FileVault off (`clean_mac` of the Rust tests)."""
    var mac = new_mac()
    mac.filevault = FileVaultState(FileVaultState.FILE_VAULT_STATE_OFF)
    mac.update_account = Optional[UpdateAccountState](UpdateAccountState(True, True, True, True))
    return mac^


def mac_report(var mac: Optional[MacUpdateFacts]) -> MaintenanceReport:
    """A report that carries the Mac facts `mac` and nothing due."""
    var out = new_report()
    out.mac = mac^
    return out^
