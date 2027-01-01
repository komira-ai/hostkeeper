# =============================================================================
# test_service_maintain_xcode.mojo -- a Mac's turn through a heartbeat: the Xcode it is ordered, and what a restarted coordinator does
# with a turn it started (service_maintain.mojo over the Xcode store).
# =============================================================================
#
# Ports, each through real heartbeats over `MaintainSeams` (`testing_engine.mojo`) and an Xcode store of the farm:
# crates/hostkeeper-coordinator/src/service_maintain_xcode_tests.rs: a_turn_whose_kinds_include_xcode_orders_an_archive_stored_after_the_run
# and a_turn_whose_kinds_do_not_include_xcode_orders_none_though_the_store_holds_one (2 of 2); and of service_maintain_tests.rs the
# a_restarted_coordinator_does_not_start_a_macs_order_twice and a_restarted_coordinator_keeps_a_macs_skipped_macos_out_of_its_order
# (2 of 2; the other 13 are test_service_maintain.mojo's).
# Differences: the Rust restarts the coordinator over the same fake, the enrollment and the Xcode store; here `restart` does the same over
# the same fake and the farm's store, and forgets the reports kept of the hosts.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MacUpdateFacts, MaintenanceKind, MaintenanceReport, MaintenanceRunState, MaintenanceStep

from hostkeeper_coordinator_store.maintenance_runs import Kind, Step

from hostkeeper_wire import Platform

from hostkeeper_coordinator_fleet.orders import Order

from hostkeeper_coordinator_maintenance.testing import clean_mac, mac_report, minor_macos
from hostkeeper_coordinator_maintenance.testing_calls import GROUP, MaintRig, batch_policy, hosts_request, ids, taking_last
from hostkeeper_coordinator_maintenance.testing_engine import ORDER, RUN, restart, tell_as

comptime _S = MaintenanceStep


def _report(var mac: Optional[MacUpdateFacts], record: Bool = False) -> MaintenanceReport:
    """The report of a Mac with a macOS update due and the Mac facts `mac`, naming the run's order at step staging when `record`."""
    var out = mac_report(mac^)
    out.due.append(minor_macos())
    if record:
        out.run = Optional[MaintenanceRunState](
            MaintenanceRunState(String(RUN), String(ORDER), MaintenanceStep(_S.MAINTENANCE_STEP_STAGING), List[MaintenanceKind](), String())
        )
    return out^


def _clean() -> Optional[MacUpdateFacts]:
    return Optional[MacUpdateFacts](clean_mac())


def _conflict() -> Optional[MacUpdateFacts]:
    var mac = clean_mac()
    mac.mdm_conflicts.append("Deferrals")
    return Optional[MacUpdateFacts](mac^)


def _mac(mut rig: MaintRig, host: String, var report: MaintenanceReport) raises -> Optional[Order]:
    return tell_as(rig, host, report^, platform=Platform.DARWIN_ARM64).order.copy()


def _macs_scheduled(kinds: List[MaintenanceKind], held: Bool) raises -> MaintRig:
    """The group `GROUP` (batch 1, keeping one Xcode) of the Macs m1 and m2 over an Xcode store that holds 27.1 (27A10), each heard once
    with a macOS update and that Xcode due, and the run of `kinds` scheduled for both."""
    var rig = MaintRig()
    rig.put_group(GROUP, batch_policy(1, 0, keep=1))
    rig.member(GROUP, "m1")
    rig.member(GROUP, "m2")
    _ = rig.farm.add("27.1", "27A10")
    if held:
        _ = rig.farm.add("27.2", "27B52")
    _ = _mac(rig, "m1", _report(_clean()))
    _ = _mac(rig, "m2", _report(_clean()))
    var asked = taking_last(hosts_request(ids("m1", "m2")))
    asked.kinds = kinds.copy()
    _ = rig.schedule(asked^)
    return rig^


def _rows(rig: MaintRig) raises -> List[String]:
    """Each host of the first run as `<id>:<step>:<kinds>`."""
    var out = List[String]()
    var held = rig.runs()
    for h in range(len(held[0].hosts)):
        var text = held[0].hosts[h].host_id + ":" + held[0].hosts[h].step.as_str() + ":"
        for k in range(len(held[0].hosts[h].kinds)):
            text += held[0].hosts[h].kinds[k].as_str() + ","
        out.append(text)
    return out^


def _kinds_of(order: Optional[Order]) -> String:
    var text = String()
    ref maintain = order.value().maintain.value()
    for k in range(len(maintain.kinds)):
        text += String(maintain.kinds[k].value) + ","
    return text^


# Proves: a run scheduled with the kinds `macos` and `xcode` while the store held 27.1 alone orders the Mac's turn, started after 27.2
# (27B52) was stored, with the kinds `macos` then `xcode` and one Xcode entry, 27.2 (27B52), of the new archive's SHA-256 and size.
# Catches: a turn that fixes the Xcode order when the run is scheduled, so that an archive added to the store after it is left out of
# every Mac's turn.
def test_a_turn_whose_kinds_include_xcode_orders_an_archive_stored_after_the_run() raises:
    var kinds: List[MaintenanceKind] = [
        MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS), MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE)
    ]
    var rig = _macs_scheduled(kinds, False)
    var stored = rig.farm.add("27.2", "27B52")
    var order = _mac(rig, "m1", _report(_clean()))
    assert_true(Bool(order))
    ref maintain = order.value().maintain.value()
    assert_equal(len(maintain.kinds), 2)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_MACOS)
    assert_equal(maintain.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_equal(len(maintain.xcodes), 1)
    assert_equal(maintain.xcodes[0].version, "27.2")
    assert_equal(maintain.xcodes[0].build, "27B52")
    assert_equal(maintain.xcodes[0].sha256, stored.sha256)
    assert_equal(maintain.xcodes[0].size, stored.size)


# Proves: a run scheduled with the kind `macos` alone, while Xcode 27.1 was due on the Mac, orders the Mac's turn with the kind `macos`
# alone and no Xcode order, though the store holds 27.2 (27B52) when the turn starts.
# Catches: a turn that takes Xcode because the store holds a release, when the run's kinds for the Mac, fixed when it was scheduled, do
# not name it.
def test_a_turn_whose_kinds_do_not_include_xcode_orders_none_though_the_store_holds_one() raises:
    var kinds: List[MaintenanceKind] = [MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS)]
    var rig = _macs_scheduled(kinds, False)
    _ = rig.farm.add("27.2", "27B52")
    var order = _mac(rig, "m1", _report(_clean()))
    assert_true(Bool(order))
    ref maintain = order.value().maintain.value()
    assert_equal(len(maintain.kinds), 1)
    assert_equal(maintain.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_MACOS)
    assert_equal(len(maintain.xcodes), 0)


def _both() -> List[MaintenanceKind]:
    var out = List[MaintenanceKind]()
    out.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    out.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_XCODE))
    return out^


# Proves: a Mac whose turn started with the kinds `macos` and `xcode` is, after the coordinator starts again over the same store, sent no
# new order when its next report names the run's order (its turn stays staging, no other Mac is started and nothing more is audited), the
# other Mac is sent no order (batch 1), and a report that names no run is answered with exactly the order the Mac was sent before: the
# same id, the same try 1, the same kinds, `macos` then `xcode`, and the same Xcode entry.
# Catches: a restarted coordinator that forgets which turns it started and orders a Mac a second time, starts its group-mate beside it,
# or re-offers an order that differs from the one the daemon holds.
def test_a_restarted_coordinator_does_not_start_a_macs_order_twice() raises:
    var rig = _macs_scheduled(_both(), True)
    var first = _mac(rig, "m1", _report(_clean()))
    assert_true(Bool(first))
    assert_equal(first.value().order_id, String(ORDER))
    assert_equal(first.value().order_try, 1)
    assert_equal(len(first.value().maintain.value().xcodes), 1)
    assert_false(Bool(_mac(rig, "m2", _report(_clean()))))
    var audited = len(rig.audit())

    restart(rig)
    var held = _rows(rig)
    assert_equal(held[0], "m1:staging:macos,xcode,")
    assert_equal(held[1], "m2:waiting:macos,xcode,")

    assert_false(Bool(_mac(rig, "m1", _report(_clean(), True))))
    assert_false(Bool(_mac(rig, "m2", _report(_clean()))))
    assert_equal(_rows(rig)[0], held[0])
    assert_equal(_rows(rig)[1], held[1])
    assert_equal(len(rig.runs()), 1)
    assert_equal(len(rig.audit()), audited)

    var again = _mac(rig, "m1", _report(_clean()))
    assert_true(Bool(again), "a report that names no run is offered the same order again")
    assert_equal(again.value().order_id, first.value().order_id)
    assert_equal(again.value().order_try, first.value().order_try)
    assert_equal(_kinds_of(again), _kinds_of(first))
    assert_equal(again.value().maintain.value().xcodes[0].sha256, first.value().maintain.value().xcodes[0].sha256)
    assert_equal(_rows(rig)[0], held[0])
    assert_equal(len(rig.audit()), audited)


# Proves: a Mac whose `macos` was left out when its turn started (its report named a device-management conflict, so the turn held `xcode`
# alone) is, after the coordinator starts again, sent no new order when its report names the run's order, its group-mate is sent none, and a
# report that names no run is answered with exactly the order it was sent before: the same id, try 1, the kinds `xcode` alone.
# Catches: a restart that gives a Mac back the `macos` it was left out of, or orders its `xcode` a second time.
def test_a_restarted_coordinator_keeps_a_macs_skipped_macos_out_of_its_order() raises:
    var rig = _macs_scheduled(_both(), True)
    assert_false(Bool(_mac(rig, "m1", _report(_conflict()))))
    assert_equal(_rows(rig)[0], "m1:waiting:xcode,")
    assert_equal(_rows(rig)[1], "m2:waiting:macos,xcode,")
    var first = _mac(rig, "m1", _report(_conflict()))
    assert_true(Bool(first))
    assert_equal(first.value().order_id, String(ORDER))
    assert_equal(first.value().order_try, 1)
    assert_equal(len(first.value().maintain.value().kinds), 1)
    assert_equal(first.value().maintain.value().kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    var audited = len(rig.audit())

    restart(rig)
    assert_equal(_rows(rig)[0], "m1:staging:xcode,")
    assert_equal(_rows(rig)[1], "m2:waiting:macos,xcode,")
    assert_false(Bool(_mac(rig, "m1", _report(_conflict(), True))))
    assert_false(Bool(_mac(rig, "m2", _report(_clean()))))
    assert_equal(_rows(rig)[0], "m1:staging:xcode,")
    assert_equal(len(rig.audit()), audited)

    var again = _mac(rig, "m1", _report(_conflict()))
    assert_true(Bool(again))
    assert_equal(again.value().order_id, first.value().order_id)
    assert_equal(_kinds_of(again), _kinds_of(first))
    assert_equal(_rows(rig)[0], "m1:staging:xcode,")
    assert_equal(len(rig.audit()), audited)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
