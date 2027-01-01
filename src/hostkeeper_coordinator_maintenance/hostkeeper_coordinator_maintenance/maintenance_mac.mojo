# =============================================================================
# maintenance_mac.mojo -- what a Mac must report before it is ordered `macos`, and which due items count.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/maintenance_mac.rs (docs/design/maintenance-updates.md, sections 3, 5.1, 5.5 and 5.8),
# read from the report its daemon sent in its last heartbeat (`Kept`). `Maintenance.Schedule` reads it when it takes a host in a
# run, and the heartbeat decision again when the host would be started, so a report that changed while the host waited is the one
# that counts.
#
# `macos_skip` says why a host may not be ordered `macos`, the first of, in this order: the report carries no Mac facts at all, so
# nothing shows the update account (`no_update_account`); 1. the Mac reports a device-management setting that must not be set on it,
# any one of `MacUpdateFacts.mdm_conflicts` (`mdm_conflict`); 2. its update account is absent, not an administrator, or holds no
# Secure Token (`no_update_account`); 3. FileVault is not reported off (`filevault_not_ready`): the design lets a Mac with FileVault
# on be ordered once its update account is a FileVault user and `fdesetup supportsauthrestart` says yes; the report says the second
# (`authrestart_supported`) but not the first, so no Mac with FileVault on, being turned on or off, or not read, is ordered `macos`
# until the report carries it. The skip is for `macos` alone: a host's other kinds of the same run (an `xcode` install on that Mac)
# still go.
#
# `counts_as_due` is the group's `macos_major`: a due item that is a major upgrade of macOS (its `from` and `to` differ in their
# first component, `26.1` to `27.0`) counts as due only when the group allows one. A Mac's daemon reports the newest major upgrade
# it is offered whatever its group allows, so the coordinator alone decides: `Maintenance.Schedule` takes a host's kinds due by it,
# the alert `updates_due` counts a host by it, and `Hosts.List` and `Hosts.Get` show only the items that count
# (`show_counted_due`). The `maintain` order carries the same setting (`Maintain.macos_major`).
#
# Differences from the Rust: `macos_skip` takes the kept report of the host (`Kept`), where the Rust takes the report; `show_counted_due`
# is given each group's `macos_major` by the group's name where the Rust asks the coordinator for the group's policy; a group it does
# not name, and a host in no group, read the default table, whose `macos_major` is false.
# Not here (step H11's): the calls `Hosts.List` and `Hosts.Get`, which call `show_counted_due` on the hosts they make.
# =============================================================================

from hostkeeper_proto.agent_maintenance import DueItem, FileVaultState, MaintenanceKind, MaintenanceReport
from hostkeeper_proto.operator import Host

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.maintenance_runs import Skip

from hostkeeper_coordinator_maintenance.maintenance import Kept


def macos_skip(kept: Optional[Kept]) -> Optional[Skip]:
    """Why the host whose kept report is `kept` (none: the coordinator keeps none) may not be ordered `macos`, the first rule of the
    module's it fails; none when it may."""
    if not kept or not kept.value().report.mac:
        return Optional[Skip](Skip.NO_UPDATE_ACCOUNT)
    var mac = kept.value().report.mac.value().copy()
    if len(mac.mdm_conflicts) > 0:
        return Optional[Skip](Skip.MDM_CONFLICT)
    var ready = False
    if mac.update_account:
        var account = mac.update_account.value().copy()
        ready = account.present and account.admin and account.secure_token
    if not ready:
        return Optional[Skip](Skip.NO_UPDATE_ACCOUNT)
    if mac.filevault != FileVaultState(FileVaultState.FILE_VAULT_STATE_OFF):
        return Optional[Skip](Skip.FILEVAULT_NOT_READY)
    return Optional[Skip]()


def _major(version: String) -> String:
    """The first component of the version `version` (`27` of `27.0.1`)."""
    var dot = version.find(".").or_else(-1)
    if dot < 0:
        return version.copy()
    return String(version[byte=0:dot])


def _is_major(item: DueItem) -> Bool:
    """Whether `item` moves macOS to another major version: it names the version the Mac has and the first component of that
    differs from the first of the version it would have."""
    return item.from_.byte_length() > 0 and _major(item.from_) != _major(item.to)


def counts_as_due(item: DueItem, macos_major: Bool) -> Bool:
    """Whether the due item `item` counts as due in a group whose `macos_major` is `macos_major`: every item but a major upgrade
    of macOS, which counts only when the group allows one."""
    return (
        macos_major
        or item.kind != MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS)
        or not _is_major(item)
    )


def show_counted_due_in(mut host: Host, macos_major: Bool):
    """Takes out of the report `host` shows every due item that does not count as due in its group (`counts_as_due`), whose
    `macos_major` is `macos_major`; a host with no report is left as it is."""
    if not host.maintenance:
        return
    var report = host.maintenance.take()
    var counted = List[DueItem]()
    for i in range(len(report.due)):
        if counts_as_due(report.due[i], macos_major):
            counted.append(report.due[i].copy())
    report.due = counted^
    host.maintenance = Optional[MaintenanceReport](report^)


def show_counted_due(mut hosts: List[Host], macos_major_of: SMap[Bool]):
    """Takes out of the report each of `hosts` shows (as `Hosts.List` and `Hosts.Get` made them, their `host_group` named) every
    due item that does not count as due in that group (`counts_as_due`): a major upgrade of macOS, unless the group's `macos_major`
    is true, as `macos_major_of` says by the group's name; a group it does not name reads false."""
    for i in range(len(hosts)):
        var allowed = macos_major_of.get(hosts[i].host_group).or_else(False)
        show_counted_due_in(hosts[i], allowed)
