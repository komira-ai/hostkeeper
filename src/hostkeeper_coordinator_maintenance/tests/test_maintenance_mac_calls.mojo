# =============================================================================
# test_maintenance_mac_calls.mojo -- the Mac rules at `Maintenance.Schedule`, and the decision at the heartbeat of a scheduled Mac
# (maintenance_schedule.mojo, maintenance_mac.mojo, decide_maintenance.mojo).
# =============================================================================
#
# Ports the `Schedule`, `Get` and heartbeat-decision halves of crates/hostkeeper-coordinator/src/maintenance_mac_tests.rs:
# a_mac_with_an_mdm_conflict_is_not_ordered_macos, a_mac_without_a_ready_update_account_is_not_ordered_macos,
# a_mac_with_filevault_not_off_is_not_ordered_macos, a_mac_with_a_clean_report_is_ordered_macos,
# a_mac_with_an_mdm_conflict_is_ordered_an_xcode_only_run, a_mac_left_out_of_macos_still_goes_for_xcode_in_the_same_run (its Schedule
# half and the order at the heartbeat) and a_major_upgrade_is_not_ordered_unless_the_group_allows_it. The rules themselves are
# test_maintenance_mac.mojo's (the pure part).
# Ported in test_service_maintain_mac.mojo (the heartbeat engine, service_maintain.mojo, stores a skip and writes the `maintenance_step`
# audit entry; the decision here answers `SKIP` and the store is not written by it): the stored-skip and audit halves of the tests above,
# a_skip_that_cannot_be_stored_or_comes_after_a_cancel_changes_nothing, a_skip_changes_only_the_macs_waiting_turn_of_macos_in_its_run,
# a_deferred_mac_offered_again_without_its_account_is_sent_its_other_kinds. The `Alerts.List` half of
# a_major_upgrade_is_shown_and_noticed_only_where_the_group_allows_it is the alerts package's (test_alerts_mac_major.mojo), its
# `Hosts.Get` half is H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator_maintenance import ScheduleMaintenanceResponse
from hostkeeper_proto.agent_maintenance import (
    DueItem,
    FileVaultState,
    MacUpdateFacts,
    MaintainAction,
    MaintenanceKind,
    MaintenanceReport,
    UpdateAccountState,
)
from hostkeeper_proto.operator_maintenance import MaintenanceHostStep, MaintenanceRefusal, MaintenanceSkip

from hostkeeper_coordinator_store.maintenance_runs import Kind, RunHost, Step

from hostkeeper_wire import Platform

from hostkeeper_coordinator_maintenance.decide_maintenance import Verdict
from hostkeeper_coordinator_maintenance.testing import clean_mac, item, major_macos, mac_report, minor_macos
from hostkeeper_coordinator_maintenance.testing_calls import (
    FIRST,
    GROUP,
    MaintRig,
    batch_policy,
    hosts_request,
    ids,
    linux,
    naming,

    of_kinds,
    order_of,
    schedule_refusal,
    taking_last,
)
from hostkeeper_coordinator_maintenance.testing_decide import ORDER

comptime MAC = "m1"
comptime LINUX_HOST = "l1"
comptime _R = MaintenanceRefusal


def _report(var due: List[DueItem], var mac: Optional[MacUpdateFacts]) -> MaintenanceReport:
    var out = mac_report(mac^)
    out.due = due^
    return out^


def _minor() -> List[DueItem]:
    var out = List[DueItem]()
    out.append(minor_macos())
    return out^


def _world(macos_major: Bool, var due: List[DueItem], var mac: Optional[MacUpdateFacts]) raises -> MaintRig:
    """The group `GROUP` of batch 2 holding the Mac and a Linux host, heard with what is due."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(2, 0, macos_major=macos_major))
    rig.member(GROUP, LINUX_HOST)
    rig.hear(LINUX_HOST, True, linux())
    rig.member(GROUP, MAC)
    rig.hear_report(MAC, True, _report(due^, mac^), Platform.DARWIN_ARM64)
    return rig^


def _schedule_both(mut rig: MaintRig, named: List[MaintenanceKind]) raises -> ScheduleMaintenanceResponse:
    var request = taking_last(hosts_request(ids(MAC, LINUX_HOST)))
    request.kinds = named.copy()
    return rig.schedule(request^)


def _turn(rig: MaintRig) raises -> RunHost:
    return rig.turn_of(MAC)


def _conflicted() -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    mac.mdm_conflicts.append("Deferrals")
    mac.update_account = Optional[UpdateAccountState]()
    mac.filevault = FileVaultState(FileVaultState.FILE_VAULT_STATE_ON)
    return Optional[MacUpdateFacts](mac^)


def _left_out_for(facts: Optional[MacUpdateFacts], token: String, shown: Int) raises:
    """A Mac reporting a minor update due with `facts` is left out of a `macos` run with `token`, which `Schedule` and `Get` show as
    `shown`; a Mac scheduled clean whose next heartbeat reports `facts` is decided `SKIP` with `token` and is sent no order."""
    var rig = _world(False, _minor(), facts.copy())
    var response = _schedule_both(rig, List[MaintenanceKind]())
    var found = False
    for i in range(len(response.hosts)):
        if response.hosts[i].host_id == MAC:
            found = True
            assert_equal(response.hosts[i].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_SKIPPED)
            assert_equal(response.hosts[i].skipped_because.value, shown)
    assert_true(found)
    var turn = _turn(rig)
    assert_true(turn.step == Step.SKIPPED)
    assert_equal(len(turn.kinds), 1)
    assert_true(turn.kinds[0] == Kind.MACOS)
    assert_equal(turn.skipped_because.value().as_str(), token)
    var got = rig.get(FIRST).hosts.copy()
    for i in range(len(got)):
        if got[i].host_id == MAC:
            assert_equal(got[i].skipped_because.value, shown)
    assert_false(Bool(order_of(rig.tell_report(MAC, _report(_minor(), facts.copy()), Platform.DARWIN_ARM64))))

    var clean = _world(False, _minor(), Optional[MacUpdateFacts](clean_mac()))
    var named = List[MaintenanceKind]()
    named.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    _ = _schedule_both(clean, named)
    assert_true(_turn(clean).step == Step.WAITING)
    var verdict = clean.tell_report(MAC, _report(_minor(), facts.copy()), Platform.DARWIN_ARM64)
    assert_equal(verdict.kind, Verdict.SKIP)
    assert_equal(verdict.skipping.value().why.as_str(), token)
    assert_false(Bool(order_of(verdict)))


# Proves: a Mac that reports any device-management conflict (a settings key, a declaration's type, `xcode-app-store`), also with no
# update account and FileVault on, is left out of a `macos` run at `Schedule` with exactly `mdm_conflict`, shown so by `Schedule` and
# `Get`, and at the heartbeat that would start it its turn is decided `SKIP`, never ordered.
# Catches: a check of one known key only, or a Mac whose other faults are named first, so the form would hide the conflict the
# operator must fix in device management.
def test_a_mac_with_an_mdm_conflict_is_not_ordered_macos() raises:
    for key in ["Deferrals", "com.apple.configuration.softwareupdate.enforcement.specific", "xcode-app-store"]:
        var mac = clean_mac()
        mac.mdm_conflicts.append(String(key))
        _left_out_for(Optional[MacUpdateFacts](mac^), "mdm_conflict", MaintenanceSkip.MAINTENANCE_SKIP_MDM_CONFLICT)
    _left_out_for(_conflicted(), "mdm_conflict", MaintenanceSkip.MAINTENANCE_SKIP_MDM_CONFLICT)


# Proves: a Mac whose update account is absent, not an administrator, or without a Secure Token, or whose report carries no Mac facts
# at all, is left out of a `macos` run at `Schedule` and at the heartbeat with exactly `no_update_account`, never ordered.
# Catches: an order the daemon could not install (no volume owner's authorisation), or a check of the account's presence alone.
def test_a_mac_without_a_ready_update_account_is_not_ordered_macos() raises:
    var cases = List[Optional[MacUpdateFacts]]()
    for state in [(False, True, True), (True, False, True), (True, True, False)]:
        var mac = clean_mac()
        mac.update_account = Optional[UpdateAccountState](UpdateAccountState(state[0], state[1], state[2], True))
        cases.append(Optional[MacUpdateFacts](mac^))
    var none_account = clean_mac()
    none_account.update_account = Optional[UpdateAccountState]()
    cases.append(Optional[MacUpdateFacts](none_account^))
    cases.append(Optional[MacUpdateFacts]())
    for i in range(len(cases)):
        _left_out_for(cases[i].copy(), "no_update_account", MaintenanceSkip.MAINTENANCE_SKIP_NO_UPDATE_ACCOUNT)


# Proves: a Mac whose FileVault is on (with or without `supportsauthrestart`), being turned on or off, or not read, is left out of a
# `macos` run at `Schedule` and at the heartbeat with exactly `filevault_not_ready`, never ordered.
# Catches: an order whose restart would stop at FileVault's pre-boot login, leaving the Mac out of service until someone types a
# password at it.
def test_a_mac_with_filevault_not_off_is_not_ordered_macos() raises:
    for state in [
        (FileVaultState.FILE_VAULT_STATE_ON, False),
        (FileVaultState.FILE_VAULT_STATE_ON, True),
        (FileVaultState.FILE_VAULT_STATE_ENCRYPTING, True),
        (FileVaultState.FILE_VAULT_STATE_DECRYPTING, True),
        (FileVaultState.FILE_VAULT_STATE_UNSPECIFIED, True),
    ]:
        var mac = clean_mac()
        mac.filevault = FileVaultState(state[0])
        mac.authrestart_supported = state[1]
        _left_out_for(Optional[MacUpdateFacts](mac^), "filevault_not_ready", MaintenanceSkip.MAINTENANCE_SKIP_FILEVAULT_NOT_READY)


# Proves: a Mac whose report is clean waits in a `macos` run with no reason, and its heartbeat is answered with the `maintain` of
# `macos` under the run's order; so is one whose account is not hidden.
# Catches: a rule that leaves out every Mac, or reads the account's `hidden` as required.
def test_a_mac_with_a_clean_report_is_ordered_macos() raises:
    var shown = clean_mac()
    shown.update_account = Optional[UpdateAccountState](UpdateAccountState(True, True, True, False))
    for facts in [Optional[MacUpdateFacts](clean_mac()), Optional[MacUpdateFacts](shown^)]:
        var rig = _world(False, _minor(), facts.copy())
        var named = List[MaintenanceKind]()
        named.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
        _ = _schedule_both(rig, named)
        var turn = _turn(rig)
        assert_true(turn.step == Step.WAITING)
        assert_equal(len(turn.kinds), 1)
        assert_false(Bool(turn.skipped_because))
        var order = rig.tell(MAC, _report(_minor(), facts.copy()), Platform.DARWIN_ARM64)
        assert_true(Bool(order))
        assert_equal(order.value().order_id, String(ORDER))
        var maintain = order.value().maintain.value().copy()
        assert_equal(len(maintain.kinds), 1)
        assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_MACOS)
        assert_false(maintain.macos_major)


# Proves: a Mac that reports a device-management conflict, no update account and FileVault on is still ordered an `xcode`-only run
# at `Schedule` with no reason stored: the rules of `macos` hold back no other kind.
# Catches: a Mac left out of every run by a fault that only a macOS update needs fixed.
def test_a_mac_with_an_mdm_conflict_is_ordered_an_xcode_only_run() raises:
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(2, 0, keep=1))
    _ = rig.farm.add("27.2", "27B52")
    rig.member(GROUP, LINUX_HOST)
    rig.hear(LINUX_HOST, True, linux())
    rig.member(GROUP, MAC)
    rig.hear_report(MAC, True, _report(_minor(), _conflicted()), Platform.DARWIN_ARM64)
    var named = List[MaintenanceKind]()
    named.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE))

    _ = _schedule_both(rig, named)

    var turn = _turn(rig)
    assert_true(turn.step == Step.WAITING)
    assert_equal(len(turn.kinds), 1)
    assert_true(turn.kinds[0] == Kind.XCODE)
    assert_false(Bool(turn.skipped_because))
    var order = rig.tell(MAC, _report(_minor(), _conflicted()), Platform.DARWIN_ARM64)
    assert_true(Bool(order))
    var sent = order.value().maintain.value().kinds.copy()
    assert_equal(len(sent), 1)
    assert_equal(sent[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_false(order.value().maintain.value().macos_major)


# Proves: in a run of `macos` and `xcode`, a Mac with a device-management conflict at `Schedule` waits with `xcode` alone and
# `mdm_conflict` shown, and is ordered `xcode` alone at its heartbeat.
# Catches: a whole host left out for `macos`'s sake, or `macos` ordered beside `xcode` to a Mac that cannot take it.
def test_a_mac_left_out_of_macos_still_goes_for_xcode_in_the_same_run() raises:
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(2, 0, keep=1))
    _ = rig.farm.add("27.2", "27B52")
    rig.member(GROUP, LINUX_HOST)
    rig.hear(LINUX_HOST, True, linux())
    rig.member(GROUP, MAC)
    rig.hear_report(MAC, True, _report(_minor(), _conflicted()), Platform.DARWIN_ARM64)
    var both = List[MaintenanceKind]()
    both.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    both.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE))

    var response = _schedule_both(rig, both)

    var found = False
    for i in range(len(response.hosts)):
        if response.hosts[i].host_id == MAC:
            found = True
            assert_equal(response.hosts[i].step.value, MaintenanceHostStep.MAINTENANCE_HOST_STEP_WAITING)
            assert_equal(response.hosts[i].skipped_because.value, MaintenanceSkip.MAINTENANCE_SKIP_MDM_CONFLICT)
            assert_equal(len(response.hosts[i].kinds), 1)
            assert_equal(response.hosts[i].kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_true(found)
    var order = rig.tell(MAC, _report(_minor(), _conflicted()), Platform.DARWIN_ARM64)
    assert_true(Bool(order))
    var sent = order.value().maintain.value().kinds.copy()
    assert_equal(len(sent), 1)
    assert_equal(sent[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)


# Proves: a Mac whose only macOS item due is a major upgrade (26.1 to 27.0) has nothing due in a group whose `macos_major` is false (a
# `Schedule` of it alone is refused `nothing_due`), and waits with `macos` in a group that allows one; with a minor update due beside
# the major one, or an item that names no version the Mac has, or the same major version with no minor one (`27` to `27.1`), it counts
# as due without the group's leave.
# Catches: a major upgrade counted as due in a group that has not allowed one.
def test_a_major_upgrade_is_not_ordered_unless_the_group_allows_it() raises:
    var major = List[DueItem]()
    major.append(major_macos())
    var refused = _world(False, major.copy(), Optional[MacUpdateFacts](clean_mac()))
    var request = taking_last(hosts_request(ids(MAC)))
    assert_equal(schedule_refusal(refused, request^), _R.MAINTENANCE_REFUSAL_NOTHING_DUE)

    var allowed = _world(True, major.copy(), Optional[MacUpdateFacts](clean_mac()))
    var named = List[MaintenanceKind]()
    named.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    _ = _schedule_both(allowed, named)
    assert_equal(len(_turn(allowed).kinds), 1)

    var mixed = List[DueItem]()
    mixed.append(major_macos())
    mixed.append(minor_macos())
    var no_version = List[DueItem]()
    no_version.append(item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "", "27.0"))
    var same_major = List[DueItem]()
    same_major.append(item(MaintenanceKind.MAINTENANCE_KIND_MACOS, "27", "27.1"))
    for due in [mixed^, no_version^, same_major^]:
        var rig = _world(False, due.copy(), Optional[MacUpdateFacts](clean_mac()))
        _ = _schedule_both(rig, named)
        assert_equal(len(_turn(rig).kinds), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
