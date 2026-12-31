# =============================================================================
# test_runner_resume.mojo -- the runner reaching the verdict of each cell of the resume table from the record the start pass
# rewrote, its hand-off of the post-success watcher, and its holding back of the updater's own success.
# =============================================================================
#
# The port of the runner tests of crates/hostkeeper-steps/tests/resume.rs
# (the_reboot_cells_reach_their_verdict_through_the_runner and run_until_watching_leaves_the_watcher_to_a_later_run) and of the two
# tests of crates/hostkeeper-steps/tests/selfupdate_settle.rs that are the runner's
# (a_held_success_is_returned_and_left_for_the_new_binary and a_record_that_waits_for_the_restart_is_not_an_unfinished_update).
#
# The rest of resume.rs is in test_resume.mojo (the table, the rewrites and the write fault of the record store), apart from
# `a_launcher_runs_no_additive_step_by_default`, which is a test of the launcher and is held by test_launcher.mojo and
# test_fakes.mojo; the rest of selfupdate_settle.rs is in test_selfupdate_settle.mojo, test_bad_versions.mojo,
# test_record_fixtures.mojo and test_record_ops.mojo.
#
# Changes from the Rust: the table's actions are compared as the `ResumeAction` of a kind (and of a reason or a phase); the runs
# lost and resumed share the rig's fake launcher and clock as the Rust's do, and the clock is rebooted to `boot-b` and moved on by
# 5000 seconds before the record is rewritten.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind

from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.fakes import DEFER, FAIL, IRREVERSIBLE_OK, OK, PENDING
from hostkeeper_steps.record import AwaitingRestart, Finished, HookSel, Loaded, Progress, Record, SCHEMA, State
from hostkeeper_steps.resume import REASON_REBOOTED, ResumeAction, resume, resume_action
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_steps,
    fin,
    fin_why,
    ok_finished,
    run_error,
    say,
    say_n,
    steps_text,
)
from hostkeeper_steps.order import RunError


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "resr_" + name)


struct _Rebooted(Movable):
    """What a restart after a reboot found: the verdict it reached, the cell of the table, and the steps it ran."""

    var done: Finished
    var action: ResumeAction
    var steps: String

    def __init__(out self, var done: Finished, var action: ResumeAction, var steps: String):
        self.done = done^
        self.action = action^
        self.steps = steps^


def _reboot_after_losing(rig: Rig, lose: Int) raises -> _Rebooted:
    """Runs `rig`'s order with the launcher losing run `lose` (the daemon dies with the step's unit alive), then boots the host
    again, rewrites the record for its cell and resumes: the verdict, the cell, and the steps run after the boot."""
    rig.fake.lose(lose)
    var died = run_error(rig.runner(), rig.order())
    assert_equal(died.kind, RunError.LAUNCH)
    rig.clock.reboot("boot-b")
    rig.clock.advance(5000)
    var loaded = rig.store().load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    var rec = loaded.record.take()
    var resumed = resume(rec, True, rig.clock)
    if resumed.changed:
        rig.store().save(rec)
    rig.fake.clear()
    var done = rig.runner().run(rig.order())
    return _Rebooted(done^, resumed.action.copy(), steps_text(rig.fake.steps()))


def _deferred() -> ResumeAction:
    return ResumeAction.rollback_then_deferred(String(REASON_REBOOTED))


def _before_commit() -> ResumeAction:
    return ResumeAction.rollback_then_failed(Phase.BEFORE_COMMIT)


def _gate_release() -> ResumeAction:
    return ResumeAction.rollback_then_failed(Phase.GATE_RELEASE)


def _verify_bounds(rig: Rig) -> List[UInt64]:
    """The seconds of the bound of each run of `verify`, in order."""
    var out = List[UInt64]()
    var runs = rig.fake.runs()
    for i in range(len(runs)):
        if runs[i].step == Step.VERIFY:
            out.append(runs[i].bound.secs)
    return out^


# Proves the cells the runner did not do by itself before: a `cutover` cut off by a boot after an earlier step committed is not rolled
# back (the reboot restarted the new release) but continues with `verify`; a committed `verify` cut off by a boot runs again with a
# whole window begun in the new boot (its first run bounded by 1000 seconds, sixteen runs of it in the window of 1600 seconds with a
# wait of 100 between two runs), which then runs out there; and before the commit a reboot is an abort: `rollback`, then the verdict
# of the table. Catches a cell the runner reads other than the table says, or a window still stamped with the old boot, which would
# never run out in the new one.
def test_the_reboot_cells_reach_their_verdict_through_the_runner() raises:
    var rig = _rig("cutover_committed")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, IRREVERSIBLE_OK())
    var got = _reboot_after_losing(rig, 2)
    assert_equal(got.action, ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT))
    check_finished(got.done, ok_finished())
    assert_equal(got.steps, "verify cleanup")

    var rig2 = _rig("verify_committed")
    say(rig2.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say_n(rig2.fake, Step.VERIFY, DEFER(), 40)
    var got2 = _reboot_after_losing(rig2, 3)
    assert_equal(got2.action, ResumeAction(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW))
    assert_true(got2.done.verdict == Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE))
    # The window of 1600 seconds, begun at the resume, with a wait of 100 between two runs: the 16th deferral would run past it.
    var verifies = 0
    var ran = rig2.fake.steps()
    for i in range(len(ran)):
        if ran[i] == Step.VERIFY:
            verifies += 1
    assert_equal(verifies, 16)
    assert_true(ran[len(ran) - 1] == Step.ROLLBACK)
    var timeouts = _verify_bounds(rig2)
    assert_equal(Int(timeouts[0]), 1000)

    var rig3 = _rig("prepare_reboot")
    var got3 = _reboot_after_losing(rig3, 1)
    assert_equal(got3.action, _deferred())
    check_finished(got3.done, fin_why(Verdict.deferred(None), "rebooted"))
    assert_equal(got3.steps, "rollback")

    var rig4 = _rig("before_commit_cutover")
    var got4 = _reboot_after_losing(rig4, 2)
    assert_equal(got4.action, _before_commit())
    assert_true(got4.done.verdict == Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    assert_equal(got4.steps, "rollback")

    var rig5 = _rig("before_commit_verify")
    var got5 = _reboot_after_losing(rig5, 3)
    assert_equal(got5.action, _gate_release())
    assert_true(got5.done.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(got5.steps, "rollback")

    var rig6 = _rig("rollback_reboot")
    say(rig6.fake, Step.VERIFY, FAIL())
    var got6 = _reboot_after_losing(rig6, 4)
    assert_equal(got6.action, ResumeAction(ResumeAction.RERUN_STEP))
    assert_true(got6.done.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(got6.steps, "rollback")


# Proves a start pass is not held up by a watcher, and no watcher is lost on the way: the update runs to the post-success watcher
# and is handed back as `Succeeded` with the promotion pending, its record left in the watcher (`verify`, pending); a second
# hand-off runs nothing; a later run watches it to the end, with one more `verify`. Catches a start pass held up by a watcher, or a
# watcher lost on the way.
def test_run_until_watching_leaves_the_watcher_to_a_later_run() raises:
    var rig = _rig("handoff")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, PENDING(), OK())
    var runner = rig.runner()
    var pending = fin(Verdict.succeeded(True))
    check_finished(runner.run_until_watching(rig.order()), pending)
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    var rec = rig.record()
    assert_true(Bool(rec.progress.watching))
    assert_true(rec.step == Step.VERIFY)
    assert_true(rec.state == State.pending())
    check_finished(runner.run_until_watching(rig.order()), pending)
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    check_finished(runner.run(rig.order()), ok_finished())
    assert_equal(len(rig.fake.steps()), 5)


# Proves the runner holds the updater's own success back: with the success held, an update that replaces a release returns
# `Succeeded` and leaves the record `done` at `cleanup`, unfinished; a second run answers the same from the record and launches
# nothing; a failure is written as always; and the success of a first install is held as well (the updater's install swaps the binary
# that runs as its update does, so only the binary of the version may record it). Catches the runner recording the updater's own
# success itself.
def test_a_held_success_is_returned_and_left_for_the_new_binary() raises:
    var rig = _rig("held")
    if rig.place_is_open():
        return
    var held = rig.runner().with_held_success()
    var order = rig.order()
    check_finished(held.run(order), ok_finished())
    var rec = rig.record()
    assert_true(rec.step == Step.CLEANUP)
    assert_true(rec.state.kind == State.DONE)
    assert_equal(Int(rec.state.code.value()), 0)
    var ran = steps_text(rig.fake.steps())
    check_finished(held.run(order), ok_finished())
    assert_equal(steps_text(rig.fake.steps()), ran)

    var rig2 = _rig("held_fails")
    say(rig2.fake, Step.PREPARE, FAIL())
    var finished = rig2.runner().with_held_success().run(rig2.order())
    assert_equal(finished.verdict.kind, VerdictKind.FAILED)
    assert_true(rig2.record().state.is_finished())

    var rig3 = _rig("held_first")
    check_finished(rig3.runner().with_held_success().run(rig3.first_install()), ok_finished())
    var first = rig3.record()
    assert_true(first.step == Step.CLEANUP)
    assert_true(first.state.kind == State.DONE)
    assert_equal(Int(first.state.code.value()), 0)


def _steps_ran(version: String) -> Record:
    """The step record of the updater's own update to `version` whose steps ran, as the runner leaves it when it holds the success
    back: `done` at `cleanup`, unfinished."""
    var progress = Progress()
    progress.committed = True
    var rec = Record(
        SCHEMA,
        "hostkeeper",
        version,
        "abababababababababababababababababababababababababababababababab",
        "cdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcdcd",
        Optional[String]("efefefefefefefefefefefefefefefefefefefefefefefefefefefefefefefef"),
        1,
        "/state/hostkeeper/params.toml",
        Step.CLEANUP,
        1,
        State.done(Optional[Int32](Int32(0)), None),
        HookSel.NEW,
        progress^,
    )
    rec.order_try = Optional[UInt64](UInt64(1))
    return rec^


def _waiting(var rec: Record, version: String) -> Record:
    """`rec` waiting for the restart into `version`."""
    rec.progress.awaiting_restart = Optional[AwaitingRestart](AwaitingRestart(version.copy(), False, None, None, None))
    return rec^


# Proves the start pass does not resume an update that waits for the restart (its steps would run again, or it would be finished
# `Succeeded` by a binary that is not the new one): the resume table has no row for it, after a death of the daemon or a reboot,
# watched or not, and nothing in it is rewritten; without the field the same record is resumed as it always was (its next step is
# recomputed). Catches a record that waits for the restart read as an unfinished update.
def test_a_record_that_waits_for_the_restart_is_not_an_unfinished_update() raises:
    var rig = _rig("waits")
    var watching = _waiting(_steps_ran("v2"), "v2")
    watching.progress.watching = Optional[Stamp](Stamp.now(rig.clock))
    var recs = List[Record]()
    recs.append(_waiting(_steps_ran("v2"), "v2"))
    recs.append(watching^)
    for rec in recs:
        for rebooted in [False, True]:
            assert_equal(resume_action(rec, rebooted), ResumeAction(ResumeAction.NOTHING_FINISHED))
            var again = rec.copy()
            var got = resume(again, rebooted, rig.clock)
            assert_equal(got.action, ResumeAction(ResumeAction.NOTHING_FINISHED))
            assert_false(got.changed)
            assert_true(again == rec)
    # Without the field the same record is resumed as it always was.
    assert_equal(resume_action(_steps_ran("v2"), False), ResumeAction(ResumeAction.RECOMPUTE_NEXT))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
