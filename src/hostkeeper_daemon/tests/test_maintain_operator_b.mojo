# =============================================================================
# test_maintain_operator_b.mojo -- an operator's `RETRY` and `PUT_BACK` of a halted turn through `Daemon.order`, second half: a
# put back whose resume fails, an action delivered twice, and every refusal.
# =============================================================================
#
# The port of the last nine tests of crates/hostkeeper-daemon/tests/maintain_operator.rs (the first nine are
# test_maintain_operator_a.mojo), on a host whose `alpha` and `beta` both drain:
#   * test_a_put_back_whose_resume_fails_halts_again: `beta`'s `resume` exits 1, so the turn halts again with that reason and
#     `alpha` is not resumed. Catches a put back whose `resume` fails being carried past.
#   * test_an_action_delivered_twice_acts_once: the second delivery of RETRY try 2, and of PUT_BACK try 2, answers the end of the
#     first (`resent`), launches nothing and leaves the record. Catches an action delivered twice that acts twice.
#   * test_a_resent_retry_that_halted_again_answers_the_halt: the second delivery of the RETRY that halted again answers that halt
#     (`resent`) and launches nothing. Catches a retry that fails again being retried by its own resend.
#   * test_a_retry_or_a_put_back_of_a_turn_that_is_not_halted_is_refused: with no record, with a turn done, with another order and
#     with another run under the same order id, each is `not_halted` with its words; nothing launched, the record as it was. Catches
#     a retry or a put back taken where no halted turn of its order stands.
#   * test_a_retry_of_a_turn_that_waits_for_its_reboot_is_refused: RETRY while the turn waits for its reboot is `not_halted` naming
#     the wait. Catches a retry taken while the turn waits.
#   * test_an_action_under_an_older_try_is_refused_stale: after RETRY try 3 halted again, PUT_BACK try 2 is `stale_try`. Catches an
#     action under an older try than the record's taken as new.
#   * test_an_action_under_the_records_own_try_is_a_resend: RETRY try 1 on the turn that halted under try 1 answers the halt
#     (`resent`) and launches nothing. Catches a retry under the try of the halted order taken as a retry.
#   * test_a_retry_whose_record_cannot_be_written_runs_nothing: the first write of the lifted halt fails, so `store_failed` with
#     `stopped at BeforeWrite(1)`, nothing launched, the record still the halt under try 1. Catches a retry that runs a step before
#     the record says so.
#   * test_the_refusal_of_a_turn_that_is_not_halted_is_reported_not_halted: the token is `not_halted`. Catches the refusal reported
#     under another token than the one the coordinator reads.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import MaintainAction
from hostkeeper_steps.record_store import CrashPoint

from hostkeeper_daemon_maintenance.hook_params import Kind as HookKind
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import halted, halted_resent, succeeded, succeeded_resent
from hostkeeper_daemon.testing_launcher_maintain import during_additive_reboot_on_cutover, launched
from hostkeeper_daemon.testing_maintain import (
    HOOK,
    ORDER,
    RUN,
    acting,
    assert_no_record,
    assert_record,
    halt_turn,
    host,
    launched_after,
    linux_kinds,
    maintain,
    order_of,
    record,
    stop_at,
    strings,
    terms,
)


def _retry(order_try: UInt64) -> Order:
    return acting(MaintainAction(MaintainAction.MAINTAIN_ACTION_RETRY), order_try)


def _put_back(order_try: UInt64) -> Order:
    return acting(MaintainAction(MaintainAction.MAINTAIN_ACTION_PUT_BACK), order_try)


def _refused(refusal: Refusal, detail: String) -> Reply:
    return Reply.refused(refusal, detail)


# Proves that when `beta`'s `resume` exits 1 under a put back, the turn halts again with that reason and `alpha` is not resumed.
# Catches a put back whose `resume` fails being carried past.
def test_a_put_back_whose_resume_fails_halts_again() raises:
    var rig = host("maintain-operator-put-back-fails")
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    rig.launcher.additive_codes("beta", [1])
    var before = len(launched(rig.launcher))
    assert_equal(rig.daemon().order(_put_back(2)), halted("resume beta: exit 1"))
    assert_equal(launched_after(rig, before), strings("beta resume"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the second delivery of RETRY try 2, and of PUT_BACK try 2, answers the end of the first (`resent`), launches nothing more
# and leaves the record as it was. Catches an action delivered twice that acts twice.
def test_an_action_delivered_twice_acts_once() raises:
    var labels = strings("maintain-operator-twice-retry", "maintain-operator-twice-put-back")
    for i in range(2):
        var rig = host(labels[i])
        _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
        var daemon = rig.daemon()
        var order = _retry(2) if i == 0 else _put_back(2)
        assert_equal(daemon.order(order), succeeded(), labels[i])
        var ran = launched(rig.launcher)
        var held = record(rig).value().copy()
        assert_equal(daemon.order(order), succeeded_resent(), labels[i])
        assert_equal(launched(rig.launcher), ran, labels[i])
        assert_record(rig, held, labels[i])
        _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the second delivery of the RETRY try 2 that halted again answers that halt (`resent`) and launches nothing. Catches a retry
# that fails again being retried by its own resend.
def test_a_resent_retry_that_halted_again_answers_the_halt() raises:
    var rig = host("maintain-operator-twice-halted")
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    rig.launcher.additive_codes(HOOK, [2])
    var daemon = rig.daemon()
    assert_equal(daemon.order(_retry(2)), halted("apply linux: exit 2"))
    var ran = launched(rig.launcher)
    assert_equal(daemon.order(_retry(2)), halted_resent("apply linux: exit 2"))
    assert_equal(launched(rig.launcher), ran)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a retry or a put back is refused `not_halted`, nothing launched and the record left as it was: with no record; with the
# record of a turn that ended done; with the record of another order; with the record of another run under the same order id.
# Catches a retry or a put back taken where no halted turn of its order stands.
def test_a_retry_or_a_put_back_of_a_turn_that_is_not_halted_is_refused() raises:
    var rig = host("maintain-operator-not-halted")
    var daemon = rig.daemon()
    var none = "no maintenance turn is held on this host"
    assert_equal(daemon.order(_retry(2)), _refused(Refusal.NOT_HALTED, none))
    assert_equal(daemon.order(_put_back(2)), _refused(Refusal.NOT_HALTED, none))
    assert_equal(len(launched(rig.launcher)), 0)
    assert_no_record(rig)

    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    var ran = launched(rig.launcher)
    var held = record(rig).value().copy()
    var other_run = terms(linux_kinds(), Optional[UInt64]())
    other_run.run_id = "run-2"
    other_run.action = MaintainAction(MaintainAction.MAINTAIN_ACTION_RETRY)
    var other_order = terms(linux_kinds(), Optional[UInt64]())
    other_order.action = MaintainAction(MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    var done = "the maintenance turn of order " + String(ORDER) + " (run " + String(RUN) + ") stands at done, and is not halted"
    var orders = List[Order]()
    var details = List[String]()
    orders.append(_retry(2))
    details.append(done)
    orders.append(_put_back(2))
    details.append(done)
    orders.append(order_of("order-2", 2, other_order^))
    details.append(
        "the maintenance record holds order " + String(ORDER) + " of run " + String(RUN) + ", not order order-2 of run " + String(RUN)
    )
    orders.append(order_of(String(ORDER), 2, other_run^))
    details.append(
        "the maintenance record holds order " + String(ORDER) + " of run " + String(RUN) + ", not order " + String(ORDER) + " of run run-2"
    )
    for i in range(len(orders)):
        assert_equal(daemon.order(orders[i]), _refused(Refusal.NOT_HALTED, details[i]), details[i])
    assert_equal(launched(rig.launcher), ran)
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves RETRY try 2 while the turn waits for its reboot is refused `not_halted` naming the wait, with nothing run and the record
# as it was. Catches a retry taken while the turn waits for its reboot.
def test_a_retry_of_a_turn_that_waits_for_its_reboot_is_refused() raises:
    var rig = host("maintain-operator-not-halted-waiting")
    during_additive_reboot_on_cutover(rig.launcher, rig.clock, HookKind.linux())
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), Reply.running())
    var ran = launched(rig.launcher)
    var held = record(rig).value().copy()
    assert_equal(
        daemon.order(_retry(2)),
        _refused(
            Refusal.NOT_HALTED,
            "the maintenance turn of order "
            + String(ORDER)
            + " (run "
            + String(RUN)
            + ") stands at wait for the reboot of linux, and is not halted",
        ),
    )
    assert_equal(launched(rig.launcher), ran)
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that after RETRY try 3 halted again, a PUT_BACK try 2 is refused `stale_try` and nothing runs. Catches an action under an
# older try than the record's taken as new.
def test_an_action_under_an_older_try_is_refused_stale() raises:
    var rig = host("maintain-operator-stale")
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    rig.launcher.additive_codes(HOOK, [1])
    var daemon = rig.daemon()
    assert_equal(daemon.order(_retry(3)), halted("apply linux: exit 1"))
    var ran = launched(rig.launcher)
    assert_equal(
        daemon.order(_put_back(2)),
        _refused(
            Refusal.STALE_TRY,
            "order " + String(ORDER) + " try 2 is older than try 3, which the maintenance record holds",
        ),
    )
    assert_equal(launched(rig.launcher), ran)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves RETRY try 1 on the turn that halted under try 1 is a resend of that order: it answers the halt (`resent`) and launches
# nothing. Catches a retry under the try of the halted order taken as a retry.
def test_an_action_under_the_records_own_try_is_a_resend() raises:
    var rig = host("maintain-operator-same-try")
    _ = halt_turn(rig, [0, 1], "apply linux: exit 1")
    var ran = launched(rig.launcher)
    assert_equal(rig.daemon().order(_retry(1)), halted_resent("apply linux: exit 1"))
    assert_equal(launched(rig.launcher), ran)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that when the first write of the lifted halt fails, the retry is refused `store_failed` (`stopped at BeforeWrite(1)`),
# nothing is launched and the record still holds the halt under try 1. Catches a retry that runs a step before the record says so.
def test_a_retry_whose_record_cannot_be_written_runs_nothing() raises:
    var rig = host("maintain-operator-store-failed")
    var held = halt_turn(rig, [0, 1], "apply linux: exit 1")
    var ran = launched(rig.launcher)
    var reply = rig.daemon().with_maintenance_crash_gate(stop_at(CrashPoint.before_write(1))).order(_retry(2))
    assert_equal(reply, _refused(Refusal.STORE_FAILED, "stopped at BeforeWrite(1)"))
    assert_equal(launched(rig.launcher), ran)
    assert_record(rig, held)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the refusal of a turn that is not halted is reported under the token `not_halted`, the one the coordinator reads. Catches
# the refusal reported under another token.
def test_the_refusal_of_a_turn_that_is_not_halted_is_reported_not_halted() raises:
    assert_equal(Refusal.NOT_HALTED.token(), "not_halted")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
