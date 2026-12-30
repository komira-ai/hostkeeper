# =============================================================================
# test_maintain_report.mojo -- the run state of a host's maintenance turn in the heartbeat's report (`RunReported`): the facts'
# report with the run state of the run record, read at every report, the one look asked of the facts when a turn ends, and the
# refusal kept for the report.
# =============================================================================
#
# The port of the eight tests of crates/hostkeeper-daemon/tests/maintain_report.rs that do not need the link crate (step H18):
# a_host_with_no_record_reports_the_facts_and_no_run, a_record_that_does_not_read_leaves_the_run_out,
# the_report_carries_the_run_state_of_the_record_at_every_report, a_done_turn_reports_the_kinds_it_applied_in_order,
# the_facts_look_again_once_per_ended_turn, a_deferred_turn_reports_its_reason_and_asks_for_one_look,
# a_turn_that_has_not_ended_or_that_halted_asks_for_no_look and a_refusal_is_kept_within_the_reports_bounds. The six that run a
# turn through the heartbeat loop and the link's runner are H18's; what they proved of the refusal that is not link-bound
# (reported until an answer ends it) is the ninth test here. The facts are a fake that reports a fixed look and counts the looks it is
# asked for; a report is compared with another by its proto3 JSON (the generated messages have no `__eq__`).
#
# Tests:
#   * test_a_host_with_no_record_reports_the_facts_and_no_run -- with no run record the report is the facts' report exactly, with no
#     run, and the facts are not asked to look again. Catches a report that invents a run state for a host that holds no turn, or a
#     look asked when no turn ended.
#   * test_a_record_that_does_not_read_leaves_the_run_out -- a record that is not JSON leaves the run out of the report, which is
#     otherwise the facts' report whole, and asks for no look. Catches a report that fails, or reports a run, for a record it cannot read.
#   * test_the_report_carries_the_run_state_of_the_record_at_every_report -- a saved new turn reports `waiting`, the same turn
#     running reports `staging`, read afresh at each report; no look. Catches a record read once and kept, so that a turn that moved
#     on is reported at the step it was first seen at.
#   * test_a_done_turn_reports_the_kinds_it_applied_in_order -- a done turn of `reboot` and `linux` reports done with linux then
#     reboot and no reason. Catches a done turn reported with the kinds it did not apply, or in another order.
#   * test_the_facts_look_again_once_per_ended_turn -- the facts look again once when the record first reads done, not at the next
#     report of the same turn, and once more for the turn of another order id. Catches a look at every report of a finished turn (a
#     look at every beat), or never, so that what the update made due is not seen until the hour is out.
#   * test_a_deferred_turn_reports_its_reason_and_asks_for_one_look -- a turn that ended deferred reports `deferred` with the record's
#     reason and asks for one look. Catches only a done turn asking for a look.
#   * test_a_turn_that_has_not_ended_or_that_halted_asks_for_no_look -- a waiting, a running and a halted turn never ask for a look,
#     however often they are reported. Catches a look asked of a host that is out of service or in the middle of a turn.
#   * test_a_refusal_is_kept_within_the_reports_bounds -- a run id of 70 bytes and an order id of 65 are kept as their first 64, a
#     detail of 200 two-byte characters as its first 128, one whose 256th byte falls inside a three-byte character as the 255 bytes
#     before it; the report keeps every bound; an answer that is not a refusal leaves none kept. Catches a refusal over a bound, for
#     which the coordinator would drop the whole report, or one cut inside a character.
#   * test_a_refusal_kept_is_carried_in_the_report_until_an_answer_ends_it -- a report made `with_refusals` carries the refusal
#     the handle keeps in `refused`, with the run state beside it, and carries none once an answer ends it; a report made without
#     refusals never carries one. Catches a refusal not reported, or reported after the order was taken.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_json
from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_proto.agent_maintenance import (
    MaintainRefusal,
    MaintenanceKind,
    MaintenanceReport,
    MaintenanceRunState,
    MaintenanceStep,
)
from hostkeeper_steps._sys import join, mkdir_p, write_atomic
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.maintenance_record import Kind, MAINTENANCE_RECORD_FILE, MaintenanceRecord, RunStep
from hostkeeper_steps.maintenance_rig import kinds_of, record
from hostkeeper_steps.maintenance_store import MaintenanceStore

from hostkeeper_daemon_maintenance.collect_proto import new_report
from hostkeeper_daemon_maintenance.look_ports import LookAgain, MaintenanceSource
from hostkeeper_daemon_maintenance.report_bounds import check_report
from hostkeeper_daemon_maintenance.run_state import LastRefusal, RefusalText, RunReported, run_state

comptime LOOKED: UInt64 = 1_700_000_000
"""The time of the last look the fake facts report."""
comptime RUN: String = "run-1"
comptime ORDER: String = "order-1"


struct _Looks(Movable):
    var lock: SpinMutex
    var count: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.count = 0


struct Facts(MaintenanceSource, LookAgain, Copyable, Movable):
    """Facts that report a fixed look and count how often they are asked to look again. A handle: the test keeps a copy."""

    var _looks: ArcPointer[_Looks]

    def __init__(out self):
        self._looks = ArcPointer[_Looks](_Looks())

    def report(self) -> MaintenanceReport:
        return _facts_report()

    def look_again(self):
        self._looks[].lock.lock()
        self._looks[].count += 1
        self._looks[].lock.unlock()

    def looks(self) -> Int:
        self._looks[].lock.lock()
        var count = self._looks[].count
        self._looks[].lock.unlock()
        return count


def _facts_report() -> MaintenanceReport:
    """What the fake facts report, with no run."""
    var report = new_report()
    report.looked_unix = LOOKED
    return report^


def _with_run(var run: MaintenanceRunState) -> MaintenanceReport:
    """The facts' report with `run`."""
    var report = _facts_report()
    report.run = Optional[MaintenanceRunState](run^)
    return report^


def _json(report: MaintenanceReport) raises -> String:
    return encode_json(report)


def _kinds(*kinds: Int) -> List[MaintenanceKind]:
    var out = List[MaintenanceKind]()
    for kind in kinds:
        out.append(MaintenanceKind(kind))
    return out^


def _state(
    order_id: String, step: Int, var applied: List[MaintenanceKind], reason: String
) -> MaintenanceRunState:
    """The run state the report gives for `order_id`."""
    return MaintenanceRunState(RUN, order_id, MaintenanceStep(step), applied^, reason)


struct _Host(Movable):
    var state: String
    var facts: Facts
    var source: RunReported[Facts]

    def __init__(out self, name: String) raises:
        var base = scratch(test_tmpdir(), "dm_report_" + name)
        var state = join(base, "state")
        mkdir_p(state)
        mkdir_p(join(base, "maintenance"))
        var facts = Facts()
        self.source = RunReported[Facts](facts.copy(), state, List[MaintenanceKind]())
        self.facts = facts^
        self.state = state^

    def save(self, rec: MaintenanceRecord) raises:
        """Writes `rec` as the host's run record."""
        MaintenanceStore.beside(self.state).save(rec)


def _fresh(order_id: String, kinds: List[Kind]) raises -> MaintenanceRecord:
    """The record of a new turn of `order_id` of `kinds`: at `stage`, nothing launched."""
    var rec = record(kinds, List[String]())
    rec.order_id = order_id.copy()
    return rec^


def _done(order_id: String, kinds: List[Kind]) raises -> MaintenanceRecord:
    """The record of the turn of `order_id` that is done: every kind applied."""
    var rec = _fresh(order_id, kinds)
    rec.step = RunStep.done()
    for i in range(len(rec.kinds)):
        rec.kinds[i].applied = True
    return rec^


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def test_a_host_with_no_record_reports_the_facts_and_no_run() raises:
    var host = _Host("no_record")
    assert_equal(_json(host.source.report()), _json(_facts_report()))
    assert_false(Bool(_facts_report().run))
    assert_equal(host.facts.looks(), 0)


def test_a_record_that_does_not_read_leaves_the_run_out() raises:
    var host = _Host("corrupt")
    var text = String("not json")
    write_atomic(MaintenanceStore.beside(host.state).dir(), MAINTENANCE_RECORD_FILE, text.as_bytes())
    assert_equal(_json(host.source.report()), _json(_facts_report()))
    assert_equal(host.facts.looks(), 0)


def test_the_report_carries_the_run_state_of_the_record_at_every_report() raises:
    var host = _Host("run_state")
    var turn = _fresh(ORDER, kinds_of(Kind.linux()))
    host.save(turn)
    var waiting = _state(ORDER, MaintenanceStep.MAINTENANCE_STEP_WAITING, List[MaintenanceKind](), "")
    assert_equal(_json(_with_run(run_state(turn))), _json(_with_run(waiting.copy())))
    assert_equal(_json(host.source.report()), _json(_with_run(waiting^)))

    turn.running = True
    host.save(turn)
    var staging = _state(ORDER, MaintenanceStep.MAINTENANCE_STEP_STAGING, List[MaintenanceKind](), "")
    assert_equal(_json(host.source.report()), _json(_with_run(staging^)))
    assert_equal(host.facts.looks(), 0)


def test_a_done_turn_reports_the_kinds_it_applied_in_order() raises:
    var host = _Host("applied")
    host.save(_done(ORDER, kinds_of(Kind.reboot(), Kind.linux())))
    var expected = _state(
        ORDER,
        MaintenanceStep.MAINTENANCE_STEP_DONE,
        _kinds(MaintenanceKind.MAINTENANCE_KIND_LINUX, MaintenanceKind.MAINTENANCE_KIND_REBOOT),
        "",
    )
    assert_equal(_json(host.source.report()), _json(_with_run(expected^)))


def test_the_facts_look_again_once_per_ended_turn() raises:
    var host = _Host("look_done")
    host.save(_done(ORDER, kinds_of(Kind.linux())))
    var first = _state(
        ORDER, MaintenanceStep.MAINTENANCE_STEP_DONE, _kinds(MaintenanceKind.MAINTENANCE_KIND_LINUX), ""
    )
    var want_first = _json(_with_run(first^))
    assert_equal(_json(host.source.report()), want_first)
    assert_equal(host.facts.looks(), 1)
    assert_equal(_json(host.source.report()), want_first)
    assert_equal(host.facts.looks(), 1)

    host.save(_done("order-2", kinds_of(Kind.linux())))
    var second = _state(
        "order-2", MaintenanceStep.MAINTENANCE_STEP_DONE, _kinds(MaintenanceKind.MAINTENANCE_KIND_LINUX), ""
    )
    var want_second = _json(_with_run(second^))
    assert_equal(_json(host.source.report()), want_second)
    assert_equal(host.facts.looks(), 2)
    assert_equal(_json(host.source.report()), want_second)
    assert_equal(host.facts.looks(), 2)


def test_a_deferred_turn_reports_its_reason_and_asks_for_one_look() raises:
    var host = _Host("look_deferred")
    var turn = _done(ORDER, kinds_of(Kind.linux()))
    for i in range(len(turn.kinds)):
        turn.kinds[i].applied = False
    turn.deferred = Optional[String]("stage: exit 75, disk_full: no room for the download")
    host.save(turn)
    var expected = _json(
        _with_run(
            _state(
                ORDER,
                MaintenanceStep.MAINTENANCE_STEP_DEFERRED,
                List[MaintenanceKind](),
                "stage: exit 75, disk_full: no room for the download",
            )
        )
    )
    assert_equal(_json(host.source.report()), expected)
    assert_equal(_json(host.source.report()), expected)
    assert_equal(host.facts.looks(), 1)


def test_a_turn_that_has_not_ended_or_that_halted_asks_for_no_look() raises:
    var host = _Host("no_look")
    var turn = _fresh(ORDER, kinds_of(Kind.linux()))
    host.save(turn)
    _ = host.source.report()
    turn.running = True
    host.save(turn)
    _ = host.source.report()
    turn.running = False
    turn.halted = Optional[String]("apply linux: exit 1")
    host.save(turn)
    var halted = _json(
        _with_run(
            _state(ORDER, MaintenanceStep.MAINTENANCE_STEP_HALTED, List[MaintenanceKind](), "apply linux: exit 1")
        )
    )
    assert_equal(_json(host.source.report()), halted)
    assert_equal(_json(host.source.report()), halted)
    assert_equal(host.facts.looks(), 0)


def test_a_refusal_is_kept_within_the_reports_bounds() raises:
    var refusals = LastRefusal()
    var wide = _rep("é", 200)
    refusals.answered(_rep("r", 70), _rep("o", 65), 3, Optional[RefusalText](RefusalText("busy", wide)))
    var kept = refusals.last().value().copy()
    assert_equal(kept.run_id, _rep("r", 64))
    assert_equal(kept.order_id, _rep("o", 64))
    assert_equal(kept.order_try, UInt64(3))
    assert_equal(kept.refusal, "busy")
    assert_equal(kept.detail, _rep("é", 128))
    var report = new_report()
    report.refused = Optional[MaintainRefusal](kept^)
    check_report(report)

    var odd = _rep("a", 255) + "€"
    refusals.answered(RUN, ORDER, 1, Optional[RefusalText](RefusalText("busy", odd)))
    assert_equal(refusals.last().value().detail, _rep("a", 255))
    refusals.answered(RUN, ORDER, 1, Optional[RefusalText]())
    assert_false(Bool(refusals.last()))


def test_a_refusal_kept_is_carried_in_the_report_until_an_answer_ends_it() raises:
    var host = _Host("refusal")
    var refusals = LastRefusal()
    var with_refusals = RunReported[Facts](Facts(), host.state, List[MaintenanceKind]()).with_refusals(refusals)
    assert_false(Bool(with_refusals.report().refused))
    assert_false(Bool(host.source.report().refused))

    var why = String("the maintenance turn of order order-1 runs on this host")
    refusals.answered(RUN, "order-9", 2, Optional[RefusalText](RefusalText("busy", why)))
    host.save(_done(ORDER, kinds_of(Kind.linux())))
    var report = with_refusals.report()
    assert_true(Bool(report.refused))
    assert_equal(report.refused.value().order_id, "order-9")
    assert_equal(report.refused.value().order_try, UInt64(2))
    assert_equal(report.refused.value().refusal, "busy")
    assert_equal(report.refused.value().detail, why)
    assert_true(Bool(report.run))
    assert_equal(report.run.value().order_id, ORDER)
    assert_equal(report.looked_unix, LOOKED)
    check_report(report)
    assert_false(Bool(host.source.report().refused), "a report made without refusals carries none")

    refusals.answered(RUN, "order-9", 3, Optional[RefusalText]())
    assert_false(Bool(with_refusals.report().refused))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
