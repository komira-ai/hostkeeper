# =============================================================================
# test_maintenance_state.mojo -- the report's run state of a maintenance run record (`run_state`): each step of a turn in the wire's
# words, the kinds applied in order, the reason of a deferral or a halt, cut to the wire's bound, and the ends of section 5.7 of the
# design (docs/design/maintenance-updates.md).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/maintenance_state.rs, all four tests, with the helpers of the Rust file
# (`on`, `ended`, `ok_until`, `drain`) taken from `hostkeeper_steps.maintenance_rig` (`on`, `run_step`, `ok_until`, `drain`). The
# generated messages have no `__eq__`, so a run state is compared by its fields and a report by `check_report`.
#
# Tests:
#   * test_each_step_of_a_turn_is_reported_in_the_wires_words -- a record not yet staged is `waiting`, a started stage `staging`, a
#     drain `draining`, an apply `applying`, a kind's reboot under way `rebooting`, the check `checking`, the put back `putting_back`
#     and the end `done`; each carries the run and order ids and no reason, and the report holding it keeps every bound. Catches a
#     step of the turn reported as another (a record not yet staged as staging, a reboot as applying, a put back as done), and an id
#     or a reason given where the wire wants none.
#   * test_the_kinds_applied_are_reported_in_the_order_applied -- no kind is applied before its reboot brought the host back; then
#     macos, then macos and xcode; a Linux run with a `reboot` kind reports linux then reboot. Catches the kinds reported out of the
#     order applied, or a kind reported applied before its reboot brought the host back.
#   * test_the_ends_of_a_turn_are_reported_with_their_reasons -- a stage that failed is `deferred` with `stage: exit 1`; a drain
#     deferred past its deadline is `putting_back` with no reason until the put back ends, then `deferred` with
#     `drain js-agent: the drain deadline passed`; a drain that failed is `halted` with `drain js-agent: exit 1`; a reboot that has
#     not brought a new boot id is still `rebooting`. Catches the ends of section 5.7 misreported.
#   * test_a_reason_is_cut_to_the_wires_bound_at_a_character_boundary -- a reason that would end inside a two-byte character is cut
#     before it (255 bytes), one of exactly the bound is sent whole, and the report keeps its bound. Catches a reason sent whole (the
#     whole report refused) or cut inside a character.
#   * test_a_kind_of_the_record_is_the_wire_kind_of_the_same_word -- each of the six record kinds maps to its wire kind (ordinal 0..5
#     to 1..6). Catches a record kind reported as its neighbour.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent_maintenance import MaintenanceKind, MaintenanceRunState, MaintenanceStep

from hostkeeper_steps.maintenance_machine import Action, Event, Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind, MaintenanceRecord
from hostkeeper_steps.maintenance_rig import boot, drain, fail, defer_, kinds_of, ok_until, on, record, run_step

from hostkeeper_daemon_maintenance.collect_proto import new_report
from hostkeeper_daemon_maintenance.report_bounds import MAX_HALTED_REASON, check_report
from hostkeeper_daemon_maintenance.run_state import run_state, wire_kind


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name.copy())
    return out^


def _ended(rec: MaintenanceRecord, var outcome: Outcome) raises -> MaintenanceRecord:
    """Launches and ends the step `rec` stands at with `outcome`."""
    return run_step(rec, outcome^).record.copy()


def _check(rec: MaintenanceRecord) raises:
    """The report holding the run state of `rec` keeps the wire's bounds."""
    var report = new_report()
    report.run = Optional[MaintenanceRunState](run_state(rec))
    check_report(report)


def _step(rec: MaintenanceRecord) -> Int:
    return run_state(rec).step.value


def _applied(rec: MaintenanceRecord) -> String:
    """The wire numbers of the kinds applied, joined by `,`."""
    var state = run_state(rec)
    var out = String()
    for i in range(len(state.applied)):
        if i > 0:
            out += ","
        out += String(state.applied[i].value)
    return out^


def test_each_step_of_a_turn_is_reported_in_the_wires_words() raises:
    var new = record(kinds_of(Kind.linux(), Kind.reboot()), _names("js-agent"))
    var staging = on(new, Event.started()).record.copy()
    var draining = ok_until(new.copy(), drain("js-agent"))
    var applying = ok_until(new.copy(), Action.launching(Launch.apply(Kind.reboot())))
    var started = on(applying, Event.started()).record.copy()
    var rebooting = on(started, Event.reboot_under_way(boot(1))).record.copy()
    var checking = on(rebooting, Event.boot_id_read(boot(2))).record.copy()
    var putting_back = _ended(checking, Outcome.ok())
    var done = _ended(putting_back, Outcome.ok())

    var records = List[MaintenanceRecord]()
    var steps = List[Int]()
    records.append(new.copy())
    steps.append(MaintenanceStep.MAINTENANCE_STEP_WAITING)
    records.append(staging^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_STAGING)
    records.append(draining^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_DRAINING)
    records.append(applying^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_APPLYING)
    records.append(rebooting^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_REBOOTING)
    records.append(checking^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_CHECKING)
    records.append(putting_back^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK)
    records.append(done^)
    steps.append(MaintenanceStep.MAINTENANCE_STEP_DONE)
    for i in range(len(records)):
        var state = run_state(records[i])
        assert_equal(state.step.value, steps[i], "step " + String(i))
        assert_equal(state.run_id, "run-1")
        assert_equal(state.order_id, "order-1")
        assert_equal(state.halted_reason, "")
        _check(records[i])


def test_the_kinds_applied_are_reported_in_the_order_applied() raises:
    var rec = ok_until(
        record(kinds_of(Kind.xcode(), Kind.macos()), List[String]()), Action.launching(Launch.apply(Kind.macos()))
    )
    assert_equal(_applied(rec), "")
    var rebooting = on(on(rec, Event.started()).record, Event.reboot_under_way(boot(1))).record.copy()
    assert_equal(_applied(rebooting), "")
    var back = on(rebooting, Event.boot_id_read(boot(2))).record.copy()
    assert_equal(_applied(back), String(MaintenanceKind.MAINTENANCE_KIND_MACOS))
    var both = _ended(back, Outcome.ok())
    assert_equal(
        _applied(both),
        String(MaintenanceKind.MAINTENANCE_KIND_MACOS) + "," + String(MaintenanceKind.MAINTENANCE_KIND_XCODE),
    )
    var linux = ok_until(
        record(kinds_of(Kind.reboot(), Kind.linux()), List[String]()), Action.launching(Launch.check())
    )
    assert_equal(
        _applied(linux),
        String(MaintenanceKind.MAINTENANCE_KIND_LINUX) + "," + String(MaintenanceKind.MAINTENANCE_KIND_REBOOT),
    )


def test_the_ends_of_a_turn_are_reported_with_their_reasons() raises:
    var stage_failed = _ended(record(kinds_of(Kind.linux()), List[String]()), fail("exit 1"))
    assert_equal(_step(stage_failed), MaintenanceStep.MAINTENANCE_STEP_DEFERRED)
    assert_equal(run_state(stage_failed).halted_reason, "stage: exit 1")

    var past_deadline = _ended(
        ok_until(record(kinds_of(Kind.linux()), _names("js-agent")), drain("js-agent")),
        defer_("the drain deadline passed"),
    )
    assert_equal(_step(past_deadline), MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK)
    assert_equal(run_state(past_deadline).halted_reason, "")
    var deferred = _ended(past_deadline, Outcome.ok())
    assert_equal(_step(deferred), MaintenanceStep.MAINTENANCE_STEP_DEFERRED)
    assert_equal(run_state(deferred).halted_reason, "drain js-agent: the drain deadline passed")

    var halted = _ended(ok_until(record(kinds_of(Kind.linux()), _names("js-agent")), drain("js-agent")), fail("exit 1"))
    assert_equal(_step(halted), MaintenanceStep.MAINTENANCE_STEP_HALTED)
    assert_equal(run_state(halted).halted_reason, "drain js-agent: exit 1")

    var applying = ok_until(
        record(kinds_of(Kind.linux()), _names("js-agent")), Action.launching(Launch.apply(Kind.linux()))
    )
    var not_back = on(on(applying, Event.started()).record, Event.reboot_under_way(boot(1))).record.copy()
    var still = on(not_back, Event.boot_id_read(boot(1))).record.copy()
    assert_equal(_step(still), MaintenanceStep.MAINTENANCE_STEP_REBOOTING)
    assert_equal(run_state(still).halted_reason, "")


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _halt(var detail: String) raises -> MaintenanceRecord:
    """A turn at its check that fails with `detail`."""
    return _ended(
        ok_until(record(kinds_of(Kind.linux()), List[String]()), Action.launching(Launch.check())),
        Outcome.failed(detail^),
    )


def test_a_reason_is_cut_to_the_wires_bound_at_a_character_boundary() raises:
    # "check: " is 7 bytes; then 248 bytes of `a` make 255, and `é` (2 bytes) would end at 257.
    var long = _halt(_rep("a", MAX_HALTED_REASON - 8) + "é and more")
    var reason = run_state(long).halted_reason
    assert_equal(reason, "check: " + _rep("a", MAX_HALTED_REASON - 8))
    assert_equal(reason.byte_length(), MAX_HALTED_REASON - 1)
    _check(long)

    var exact = _halt(_rep("b", MAX_HALTED_REASON - 7))
    var whole = run_state(exact).halted_reason
    assert_equal(whole, "check: " + _rep("b", MAX_HALTED_REASON - 7))
    assert_equal(whole.byte_length(), MAX_HALTED_REASON)
    _check(exact)

    var over = _halt(_rep("c", MAX_HALTED_REASON))
    var cut = run_state(over).halted_reason
    assert_equal(cut, "check: " + _rep("c", MAX_HALTED_REASON - 7))
    assert_equal(cut.byte_length(), MAX_HALTED_REASON)
    _check(over)


def test_a_kind_of_the_record_is_the_wire_kind_of_the_same_word() raises:
    assert_equal(wire_kind(Kind.macos()).value, MaintenanceKind.MAINTENANCE_KIND_MACOS)
    assert_equal(wire_kind(Kind.xcode()).value, MaintenanceKind.MAINTENANCE_KIND_XCODE)
    assert_equal(wire_kind(Kind.linux()).value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(wire_kind(Kind.reboot()).value, MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    assert_equal(wire_kind(Kind.probe()).value, MaintenanceKind.MAINTENANCE_KIND_PROBE)
    assert_equal(wire_kind(Kind.repair()).value, MaintenanceKind.MAINTENANCE_KIND_REPAIR)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
