# =============================================================================
# test_builtin.mojo -- built-in steps (`UpdateOrder.builtin_steps`): every step ends at once as a hook that exits 0 and prints
# nothing, through the runner's own path, and nothing is launched.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/builtin.rs: its one test is here. The runner of the rig has the built-in port of
# `NoBuiltin`, which gives `BUILTIN_EXIT` (`launcher.builtin_exit`), as the runner of the Rust rig has none set.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step, Verdict, VerdictKind

from hostkeeper_steps.fakes import FAIL
from hostkeeper_steps.launcher import builtin_exit
from hostkeeper_steps.record import State
from hostkeeper_steps.rig import Rig, check_finished, ok_finished, say


# Proves built-in steps launch nothing and end as a hook that exits 0: an update whose steps are built in, with a launcher that
# would fail every step, launches nothing, is `Succeeded` with its record finished at `cleanup` and the verify window stamped, as
# the same update with a hook that exits 0 is; with the steps not built in, the same launcher runs `prepare` and the update fails.
# Catches built-in steps that launch the hook anyway, end otherwise than a hook that exits 0 and prints nothing, or skip the
# runner's own path (the switch, the record of each step).
def test_builtin_steps_launch_nothing_and_end_as_a_hook_that_exits_zero() raises:
    var done = builtin_exit()
    assert_equal(done.code.value(), 0)
    assert_false(Bool(done.last_line))
    assert_equal(len(done.stderr_tail), 0)
    var rig = Rig.new(test_tmpdir(), "builtin_steps")
    if rig.place_is_open():
        return
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    steps.append(Step.CLEANUP)
    for i in range(len(steps)):
        say(rig.fake, steps[i], FAIL())
    var order = rig.order()
    order.builtin_steps = True
    check_finished(rig.runner().run(order), ok_finished())
    assert_equal(len(rig.fake.events()), 0)
    var rec = rig.record()
    assert_true(rec.step == Step.CLEANUP)
    assert_true(rec.state.kind == State.FINISHED)
    assert_true(rec.state.verdict.kind == VerdictKind.SUCCEEDED)
    assert_true(Bool(rec.progress.verify_started))

    # The same update with the hook run launches it, and fails as the launcher says.
    var rig2 = Rig.new(test_tmpdir(), "builtin_steps_off")
    say(rig2.fake, Step.PREPARE, FAIL())
    var finished = rig2.runner().run(rig2.order())
    assert_true(finished.verdict.kind == VerdictKind.FAILED)
    assert_true(rig2.fake.steps()[0] == Step.PREPARE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
