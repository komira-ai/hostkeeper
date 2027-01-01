# =============================================================================
# test_maintenance_mac.mojo -- what a Mac must report before it is ordered `macos`, and which due items count (maintenance_mac.mojo).
# =============================================================================
#
# The pure part of crates/hostkeeper-coordinator/src/maintenance_mac_tests.rs: the Rust tests drive each rule through the
# coordinator (`Maintenance.Schedule`, `Maintenance.Get`, the heartbeat that starts the turn, `Hosts.Get`, `Alerts.List`), so
# here each test asserts the rule itself, on the report, with the cases the Rust test lists:
#   a_mac_with_an_mdm_conflict_is_not_ordered_macos, a_mac_without_a_ready_update_account_is_not_ordered_macos,
#   a_mac_with_filevault_not_off_is_not_ordered_macos (the skip each case is left out with),
#   a_mac_with_a_clean_report_is_ordered_macos (a clean report has no skip), a_major_upgrade_is_not_ordered_unless_the_group_allows_it
#   (`counts_as_due`, with its three minor cases) and the `Hosts.Get` half of
#   a_major_upgrade_is_shown_and_noticed_only_where_the_group_allows_it (`show_counted_due`).
# Not ported here, because each needs `Maintenance.Schedule` or the heartbeat's turn (the maintenance package's maintenance_schedule.mojo
# and service_maintain.mojo; ported in test_maintenance_mac_calls.mojo and test_service_maintain_mac.mojo) or the alert text (the alerts
# package): the Schedule and heartbeat halves of the four tests above,
# a_mac_with_an_mdm_conflict_is_ordered_an_xcode_only_run, a_mac_left_out_of_macos_still_goes_for_xcode_in_the_same_run,
# a_skip_that_cannot_be_stored_or_comes_after_a_cancel_changes_nothing,
# a_skip_changes_only_the_macs_waiting_turn_of_macos_in_its_run,
# a_deferred_mac_offered_again_without_its_account_is_sent_its_other_kinds, and the `Alerts.List` half of
# a_major_upgrade_is_shown_and_noticed_only_where_the_group_allows_it (the alerts package's test_alerts_mac_major.mojo).
# Differences: `show_counted_due` is given the group's `macos_major` by group name (the Rust reads the group's policy from the
# coordinator); a group it does not name is a group with the default table.
# New: a_report_of_no_mac_facts_and_a_mac_kept_none_are_both_left_out_for_the_update_account, the_rules_are_checked_in_their_order.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto

from hostkeeper_proto.agent_maintenance import (
    FileVaultState,
    MacUpdateFacts,
    MaintenanceKind,
    MaintenanceReport,
    UpdateAccountState,
)
from hostkeeper_proto.operator import Host

from hostkeeper_decide.ordered import SMap

from hostkeeper_coordinator_store.maintenance_runs import Skip

from hostkeeper_coordinator_maintenance.maintenance import Kept
from hostkeeper_coordinator_maintenance.maintenance_mac import counts_as_due, macos_skip, show_counted_due
from hostkeeper_coordinator_maintenance.testing import clean_mac, item, mac_report, minor_macos, major_macos


def _skip_of(mac: Optional[MacUpdateFacts]) -> String:
    """The token of the skip of a Mac reporting `mac` with a minor update due, or `none`."""
    var skip = macos_skip(Optional[Kept](Kept(mac_report(mac.copy()))))
    if skip:
        return skip.value().as_str()
    return String("none")


def _conflicts(*keys: String) -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    for i in range(len(keys)):
        mac.mdm_conflicts.append(keys[i])
    return Optional[MacUpdateFacts](mac^)


def _account(present: Bool, admin: Bool, secure_token: Bool) -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    mac.update_account = Optional[UpdateAccountState](UpdateAccountState(present, admin, secure_token, True))
    return Optional[MacUpdateFacts](mac^)


def _filevault(state: Int, authrestart: Bool) -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    mac.filevault = FileVaultState(state)
    mac.authrestart_supported = authrestart
    return Optional[MacUpdateFacts](mac^)


# Proves: a Mac that reports any device-management conflict (a settings key, a declaration's type, `xcode-app-store`), also with
# no update account and FileVault on, is left out of a `macos` run with exactly `mdm_conflict`. Catches: a check of one known
# key only, or a Mac whose other faults are named first, so the form would hide the conflict the operator must fix in device
# management.
def test_a_mac_with_an_mdm_conflict_is_not_ordered_macos() raises:
    assert_equal(_skip_of(_conflicts("Deferrals")), "mdm_conflict")
    assert_equal(
        _skip_of(_conflicts("com.apple.configuration.softwareupdate.enforcement.specific")), "mdm_conflict"
    )
    assert_equal(_skip_of(_conflicts("xcode-app-store", "forceDelayedSoftwareUpdates")), "mdm_conflict")
    var first = clean_mac()
    first.mdm_conflicts.append("Beta")
    first.update_account = Optional[UpdateAccountState]()
    first.filevault = FileVaultState(FileVaultState.FILE_VAULT_STATE_ON)
    assert_equal(_skip_of(Optional[MacUpdateFacts](first^)), "mdm_conflict")


# Proves: a Mac whose update account is not reported, absent, not an administrator, or without a Secure Token, or whose report
# carries no Mac facts at all, also with FileVault on, is left out of a `macos` run with exactly `no_update_account`. Catches: an
# order the daemon could not install (no volume owner's authorisation), or a check of the account's presence alone.
def test_a_mac_without_a_ready_update_account_is_not_ordered_macos() raises:
    var none = clean_mac()
    none.update_account = Optional[UpdateAccountState]()
    assert_equal(_skip_of(Optional[MacUpdateFacts](none^)), "no_update_account")
    assert_equal(_skip_of(_account(False, True, True)), "no_update_account")
    assert_equal(_skip_of(_account(True, False, True)), "no_update_account")
    assert_equal(_skip_of(_account(True, True, False)), "no_update_account")
    assert_equal(_skip_of(Optional[MacUpdateFacts]()), "no_update_account")
    var first = clean_mac()
    first.update_account = Optional[UpdateAccountState]()
    first.filevault = FileVaultState(FileVaultState.FILE_VAULT_STATE_ON)
    assert_equal(_skip_of(Optional[MacUpdateFacts](first^)), "no_update_account")


# Proves: a Mac whose FileVault is on (with or without `supportsauthrestart`), being turned on or off, or not read, is left out
# of a `macos` run with exactly `filevault_not_ready`: the report does not show the update account a FileVault user. Catches: an
# order whose restart would stop at FileVault's pre-boot login, leaving the Mac out of service until someone types a password at
# it.
def test_a_mac_with_filevault_not_off_is_not_ordered_macos() raises:
    assert_equal(_skip_of(_filevault(FileVaultState.FILE_VAULT_STATE_ON, False)), "filevault_not_ready")
    assert_equal(_skip_of(_filevault(FileVaultState.FILE_VAULT_STATE_ON, True)), "filevault_not_ready")
    assert_equal(_skip_of(_filevault(FileVaultState.FILE_VAULT_STATE_ENCRYPTING, True)), "filevault_not_ready")
    assert_equal(_skip_of(_filevault(FileVaultState.FILE_VAULT_STATE_DECRYPTING, True)), "filevault_not_ready")
    assert_equal(_skip_of(_filevault(FileVaultState.FILE_VAULT_STATE_UNSPECIFIED, True)), "filevault_not_ready")


# Proves: a Mac whose report is clean (no conflict, an update account present, an administrator and holding a Secure Token,
# FileVault off) has no skip, and nor has one whose account is not hidden. Catches: a rule that leaves out every Mac, or reads
# the account's `hidden` as required.
def test_a_mac_with_a_clean_report_is_ordered_macos() raises:
    assert_equal(_skip_of(Optional[MacUpdateFacts](clean_mac())), "none")
    var shown = clean_mac()
    shown.update_account = Optional[UpdateAccountState](UpdateAccountState(True, True, True, False))
    assert_equal(_skip_of(Optional[MacUpdateFacts](shown^)), "none")


# Proves: a coordinator that keeps no report of the Mac, and a report that carries no Mac facts, are both left out for the
# update account: nothing shows the account. Catches: a Mac ordered `macos` before its daemon said anything of it.
def test_a_report_of_no_mac_facts_and_a_mac_kept_none_are_both_left_out_for_the_update_account() raises:
    var kept_none = macos_skip(Optional[Kept]())
    assert_true(kept_none)
    assert_true(kept_none.value() == Skip.NO_UPDATE_ACCOUNT)
    assert_equal(_skip_of(Optional[MacUpdateFacts]()), "no_update_account")


# Proves: the rules are read in this order: the conflict, then the update account, then FileVault, whichever of them the Mac
# also breaks; the skip is the first it fails. Catches: a later rule hiding an earlier one from the operator.
def test_the_rules_are_checked_in_their_order() raises:
    var all_three = clean_mac()
    all_three.mdm_conflicts.append("Beta")
    all_three.update_account = Optional[UpdateAccountState](UpdateAccountState(False, False, False, False))
    all_three.filevault = FileVaultState(FileVaultState.FILE_VAULT_STATE_ON)
    assert_equal(_skip_of(Optional[MacUpdateFacts](all_three.copy())), "mdm_conflict")
    all_three.mdm_conflicts = List[String]()
    assert_equal(_skip_of(Optional[MacUpdateFacts](all_three.copy())), "no_update_account")
    all_three.update_account = clean_mac().update_account.copy()
    assert_equal(_skip_of(Optional[MacUpdateFacts](all_three^)), "filevault_not_ready")


# Proves: a major upgrade of macOS (26.1 to 27.0) counts as due only where the group allows one; a minor update beside it, an
# item that names no version the Mac has, or the same major version with no minor one (`27` to `27.1`) count as due without the
# group's leave; and an item of another kind counts as due whatever its versions say. Catches: a major upgrade counted as due,
# or ordered with `macos_major`, in a group that has not allowed one, or a minor one refused for having a dot.
def test_a_major_upgrade_is_not_ordered_unless_the_group_allows_it() raises:
    assert_false(counts_as_due(major_macos(), False))
    assert_true(counts_as_due(major_macos(), True))
    assert_true(counts_as_due(minor_macos(), False))
    assert_true(counts_as_due(minor_macos(), True))
    var no_from = item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "", "27.0")
    assert_true(counts_as_due(no_from, False))
    var same = item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "27", "27.1")
    assert_true(counts_as_due(same, False))
    var bare = item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "26", "27")
    assert_false(counts_as_due(bare, False))
    var xcode = item(MaintenanceKind.MAINTENANCE_KIND_XCODE, "26.1", "27.0")
    assert_true(counts_as_due(xcode, False))
    var linux = item(MaintenanceKind.MAINTENANCE_KIND_LINUX, "1.0", "2.0")
    assert_true(counts_as_due(linux, False))


def _due_of(host: Host) -> String:
    """The due items of the report `host` shows, as `from>to`, separated by a space."""
    var out = String()
    var items = host.maintenance.value().due.copy()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += items[i].from_ + ">" + items[i].to
    return out^


def _host_of(group: String, majors: Bool) raises -> Host:
    """A host of `group` whose report lists a minor and a major macOS update when `majors`, and the minor one alone else."""
    var out = decode_proto[Host](List[UInt8]())
    out.host_group = group.copy()
    var rep = mac_report(Optional[MacUpdateFacts](clean_mac()))
    rep.due.append(minor_macos())
    if majors:
        rep.due.append(major_macos())
    out.maintenance = Optional[MaintenanceReport](rep^)
    return out^


# Proves: the major upgrade a Mac's daemon reports (it reports the newest one it is offered, whatever its group allows) is
# shown only where the group's `macos_major` allows it: in a group whose `macos_major` is false the report is shown without it
# (a minor update beside it is kept), with none listed it is shown with nothing due, in a group that allows one both are shown,
# and a host of a group the list does not name is a host of a group with the default table. Catches: a major upgrade shown due in
# a group that has not allowed one, so its operators are offered an Update that `Schedule` refuses `nothing_due`, and a host
# with no report given one.
def test_a_major_upgrade_is_shown_only_where_the_group_allows_it() raises:
    var majors = SMap[Bool]()
    majors.put("alpha", True)
    majors.put("beta", False)
    var hosts = List[Host]()
    hosts.append(_host_of("alpha", True))
    hosts.append(_host_of("beta", True))
    hosts.append(_host_of("gamma", True))
    var alone = decode_proto[Host](List[UInt8]())
    alone.host_group = "beta"
    var rep = mac_report(Optional[MacUpdateFacts]())
    rep.due.append(major_macos())
    alone.maintenance = Optional[MaintenanceReport](rep^)
    hosts.append(alone^)
    var no_report = decode_proto[Host](List[UInt8]())
    no_report.host_group = "alpha"
    hosts.append(no_report^)
    show_counted_due(hosts, majors)
    assert_equal(_due_of(hosts[0]), "26.1>26.2 26.1>27.0", "a group that allows one shows both")
    assert_equal(_due_of(hosts[1]), "26.1>26.2")
    assert_equal(_due_of(hosts[2]), "26.1>26.2", "a group the list does not name")
    assert_equal(_due_of(hosts[3]), "", "a major upgrade alone is shown as nothing due")
    assert_true(hosts[3].maintenance)
    assert_false(Bool(hosts[4].maintenance))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
