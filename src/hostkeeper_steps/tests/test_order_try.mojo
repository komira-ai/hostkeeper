# =============================================================================
# test_order_try.mojo -- the try of an order as the runner reads a finished record: the same try of the same update is answered
# from the record, another try of it is a new order.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/order_try.rs: its one test is here. It reads no fixture (the record of an update
# before the try existed, golden/before-order-try, is read by `test_record_fixtures`).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps.fakes import FAIL
from hostkeeper_steps.rig import Rig, check_finished, expect_steps, fin, say, strings_text, units_of


# Proves the same try of an update that ended is answered from the record and runs nothing, and the next try runs the update
# again, in the next generation, to its own verdict: a first install that failed is answered `Failed` twice with one `prepare` and
# one `rollback` run, and try 2 runs `prepare`, `cutover`, `verify` and `cleanup`, `prepare` in the unit of generation 2. Catches
# a new try of an update that ended being answered with the old verdict (a first install that failed could then never be
# installed again), and a resend of the same try run twice.
def test_another_try_of_an_update_that_ended_runs_again() raises:
    var rig = Rig.new(test_tmpdir(), "try_again")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    var order = rig.order()
    order.order_try = Optional[UInt64](1)
    var failed = fin(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    check_finished(rig.runner().run(order), failed)
    check_finished(rig.runner().run(order), failed)
    expect_steps(rig.fake, "prepare rollback")

    order.order_try = Optional[UInt64](2)
    var ok = rig.runner().run(order)
    assert_true(ok.verdict == Verdict.succeeded(False))
    expect_steps(rig.fake, "prepare rollback prepare cutover verify cleanup")
    var units = units_of(rig.fake.runs())
    assert_equal(units[2], "updater-svc-prepare-2")
    assert_equal(strings_text(units), "updater-svc-prepare-1|updater-svc-rollback-1|updater-svc-prepare-2|updater-svc-cutover-2|updater-svc-verify-2|updater-svc-cleanup-2")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
