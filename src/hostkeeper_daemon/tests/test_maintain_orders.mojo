# =============================================================================
# test_maintain_orders.mojo -- the intake of the `maintain` order (docs/design/maintenance-updates.md, sections 5.1 to 5.4): an
# order is started once however often it is delivered, a second turn is refused while one holds the host or a package step is
# unfinished, an order that breaks its grammar, a record that does not read and a release that cannot be read are each refused with
# nothing launched.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/maintain_orders.rs, all 11 of its tests:
#   * test_the_same_order_delivered_twice_runs_once: the second delivery of a done turn answers the end of the first (`resent`),
#     launches nothing more and leaves the record. Catches an order delivered twice that runs twice.
#   * test_a_higher_try_of_a_done_order_answers_from_the_record: a higher try of the same order answers from the record, launches
#     nothing and does not take the new try into the record. Catches a retry of the order, under a higher try, that starts the turn
#     again.
#   * test_a_lower_try_than_the_record_holds_is_refused_stale: try 1 under a record of try 2 is `stale_try` naming both tries.
#     Catches a delivery of an older try that is acted on.
#   * test_a_resend_while_the_turn_runs_answers_running: with the host's sequencer held for the order, its resend answers `Running`
#     and launches nothing. Catches a resend of a running turn that starts a second one.
#   * test_another_order_while_a_turn_runs_is_refused_busy: with the sequencer held for another order, the order is `busy` naming
#     that order, nothing launched, no record. Catches a second order that runs beside a turn.
#   * test_a_held_service_lock_refuses_the_turn: `alpha`'s lock is held, so `busy` naming the service and who holds it. Catches a
#     turn started over a package step under way.
#   * test_an_unfinished_step_record_refuses_the_turn: a pending step record of `web` is `busy` naming the service. Catches a turn
#     started over an update that did not finish.
#   * test_another_order_while_a_turn_waits_for_a_reboot_is_refused_busy: a turn that waits for its reboot refuses `order-2` as
#     `busy` naming the order, its run and the wait. Catches a second turn started while the first waits for its reboot.
#   * test_an_order_that_breaks_its_grammar_is_refused_before_anything_runs: eight orders, each `invalid_order` naming its field and
#     rule, with nothing launched and no record. Catches an order whose fields are not checked before anything runs.
#   * test_a_record_that_does_not_read_refuses_the_order_and_is_left_as_it_is: garbage is `record_unreadable`, schema 2
#     `record_newer`; neither is written over. Catches an order started over a record that does not read.
#   * test_a_release_that_no_longer_matches_its_seal_refuses_the_turn: `alpha`'s tree changed after the seal, so
#     `release_unreadable` naming `alpha`, with nothing launched. Catches a draining service passed over when its release cannot
#     be read.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * the guard of the host's sequencer and of a service's lock are ended by hand, as the last statement that uses them
#     (`RunHold.release`, `ServiceGuard.release`): Mojo destroys a value after its last use.
#   * the Rust reads the refusal and the detail of a `Reply` by a pattern; here by `Reply.refusal()` and `Reply.detail`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind
from hostkeeper_steps._sys import join, mkdir_p, read_text, write_private
from hostkeeper_steps.maintenance_record import MAINTENANCE_RECORD_FILE
from hostkeeper_steps.record_store import RecordStore
from hostkeeper_steps.record import State

from hostkeeper_daemon_maintenance.hook_params import Kind as HookKind
from hostkeeper_daemon.locks import Holder
from hostkeeper_daemon.order_types import ACTION_RULE, KINDS_RULE, NO_TRY, ORDER_ID_RULE, RUN_ID_RULE
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name, succeeded, succeeded_resent
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import during_additive_reboot_on_cutover, launched
from hostkeeper_daemon.testing_maintain import (
    ORDER,
    RUN,
    assert_no_record,
    assert_record,
    draining,
    kinds_of,
    linux_kinds,
    maintain,
    order_of,
    plain,
    record,
    step_record,
    strings,
    terms,
)
from hostkeeper_daemon.testing_rig import PlainRig


def _hook_steps() -> List[String]:
    """The three steps of the maintenance hook, launched in this order for a turn of no services."""
    return strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper verify")


def _refused(refusal: Refusal, detail: String) -> Reply:
    return Reply.refused(refusal, detail)


# Proves the second delivery of an order whose turn is done answers the end of the first (`resent`), launches nothing more and
# leaves the record as it was. Catches an order delivered twice that runs twice.
def test_the_same_order_delivered_twice_runs_once() raises:
    var rig = PlainRig.new("maintain-twice", NoHook())
    var daemon = rig.daemon()
    var order = maintain(linux_kinds())
    assert_equal(daemon.order(order), succeeded())
    assert_equal(launched(rig.launcher), _hook_steps())
    var held = record(rig).value().copy()
    assert_equal(daemon.order(order), succeeded_resent())
    assert_equal(launched(rig.launcher), _hook_steps())
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a higher try of the order whose turn is done answers from the record (`resent`), launches nothing and does not take the
# new try into the record. Catches a retry of the order, under a higher try, that starts the turn again.
def test_a_higher_try_of_a_done_order_answers_from_the_record() raises:
    var rig = PlainRig.new("maintain-higher-try", NoHook())
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    var held = record(rig).value().copy()
    var again = order_of(String(ORDER), 3, terms(linux_kinds(), Optional[UInt64]()))
    assert_equal(daemon.order(again), succeeded_resent())
    assert_equal(launched(rig.launcher), _hook_steps())
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with try 2 in the record the order of try 1 is refused `stale_try` naming both tries, launches nothing and leaves the
# record. Catches a delivery of an older try that is acted on.
def test_a_lower_try_than_the_record_holds_is_refused_stale() raises:
    var rig = PlainRig.new("maintain-stale-try", NoHook())
    var daemon = rig.daemon()
    var second = order_of(String(ORDER), 2, terms(linux_kinds(), Optional[UInt64]()))
    assert_equal(daemon.order(second), succeeded())
    var held = record(rig).value().copy()
    assert_equal(held.order_try, UInt64(2))
    var reply = daemon.order(maintain(linux_kinds()))
    assert_equal(
        reply,
        _refused(Refusal.STALE_TRY, "order order-1 try 1 is older than try 2, which the maintenance record holds"),
    )
    assert_equal(launched(rig.launcher), _hook_steps())
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with the host's sequencer held for the order, its resend answers `Running` and launches nothing. Catches a resend of
# an order whose turn a sequencer runs now that starts a second one.
def test_a_resend_while_the_turn_runs_answers_running() raises:
    var rig = PlainRig.new("maintain-resend-running", NoHook())
    var daemon = rig.daemon()
    var hold = daemon.ctx.maintenance.hold(String(ORDER))
    var reply = daemon.order(maintain(linux_kinds()))
    hold^.release()
    assert_equal(reply, Reply.running())
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with the sequencer held for `other-order`, the order is refused `busy` naming that order, launches nothing and writes
# no record. Catches a second order that runs beside a turn.
def test_another_order_while_a_turn_runs_is_refused_busy() raises:
    var rig = PlainRig.new("maintain-other-running", NoHook())
    var daemon = rig.daemon()
    var hold = daemon.ctx.maintenance.hold(String("other-order"))
    var reply = daemon.order(maintain(linux_kinds()))
    hold^.release()
    assert_equal(reply, _refused(Refusal.BUSY, "the maintenance turn of order other-order runs on this host"))
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with `alpha`'s lock held the order is refused `busy` naming the service and who holds it, with nothing launched and
# no record. Catches a turn started over a package step under way.
def test_a_held_service_lock_refuses_the_turn() raises:
    var rig = PlainRig.new("maintain-locked", NoHook())
    plain(rig, "alpha", "1.0.0")
    var daemon = rig.daemon()
    var guard = daemon.ctx.locks.take_for(name("alpha"), Holder.clear_record())
    var reply = daemon.order(maintain(linux_kinds()))
    guard^.release()
    assert_equal(reply, _refused(Refusal.BUSY, "alpha is locked by a `clear_record`"))
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that a step record of `web` that is still pending refuses the order `busy` naming the service, with nothing launched and no
# record. Catches a turn started over an update that did not finish.
def test_an_unfinished_step_record_refuses_the_turn() raises:
    var rig = PlainRig.new("maintain-unfinished", NoHook())
    var dir = join(rig.state, "web")
    mkdir_p(dir)
    RecordStore(dir).save(step_record(dir, State.pending()))
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), _refused(Refusal.BUSY, "a package step of web is unfinished"))
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with the record of `order-1` waiting for the reboot of `linux`, `order-2` is refused `busy` naming that order, its run
# and what it waits for, and launches nothing more. Catches a second turn started while the first waits for its reboot.
def test_another_order_while_a_turn_waits_for_a_reboot_is_refused_busy() raises:
    var rig = PlainRig.new("maintain-waiting", NoHook())
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.linux())
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), Reply.running())
    var waiting = launched(rig.launcher)
    assert_equal(waiting, strings("hostkeeper prepare", "hostkeeper cutover"))
    var held = record(rig).value().copy()
    var other = order_of("order-2", 1, terms(linux_kinds(), Optional[UInt64]()))
    assert_equal(
        daemon.order(other),
        _refused(
            Refusal.BUSY,
            "the maintenance turn of order "
            + String(ORDER)
            + " (run "
            + String(RUN)
            + ") stands at wait for the reboot of linux",
        ),
    )
    assert_equal(launched(rig.launcher), waiting)
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves each of eight orders is refused `invalid_order` naming the field and its rule (an action unspecified or of no known value,
# a run id that is empty, kinds that are none, unspecified or repeated, an order id of 65 bytes, a try of 0), with nothing launched
# and no record. Catches an order whose fields are not checked before anything runs.
def test_an_order_that_breaks_its_grammar_is_refused_before_anything_runs() raises:
    var rig = PlainRig.new("maintain-grammar", NoHook())
    var daemon = rig.daemon()
    var linux = MaintenanceKind.MAINTENANCE_KIND_LINUX
    var orders = List[Order]()
    var details = List[String]()
    var action_rule = "the order's maintain.action " + String(ACTION_RULE)
    var kinds_rule = "the order's maintain.kinds " + String(KINDS_RULE)

    var unspecified = terms(linux_kinds(), Optional[UInt64]())
    unspecified.action = MaintainAction(MaintainAction.MAINTAIN_ACTION_UNSPECIFIED)
    orders.append(order_of(String(ORDER), 1, unspecified^))
    details.append(action_rule)

    var unknown = terms(linux_kinds(), Optional[UInt64]())
    unknown.action = MaintainAction(4)
    orders.append(order_of(String(ORDER), 1, unknown^))
    details.append(action_rule)

    var no_run_id = terms(linux_kinds(), Optional[UInt64]())
    no_run_id.run_id = String()
    orders.append(order_of(String(ORDER), 1, no_run_id^))
    details.append("the order's maintain.run_id " + String(RUN_ID_RULE))

    orders.append(maintain(kinds_of()))
    details.append(kinds_rule)

    orders.append(maintain(kinds_of(MaintenanceKind.MAINTENANCE_KIND_UNSPECIFIED)))
    details.append(kinds_rule)

    orders.append(maintain(kinds_of(linux, linux)))
    details.append(kinds_rule)

    var long_id = String()
    for _ in range(65):
        long_id += "x"
    orders.append(order_of(long_id, 1, terms(linux_kinds(), Optional[UInt64]())))
    details.append("the order's order_id " + String(ORDER_ID_RULE))

    orders.append(order_of(String(ORDER), 0, terms(linux_kinds(), Optional[UInt64]())))
    details.append("the order's try " + String(NO_TRY))

    for i in range(len(orders)):
        assert_equal(daemon.order(orders[i]), _refused(Refusal.INVALID_ORDER, details[i]), details[i])
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves garbage in the record file is refused `record_unreadable` (the detail starting `the maintenance record is not readable: `)
# and a record of schema 2 `record_newer`; neither file is written over and nothing is launched. Catches an order started over a
# record that does not read.
def test_a_record_that_does_not_read_refuses_the_order_and_is_left_as_it_is() raises:
    var rig = PlainRig.new("maintain-record-unreadable", NoHook())
    var dir = rig.maintenance_dir()
    var file = join(dir, String(MAINTENANCE_RECORD_FILE))
    mkdir_p(dir)
    var daemon = rig.daemon()
    var order = maintain(linux_kinds())

    write_private(file, String("not json at all").as_bytes())
    var reply = daemon.order(order)
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.RECORD_UNREADABLE), String(reply))
    assert_true(reply.detail.startswith("the maintenance record is not readable: "), reply.detail)
    assert_equal(read_text(file), "not json at all")

    var newer = String('{"schema":2,"run_id":"run-9"}')
    write_private(file, newer.as_bytes())
    assert_equal(
        daemon.order(order),
        _refused(
            Refusal.RECORD_NEWER,
            "the maintenance record has schema 2, of a newer hostkeeper; it is left as it is",
        ),
    )
    assert_equal(read_text(file), newer)
    assert_equal(len(launched(rig.launcher)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when `alpha`'s tree no longer matches its seal the order is refused `release_unreadable` naming `alpha` (the detail
# ending `is not the tree its seal names`), with nothing launched (no service is left serving while the host updates) and no
# record. Catches a draining service passed over when its release cannot be read.
def test_a_release_that_no_longer_matches_its_seal_refuses_the_turn() raises:
    var rig = PlainRig.new("maintain-release-unreadable", NoHook())
    draining(rig, "alpha", "1.0.0")
    write_private(join(rig.packages_dir, "alpha/1.0.0/tree/extra"), String("added after the seal").as_bytes())
    var daemon = rig.daemon()
    var reply = daemon.order(maintain(linux_kinds()))
    assert_true(reply.kind == Reply.REFUSED, String(reply))
    assert_true(reply.refusal() == Optional[Refusal](Refusal.RELEASE_UNREADABLE), String(reply))
    assert_true(reply.detail.startswith("alpha: "), String(reply))
    assert_true(reply.detail.endswith("is not the tree its seal names"), String(reply))
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
