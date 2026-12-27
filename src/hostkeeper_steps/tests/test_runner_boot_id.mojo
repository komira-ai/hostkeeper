# =============================================================================
# test_runner_boot_id.mojo -- the runner's windows on a clock whose boot id cannot be read.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/runner_boot_id.rs, every test of it. A stamp of an unknown boot measures no elapsed
# time (`Stamp.elapsed_secs`), so the runner begins such a window again once, when it first meets it, and measures it from then
# on the monotonic clock of its own process; the verify window and the promotion ceiling still close.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps.fakes import DEFER, PENDING
from hostkeeper_steps.order import REASON_VERIFY_DEADLINE, WATCH_POLL_SECS
from hostkeeper_steps.rig import Rig, check_finished, expect_slept, fin_why, failed, say_n, steps_text


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "rbi_" + name)


def _verify_bounds(rig: Rig) -> String:
    """The bounds, in seconds and separated by a space, of each run of `verify` the fake launcher saw."""
    var out = String()
    var runs = rig.fake.runs()
    for i in range(len(runs)):
        if runs[i].step == Step.VERIFY:
            if out.byte_length() > 0:
                out += " "
            out += String(runs[i].bound.secs)
    return out^


# Proves a verify window closes while the boot id cannot be read: a `verify` that keeps deferring past `verify_deadline_secs` on
# such a clock is followed by `rollback`, each run bounded by what the window has left, as on a clock that names its boot, with
# the reason of a window that ended on deferrals that gave none. Catches a verify window that never closes while the boot id
# cannot be read (every read of it would begin the window again).
def test_a_verify_window_closes_while_the_boot_id_cannot_be_read() raises:
    var rig = _rig("window")
    if rig.place_is_open():
        return
    rig.clock.reboot("")
    var order = rig.order()
    order.bounds.verify_deadline_secs = 250
    say_n(rig.fake, Step.VERIFY, DEFER(), 8)
    var got = rig.runner().run(order)
    check_finished(got, fin_why(Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE), String(REASON_VERIFY_DEADLINE)))
    assert_equal(_verify_bounds(rig), "250 150 50")
    var steps = rig.fake.steps()
    assert_true(steps[len(steps) - 1] == Step.ROLLBACK)
    expect_slept(rig.clock, "100 100")


# Proves the promotion ceiling ends the watch while the boot id cannot be read: a post-success watcher whose `verify` stays
# pending ends as `Failed(after_commit)`, with no `rollback`, after the same polls (4 of 30 seconds) as on a clock that names its
# boot. Catches a post-success watcher that runs forever while the boot id cannot be read.
def test_the_promotion_ceiling_ends_the_watch_while_the_boot_id_cannot_be_read() raises:
    var rig = _rig("ceiling")
    if rig.place_is_open():
        return
    rig.clock.reboot("")
    var order = rig.order()
    order.bounds.promotion_ceiling_secs = 100
    say_n(rig.fake, Step.VERIFY, PENDING(), 10)
    var got = rig.runner().run(order)
    check_finished(got, failed(Phase.AFTER_COMMIT, Class.RELEASE))
    assert_false("rollback" in steps_text(rig.fake.steps()))
    var poll = String(WATCH_POLL_SECS)
    expect_slept(rig.clock, poll + " " + poll + " " + poll + " " + poll)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
