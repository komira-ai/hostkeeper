# =============================================================================
# test_service_maintain_mac.mojo -- the `macos` of a Mac's turn left out at a heartbeat, and a turn that waits on an unreadable store
# (service_maintain.mojo: skip_macos, maintenance_next).
# =============================================================================
#
# Ports, through real heartbeats over `MaintainSeams`, the halves of the tests of crates/hostkeeper-coordinator/src/maintenance_mac_tests.rs
# that store a skip and audit it: the heartbeat half of a_mac_left_out_of_macos_still_goes_for_xcode_in_the_same_run (the stored turn and its
# `maintenance_step` entry), a_skip_that_cannot_be_stored_or_comes_after_a_cancel_changes_nothing,
# a_skip_changes_only_the_macs_waiting_turn_of_macos_in_its_run and a_deferred_mac_offered_again_without_its_account_is_sent_its_other_kinds;
# and of crates/hostkeeper-coordinator/src/decide_maintenance_tests.rs no_turn_starts_while_the_hosts_groups_cannot_be_read.
# Differences: the Rust fails one read, the read of the groups, counted from the reads a heartbeat makes; here every read of the
# enrollment fails while the test holds it broken, which includes the groups'.
# The Schedule halves and the decision of these tests are test_maintenance_mac_calls.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MacUpdateFacts, MaintenanceKind, MaintenanceReport, UpdateAccountState

from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, RunHost, Skip, Step

from hostkeeper_wire import HostId, Platform

from hostkeeper_coordinator_maintenance.decide_maintenance import Skipping
from hostkeeper_coordinator_maintenance.maintenance_runs import cancel
from hostkeeper_coordinator_maintenance.service_maintain import skip_macos
from hostkeeper_coordinator_maintenance.testing import clean_mac, item, mac_report, minor_macos
from hostkeeper_coordinator_maintenance.testing_calls import (
    GROUP,
    MAC,
    MaintRig,
    UNIX,
    batch_policy,
    group_request,
    host_at,
    hosts_request,
    ids,
    linux,
    of_kinds,
    run_of,
    same_runs,
    taking_last,
    waiting,
)
from hostkeeper_coordinator_maintenance.testing_engine import (
    ORDER,
    RUN,
    group_with,
    linux_report,
    maintain_id,
    starts,
    tell_as,
)

comptime LINUX_HOST = "l1"


def _xcode_due() -> MaintenanceKind:
    return MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE)


def _report(xcode: Bool, var mac: Optional[MacUpdateFacts]) -> MaintenanceReport:
    """The report of a Mac with a minor macOS update due (and Xcode when `xcode`) and the Mac facts `mac`."""
    var out = mac_report(mac^)
    out.due.append(minor_macos())
    if xcode:
        out.due.append(item(MaintenanceKind.MAINTENANCE_KIND_XCODE, "27.1", "27.2"))
    return out^


def _conflict() -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    mac.mdm_conflicts.append("Deferrals")
    return Optional[MacUpdateFacts](mac^)


def _no_account() -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    mac.update_account = Optional[UpdateAccountState]()
    return Optional[MacUpdateFacts](mac^)


def _clean() -> Optional[MacUpdateFacts]:
    return Optional[MacUpdateFacts](clean_mac())


def _world(xcode: Bool) raises -> MaintRig:
    """The group `GROUP` of batch 2 holding the Mac and a Linux host, each heard with what is due."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(2, 0))
    rig.member(GROUP, LINUX_HOST)
    rig.hear(LINUX_HOST, True, linux())
    rig.member(GROUP, MAC)
    rig.hear_report(MAC, True, _report(xcode, _clean()), Platform.DARWIN_ARM64)
    return rig^


def _schedule(mut rig: MaintRig, named: List[MaintenanceKind]) raises:
    var request = taking_last(hosts_request(ids(MAC, LINUX_HOST)))
    request.kinds = named.copy()
    _ = rig.schedule(request^)


def _macos() -> List[MaintenanceKind]:
    var out = List[MaintenanceKind]()
    out.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    return out^


def _turn(rig: MaintRig) raises -> RunHost:
    return rig.turn_of(MAC)


def _mac(mut rig: MaintRig, var report: MaintenanceReport) raises -> Optional[String]:
    """The id of the `maintain` a heartbeat of the Mac that carries `report` is answered with, if any."""
    return maintain_id(tell_as(rig, MAC, report^, platform=Platform.DARWIN_ARM64).order.copy())


def _audited(rig: MaintRig) raises -> List[String]:
    var out = List[String]()
    var all = rig.audit()
    for i in range(len(all)):
        if all[i].action == "maintenance_step" and all[i].by == "coordinator" and all[i].node_id.or_else(String()) == MAC:
            out.append(all[i].reason.or_else(String()))
    return out^


# Proves: in a run of `macos` and `xcode`, a Mac clean at `Schedule` whose next heartbeat reports a conflict is sent nothing at that
# heartbeat, its turn stored waiting with `xcode` alone and `mdm_conflict`, audited `run <id> waiting mdm_conflict`, and its next
# heartbeat is ordered `xcode` alone.
# Catches: a whole host left out for `macos`'s sake, or `macos` ordered beside `xcode` to a Mac that cannot take it.
def test_a_mac_left_out_of_macos_still_goes_for_xcode_in_the_same_run() raises:
    var rig = _world(True)
    var both = _macos()
    both.append(_xcode_due())
    _schedule(rig, both)
    var kinds = _turn(rig).kinds.copy()
    assert_equal(len(kinds), 2)
    assert_false(Bool(_mac(rig, _report(True, _conflict()))))
    var turn = _turn(rig)
    assert_true(turn.step == Step.WAITING)
    assert_equal(len(turn.kinds), 1)
    assert_true(turn.kinds[0] == Kind.XCODE)
    assert_equal(turn.skipped_because.value().as_str(), "mdm_conflict")
    var said = _audited(rig)
    assert_equal(len(said), 1)
    assert_equal(said[0], "run " + String(RUN) + " waiting mdm_conflict")
    var order = tell_as(rig, MAC, _report(True, _conflict()), platform=Platform.DARWIN_ARM64).order.copy()
    assert_true(Bool(order))
    var maintain = order.value().maintain.value().copy()
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_false(maintain.macos_major)


# Proves: a skip the store refuses changes nothing and the next heartbeat decides it again (stored, then, with `mdm_conflict`); and a skip
# decided for a run that was cancelled in between changes no run and writes no audit entry.
# Catches: a skip lost for good by one refused write, and a cancelled run's turn edited after the cancel.
def test_a_skip_that_cannot_be_stored_or_comes_after_a_cancel_changes_nothing() raises:
    var rig = _world(False)
    _schedule(rig, _macos())
    rig.farm.world.rig.fake.refuse(store_failure())
    assert_false(Bool(_mac(rig, _report(False, _conflict()))))
    rig.farm.world.rig.fake.heal()
    assert_true(_turn(rig).step == Step.WAITING)
    assert_false(Bool(_turn(rig).skipped_because))
    assert_false(Bool(_mac(rig, _report(False, _conflict()))))
    assert_equal(_turn(rig).skipped_because.value().as_str(), "mdm_conflict")

    var other = _world(False)
    _schedule(other, _macos())
    var held = other.runs()
    cancel(held[0], UNIX)
    other.store_runs(held^)
    var before = other.runs()
    var skipping = Skipping(String(RUN), String(GROUP), Skip.MDM_CONFLICT)
    skip_macos(other.farm.world.rig.c.core, HostId.parse(MAC), skipping, UNIX)
    assert_true(same_runs(other.runs(), before))
    assert_equal(len(_audited(other)), 0)


# Proves: a skip changes only the Mac's waiting turn of `macos` in the run it names: not a turn of another run, not a turn that already
# staged, not a turn that holds no `macos`; a turn of `macos` and `xcode` goes on with `xcode` and the reason, audited
# `run <id> waiting no_update_account`.
# Catches: a skip that takes the macOS update out of a turn the daemon already holds, or out of another run's turn.
def test_a_skip_changes_only_the_macs_waiting_turn_of_macos_in_its_run() raises:
    var rig = _world(False)
    var first = List[RunHost]()
    first.append(waiting(MAC, String(GROUP), of_kinds(Kind.MACOS)))
    var second = List[RunHost]()
    second.append(waiting("a0", String(GROUP), of_kinds(Kind.MACOS)))
    second.append(host_at(MAC, String(GROUP), Step.STAGING, UNIX, of_kinds(Kind.MACOS)))
    var more = List[Run]()
    more.append(run_of("run-1-1", first^))
    more.append(run_of(String(RUN), second^))
    rig.seed_runs(more^)
    var skipping = Skipping(String(RUN), String(GROUP), Skip.NO_UPDATE_ACCOUNT)
    var id = HostId.parse(MAC)
    var held = rig.runs()
    skip_macos(rig.farm.world.rig.c.core, id, skipping, UNIX)
    assert_true(same_runs(rig.runs(), held), "the Mac is staging")

    held = rig.runs()
    held[1].hosts[1] = waiting(MAC, String(GROUP), of_kinds(Kind.XCODE))
    rig.store_runs(held^)
    held = rig.runs()
    skip_macos(rig.farm.world.rig.c.core, id, skipping, UNIX)
    assert_true(same_runs(rig.runs(), held), "no macos in the turn")
    assert_equal(len(_audited(rig)), 0)

    held = rig.runs()
    var both = of_kinds(Kind.MACOS)
    both.append(Kind.XCODE)
    held[1].hosts[1] = waiting(MAC, String(GROUP), both^)
    rig.store_runs(held^)
    var expected = rig.runs()
    expected[1].hosts[1] = waiting(MAC, String(GROUP), of_kinds(Kind.XCODE))
    expected[1].hosts[1].skipped_because = Optional[Skip](Skip.NO_UPDATE_ACCOUNT)
    skip_macos(rig.farm.world.rig.c.core, id, skipping, UNIX)
    assert_true(same_runs(rig.runs(), expected))
    var said = _audited(rig)
    assert_equal(len(said), 1)
    assert_equal(said[0], "run " + String(RUN) + " waiting no_update_account")


# Proves: a Mac deferred in a run of `macos` and `xcode` and offered again when it no longer has its update account is sent its other
# kinds: at the first heartbeat the turn stays deferred with `xcode` alone, `no_update_account`, audited `deferred no_update_account`;
# at the next it is ordered `xcode` alone under the second offer's order id.
# Catches: a deferred Mac offered `macos` without the account it needs, which its daemon would refuse at every heartbeat.
def test_a_deferred_mac_offered_again_without_its_account_is_sent_its_other_kinds() raises:
    var rig = _world(True)
    _schedule(rig, List[MaintenanceKind]())
    var held = rig.runs()
    for h in range(len(held[0].hosts)):
        if held[0].hosts[h].host_id == MAC:
            held[0].hosts[h].step = Step.DEFERRED
            held[0].hosts[h].since_unix = UNIX - 10_000
    rig.store_runs(held^)
    assert_false(Bool(_mac(rig, _report(True, _no_account()))))
    var turn = _turn(rig)
    assert_true(turn.step == Step.DEFERRED)
    assert_equal(len(turn.kinds), 1)
    assert_true(turn.kinds[0] == Kind.XCODE)
    assert_equal(turn.skipped_because.value().as_str(), "no_update_account")
    var said = _audited(rig)
    assert_equal(len(said), 1)
    assert_equal(said[0], "run " + String(RUN) + " deferred no_update_account")
    var order = tell_as(rig, MAC, _report(True, _no_account()), platform=Platform.DARWIN_ARM64).order.copy()
    assert_true(Bool(order))
    assert_equal(order.value().order_id, String(ORDER) + "-2")
    assert_equal(len(order.value().maintain.value().kinds), 1)
    assert_equal(order.value().maintain.value().kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)


# Proves: no turn starts while the hosts' groups cannot be read: a heartbeat of a host that waits is sent no `maintain` and its turn stays
# waiting while the enrollment cannot be read, and the next heartbeat after it can is.
# Catches: a turn started on what an unreadable store left out, as a host in no group.
def test_no_turn_starts_while_the_hosts_groups_cannot_be_read() raises:
    var rig = MaintRig()
    group_with(rig, String(GROUP), batch_policy(1, 0), _hosts())
    _ = tell_as(rig, "h2", linux_report())
    _ = rig.schedule(taking_last(group_request(String(GROUP))))
    assert_true(_first_waits(rig))
    rig.farm.world.enrolled.break_reads()
    assert_false(starts(rig, "h1"), "the groups' read fails")
    rig.farm.world.enrolled.mend()
    assert_true(starts(rig, "h1"))


def _hosts() -> List[String]:
    var out: List[String] = ["h1", "h2"]
    return out^


def _first_waits(rig: MaintRig) raises -> Bool:
    return rig.runs()[0].hosts[0].step == Step.WAITING


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
