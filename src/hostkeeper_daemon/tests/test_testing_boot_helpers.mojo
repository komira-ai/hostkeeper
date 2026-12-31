# =============================================================================
# test_testing_boot_helpers.mojo -- the checks and set-ups of testing_boot.mojo say what is wrong when a test misuses them.
# =============================================================================
#
# Not a port of a Rust test: testing_boot.mojo is the harness the start pass's tests share (the helpers at the head of
# crates/hostkeeper-daemon/tests/boot.rs), and a check of it that fails is a test of the daemon that fails. Each failing arm of
# a check or of a set-up is run here by a call that misuses it, and its text is asserted whole, so that a failure of a test of the
# start pass names what differed. The passing arms are run by test_boot_a.mojo, test_boot_b.mojo and the other tests of the start.
# Not ported: nothing; there is no Rust test to port.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Phase, Step
from hostkeeper_steps.record import Finished
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.boot_types import Outcome, ServiceBoot
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_boot import (
    check_action,
    check_no_verdict,
    check_verdict,
    failed,
    lost_in,
    ok,
    same,
    two_unfinished,
    want,
)
from hostkeeper_daemon.testing_host import StdHost


# Proves a verdict check that fails says why: no verdict at all is "no verdict, want <the verdict>", and another verdict is
# "<the verdict found>, want <the verdict wanted>"; a check of a verdict that is there and right passes.
# Catches a check that passes with no verdict, or one whose failure does not show the two verdicts.
def test_a_verdict_check_says_what_was_found_and_what_was_wanted() raises:
    check_verdict(Optional[Finished](ok()), ok())

    var none_text = String()
    try:
        check_verdict(Optional[Finished](), ok())
    except e:
        none_text = String(e)
    assert_equal(none_text, "no verdict, want " + String(ok()))

    var other_text = String()
    try:
        check_verdict(Optional[Finished](failed(Phase.BEFORE_COMMIT)), ok())
    except e:
        other_text = String(e)
    assert_equal(other_text, String(failed(Phase.BEFORE_COMMIT)) + ", want " + String(ok()))


# Proves the check that there is no verdict passes for none and says what was found for a verdict: "a verdict, want none: <it>".
# Catches a check that accepts a verdict.
def test_a_check_for_no_verdict_names_the_verdict_it_found() raises:
    check_no_verdict(Optional[Finished]())
    var text = String()
    try:
        check_no_verdict(Optional[Finished](ok()))
    except e:
        text = String(e)
    assert_equal(text, "a verdict, want none: " + String(ok()))


# Proves a check of the resume table's cell says why it fails: an entry that was resumed by no cell is "no resume action, want
# <the cell>", an entry resumed by another cell is "<the cell found>, want <the cell wanted>", and the cell wanted passes.
# Catches a check that passes with no cell, or whose failure does not show the two cells.
def test_a_resume_cell_check_says_what_was_found_and_what_was_wanted() raises:
    var rerun = ResumeAction(ResumeAction.RERUN_STEP)
    var nothing = ResumeAction(ResumeAction.NOTHING_FINISHED)
    check_action(ServiceBoot.of(Optional[ResumeAction](rerun.copy()), Outcome.idle()), rerun)

    var none_text = String()
    try:
        check_action(ServiceBoot.idle(), nothing)
    except e:
        none_text = String(e)
    assert_equal(none_text, "no resume action, want " + String(nothing))

    var other_text = String()
    try:
        check_action(ServiceBoot.of(Optional[ResumeAction](rerun.copy()), Outcome.idle()), nothing)
    except e:
        other_text = String(e)
    assert_equal(other_text, String(rerun) + ", want " + String(nothing))


# Proves a comparison of two lists of lines says where they differ: lists of another length are "<n> lines, want <m>: <the lines
# found, joined by a comma and a space>", and lists of one length with a line that differs are "line <i> is `<found>`, want
# `<wanted>`"; equal lists pass.
# Catches a comparison that passes lists that differ, or fails without showing what differs.
def test_a_comparison_of_lines_says_where_they_differ() raises:
    same(want("a", "b"), want("a", "b"))

    var length_text = String()
    try:
        same(want("a", "b", "c"), want("a", "b"))
    except e:
        length_text = String(e)
    assert_equal(length_text, "3 lines, want 2: a, b, c")

    var line_text = String()
    try:
        same(want("a", "x"), want("a", "b"))
    except e:
        line_text = String(e)
    assert_equal(line_text, "line 1 is `x`, want `b`")


# Proves the set-up that loses a step of `web` and expects the update to be refused as the launcher's failure says what it got
# when it got something else: a step the update never runs (`rollback`) is not lost, the update succeeds, and the set-up fails with
# the answer written as the daemon writes it.
# Catches a set-up that goes on when the update it set up to be cut off was not.
def test_a_set_up_that_loses_a_step_the_update_never_runs_says_what_the_daemon_answered() raises:
    var rig = StdHost.new("testing-boot-lost-in")
    var text = String()
    try:
        lost_in(rig, Step.ROLLBACK)
    except e:
        text = String(e)
    assert_true(text.startswith("Finished { verdict: "), text)
    assert_true(text.endswith(", resent: false }"), text)
    _ = rig.state


# Proves the set-up of two unfinished updates says what it got when the order for `alpha` is not cut off by the launcher: `alpha`
# has finished an update of try 1 before, so the update to 2.0.0 of the same try is refused, and the set-up fails with the
# refusal written as the daemon writes it.
# Catches a set-up that goes on with services that are not unfinished.
def test_a_set_up_of_two_unfinished_updates_says_what_the_daemon_answered() raises:
    var rig = StdHost.new("testing-boot-two-unfinished")
    rig.add_staged("alpha", "3.0.0")
    var first = rig.booted()
    var daemon = first[0].copy()
    var done = daemon.order(rig.update("alpha", "3.0.0", 1))
    assert_true(done.kind == Reply.FINISHED, String(done))
    var text = String()
    try:
        two_unfinished(rig)
    except e:
        text = String(e)
    assert_true(text.startswith("Refused { refusal: "), text)
    _ = rig.state


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
