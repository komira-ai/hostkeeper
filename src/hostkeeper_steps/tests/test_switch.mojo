# =============================================================================
# test_switch.mojo -- the daemon's switch around the hook's steps, a switch that ends its step, and built-in steps run through a
# port.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/switch.rs and tests/switch_ends.rs, every test of them. The switch of the Rust tests,
# a closure, is the data-driven `ScriptedSwitch` of `rig` (what it notes, what it fails or ends, once or always), and the port of
# a built-in step is `ScriptedBuiltin`; a hook that notes `run <step>` in the same log is `RunLog`.
#
# New in the Mojo port: `a_string_is_a_failed_switch` asks `SwitchError.failed` for what Rust's `From<String>` gives, and
# `ended_texts_are_the_debug_forms_of_the_exit` holds the text of an ended switch word for word, with no code, with no line and
# with a line that needs escaping.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind

from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import FAIL, IRREVERSIBLE_OK, OK, PENDING, Flag, Notes, Reply
from hostkeeper_steps.launcher import StepExit
from hostkeeper_steps.order import REASON_NO_PREVIOUS_RELEASE, RunError, UpdateOrder
from hostkeeper_steps.record import Finished
from hostkeeper_steps.record import State
from hostkeeper_steps.rig import (
    Rig,
    RunLog,
    ScriptedBuiltin,
    ScriptedSwitch,
    check_finished,
    expect_steps,
    failed,
    fin,
    fin_why,
    ok_finished,
    put,
    run_error,
    say,
    say_n,
    steps_text,
    strings_text,
)
from hostkeeper_steps.switch import SwitchError, Toward


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "switch_" + name)


def _declined() -> Reply:
    return Reply.exit(1, Optional[String]('{"reason":"no_previous_release"}'))


def _declined_irreversible() -> Reply:
    return Reply.exit(1, Optional[String]('{"reason":"no_previous_release","reversible":false}'))


def _wait() -> Reply:
    return Reply.exit(75, None)


def _log(notes: Notes) -> String:
    return strings_text(notes.lines())


def _count_of(notes: Notes, line: String) -> Int:
    var n = 0
    var lines = notes.lines()
    for i in range(len(lines)):
        if lines[i] == line:
            n += 1
    return n


def _ends_with(notes: Notes, tail: String, count: Int) raises:
    """Raises unless the last `count` lines of `notes` are `tail`."""
    var lines = notes.lines()
    var from_ = len(lines) - count
    var got = List[String]()
    for i in range(from_, len(lines)):
        got.append(lines[i].copy())
    assert_equal(strings_text(got), tail)


def _state_step(rig: Rig) raises -> String:
    return String(rig.record().step.name())


# Proves the switch comes immediately before `cutover` and before each run of `rollback`, never around `prepare`, `verify` or
# `cleanup`, and is confirmed after the `cleanup`. Catches a switch made at the wrong moment, or not made again for a step run
# again.
def test_the_switch_comes_immediately_before_cutover_and_each_rollback() raises:
    var rig = _rig("order")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False), True))
    check_finished(runner.run(rig.order()), ok_finished())
    assert_equal(
        _log(log),
        "run prepare|switch Target 2.0.0|run cutover|run verify|run cleanup|switch Confirmed 2.0.0",
    )

    var rig2 = _rig("rollback")
    var log2 = Notes()
    var runner2 = rig2.runner_hooked_switched(RunLog(log2), ScriptedSwitch(log2, Flag(False), True))
    say(rig2.fake, Step.VERIFY, FAIL())
    say(rig2.fake, Step.ROLLBACK, _wait(), OK())
    var got = runner2.run(rig2.order())
    assert_true(got.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(
        _log(log2),
        "run prepare|switch Target 2.0.0|run cutover|run verify|switch Back 2.0.0|run rollback|switch Back 2.0.0|run rollback",
    )


# Proves a switch that fails runs nothing of the step: the runner stops with `SWITCH` and the switch's text, the record holds
# `cutover` pending, and the next run switches again and carries on. Catches a step run on a host the daemon could not switch,
# or a failed switch that loses the update.
def test_a_failed_switch_runs_nothing_and_leaves_the_step_pending() raises:
    var rig = _rig("fails")
    if rig.place_is_open():
        return
    var log = Notes()
    var failing = Flag(True)
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, failing, True))
    var order = rig.order()
    var err = run_error(runner, order)
    assert_equal(err.kind, RunError.SWITCH)
    assert_equal(err.text, "the link could not be made")
    expect_steps(rig.fake, "prepare")
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "cutover")
    assert_equal(rec.state.kind, State.PENDING)

    failing.set(False)
    check_finished(runner.run(order), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    assert_equal(
        _log(log),
        "run prepare|switch Target 2.0.0|switch Target 2.0.0|run cutover|run verify|run cleanup|switch Confirmed 2.0.0",
    )


# Proves a first install whose `rollback` declines with `no_previous_release` ends `Failed` with that reason, in the phase its
# commit decides, a decline for another reason and the decline of an update with a previous release are still a halt. Catches a
# declined first install held as a halt, and a decline taken for anything but that.
def test_a_first_install_whose_rollback_declines_ends_failed_not_halted() raises:
    var rig = _rig("decline_before")
    if rig.place_is_open():
        return
    say(rig.fake, Step.CUTOVER, FAIL())
    say(rig.fake, Step.ROLLBACK, _declined())
    check_finished(
        rig.runner().run(rig.first_install()),
        fin_why(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE), REASON_NO_PREVIOUS_RELEASE),
    )

    var rig2 = _rig("decline_after")
    say(rig2.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say(rig2.fake, Step.VERIFY, FAIL())
    say(rig2.fake, Step.ROLLBACK, _declined_irreversible())
    check_finished(
        rig2.runner().run(rig2.first_install()),
        fin_why(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), REASON_NO_PREVIOUS_RELEASE),
    )

    var rig3 = _rig("decline_other_reason")
    say(rig3.fake, Step.CUTOVER, FAIL())
    say(rig3.fake, Step.ROLLBACK, Reply.exit(1, Optional[String]('{"reason":"disk_full"}')))
    assert_true(rig3.runner().run(rig3.first_install()).verdict.kind == VerdictKind.HALT)

    var rig4 = _rig("decline_with_previous")
    say(rig4.fake, Step.CUTOVER, FAIL())
    say(rig4.fake, Step.ROLLBACK, _declined())
    assert_true(rig4.runner().run(rig4.order()).verdict.kind == VerdictKind.HALT)


# Proves the hook's `rollback` of a first install runs while the package is still on the host: after a failed `verify` the log
# reads `run rollback` and only then `switch Back`, once. Catches a first install whose package is removed before its hook's
# `rollback` runs, so that the hook cannot stop or inspect what the package installed.
def test_a_first_installs_package_is_removed_after_its_hook_rollback() raises:
    var rig = _rig("first_install")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False), True))
    say(rig.fake, Step.VERIFY, FAIL())
    var ended = runner.run(rig.first_install())
    assert_true(ended.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(_log(log), "run prepare|switch Target 2.0.0|run cutover|run verify|run rollback|switch Back 2.0.0")


# Proves a first install whose hook `rollback` waits and is run again is removed once, after the run that ended it, not between
# the runs. Catches the package removed after the first, deferred run of `rollback`, under the hook's second run.
def test_a_first_installs_package_is_removed_once_after_a_retried_rollback() raises:
    var rig = _rig("first_install_retry")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False), True))
    say(rig.fake, Step.VERIFY, FAIL())
    say(rig.fake, Step.ROLLBACK, _wait(), OK())
    _ = runner.run(rig.first_install())
    _ends_with(log, "run rollback|run rollback|switch Back 2.0.0", 3)


# Proves a first install whose hook `rollback` fails (a halt) keeps its package: no switch back is made, the verdict is the halt
# the runner always gave. Catches a package removed from under a halted service, whose hook could then not be asked again.
def test_a_first_installs_package_stays_when_its_hook_rollback_halts() raises:
    var rig = _rig("first_install_halt")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False), True))
    say(rig.fake, Step.VERIFY, FAIL())
    say(rig.fake, Step.ROLLBACK, FAIL())
    var ended = runner.run(rig.first_install())
    assert_true(ended.verdict.kind == VerdictKind.HALT)
    assert_equal(_log(log), "run prepare|switch Target 2.0.0|run cutover|run verify|run rollback")


# Proves a removal that fails after the hook's `rollback` has ended stops the runner with `SWITCH`, and the next run, with the
# removal working, only removes the package: the hook's `rollback` is recorded done and is not run again on a package that may
# be half removed. Catches a failed removal that runs the hook again on a purged package.
def test_a_failed_removal_after_the_hook_rollback_is_tried_again_without_the_hook() raises:
    var rig = _rig("removal_fails")
    if rig.place_is_open():
        return
    var log = Notes()
    var failing = Flag(False)
    var runner = rig.runner_hooked_switched(
        RunLog(log, Step.ROLLBACK, failing), ScriptedSwitch(log, failing, True)
    )
    say(rig.fake, Step.VERIFY, FAIL())
    var order = rig.first_install()
    assert_equal(run_error(runner, order).kind, RunError.SWITCH)
    failing.set(False)
    var ended = runner.run(order)
    assert_true(ended.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    _ends_with(log, "run rollback|switch Back 2.0.0|switch Back 2.0.0", 3)


# Proves a first install whose hook `rollback` cannot be started still has its package removed: there is nothing to stop.
# Catches a package left installed and held on a host when the hook of its first install could not be started.
def test_a_first_installs_package_is_removed_when_its_hook_rollback_cannot_start() raises:
    var rig = _rig("removal_nostart")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False), True))
    say(rig.fake, Step.VERIFY, FAIL())
    say(rig.fake, Step.ROLLBACK, Reply.no_start())
    _ = runner.run(rig.first_install())
    assert_true(_count_of(log, "switch Back 2.0.0") >= 1)


# Proves a first install whose hook `rollback` declines has its package removed after it, and the order ends `Failed` as the
# decline says. Catches a declined first install left installed because only a successful `rollback` was followed by the
# removal.
def test_a_first_installs_package_is_removed_after_its_hook_rollback_declines() raises:
    var rig = _rig("removal_declined")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False), True))
    say(rig.fake, Step.VERIFY, FAIL())
    say(rig.fake, Step.ROLLBACK, _declined())
    var ended = runner.run(rig.first_install())
    assert_true(ended.verdict.kind == VerdictKind.FAILED)
    _ends_with(log, "run rollback|switch Back 2.0.0", 2)


# Proves a removal that ends the step when the hook's `rollback` could not be started (a package manager that stayed busy: exit
# 75) is the step's exit: the step is tried again, the removal is made, and the order ends. Catches an ended removal read as a
# finished step when there was no hook run.
def test_a_removal_that_ends_an_unstarted_rollback_is_tried_again() raises:
    var rig = _rig("nostart_ended")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(Toward.BACK, Optional[Int](75), None, True)
    var runner = rig.runner_switched(switch^)
    say(rig.fake, Step.VERIFY, FAIL())
    say(rig.fake, Step.ROLLBACK, Reply.no_start(), Reply.no_start())
    _ = runner.run(rig.first_install())
    assert_equal(_count_of(log, "switch Back"), 2)


# Proves a removal that ends the rollback step itself (the switch's ended exit 75) is the step's exit in place of the hook's
# success: the rollback is run again, and the order ends as the runner's table says for that exit. Catches an ended removal read
# as a rollback that succeeded.
def test_a_removal_that_ends_the_rollback_step_gives_its_exit() raises:
    var rig = _rig("removal_ended")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(Toward.BACK, Optional[Int](75), None, True)
    var runner = rig.runner_switched(switch^)
    say(rig.fake, Step.VERIFY, FAIL())
    var ended = runner.run(rig.first_install())
    assert_true(ended.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(_count_of(log, "switch Back"), 2)
    var rollbacks = 0
    var steps = rig.fake.steps()
    for i in range(len(steps)):
        if steps[i] == Step.ROLLBACK:
            rollbacks += 1
    assert_equal(rollbacks, 2)


# Proves an update has no bound for the `uninstall` step. Catches the `uninstall` step given a bound in an update: it is no step
# of one.
def test_an_update_has_no_bound_for_the_uninstall_step() raises:
    var bounds = Rig.bounds()
    assert_equal(bounds.timeout(Step.UNINSTALL), 0)
    assert_equal(bounds.timeout(Step.CUTOVER), 300)


# Proves the confirmation comes after `cutover` and `cleanup` and before the verdict: the record read inside `Confirmed` is the
# `cleanup` step done, not finished. Catches a confirmation made after the verdict or before the cleanup.
def test_the_switch_is_confirmed_after_cleanup_succeeds_and_before_the_verdict() raises:
    var rig = _rig("confirm_order")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False)).recording(rig.state))
    check_finished(runner.run(rig.order()), ok_finished())
    assert_equal(
        _log(log),
        "run prepare|switch Target|run cutover|run verify|run cleanup|switch Confirmed|record cleanup done",
    )


def _never_confirmed(name: String, step: Step, tries: Int) raises:
    var rig = _rig(name)
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False)).recording(rig.state))
    if step == Step.CLEANUP:
        say(rig.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say_n(rig.fake, step, FAIL(), tries)
    var finished = runner.run(rig.order())
    assert_true(finished.verdict.kind == VerdictKind.FAILED)
    var lines = log.lines()
    var back = False
    for i in range(len(lines)):
        assert_false("Confirmed" in lines[i])
        if lines[i] == "switch Back":
            back = True
    assert_equal(back, step != Step.CLEANUP)


# Proves an update that did not succeed is never confirmed: a `cutover` that fails, a `verify` that fails, and a `cleanup` that
# fails (after a commit, so it is not rolled back) end without a `Confirmed` call; the first two switch back. Catches a
# confirmation of an update that failed.
def test_a_failed_update_is_never_confirmed() raises:
    _never_confirmed("never_cutover", Step.CUTOVER, 1)
    _never_confirmed("never_verify", Step.VERIFY, 1)
    _never_confirmed("never_cleanup", Step.CLEANUP, 4)


# Proves a confirmation that fails stops the runner with `SWITCH` and leaves the record at `cleanup` done (the verdict
# unwritten, no step run again), and a resume calls it again and then finishes with the verdict. Catches a failed confirmation
# that is lost, or that runs a step again.
def test_a_confirmation_that_fails_stops_the_runner_and_a_resume_confirms_again() raises:
    var rig = _rig("confirm_fails")
    if rig.place_is_open():
        return
    var log = Notes()
    var failing = Flag(True)
    var switch = ScriptedSwitch(log, failing).failing_only(Toward.CONFIRMED, "the paths could not be committed").recording(rig.state)
    var runner = rig.runner_hooked_switched(RunLog(log), switch^)
    var order = rig.order()
    var err = run_error(runner, order)
    assert_equal(err.kind, RunError.SWITCH)
    assert_equal(err.text, "the paths could not be committed")
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "cleanup")
    assert_equal(rec.state.kind, State.DONE)

    failing.set(False)
    check_finished(runner.run(order), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    assert_equal(_count_of(log, "switch Confirmed"), 2)


# Proves that with a promotion pending the confirmation is called once, after `cleanup` and before the watcher's first `verify`.
# Catches a confirmation repeated for each run of the watcher, or made after it.
def test_a_pending_promotion_is_confirmed_once_before_the_watcher() raises:
    var rig = _rig("confirm_watcher")
    if rig.place_is_open():
        return
    var log = Notes()
    var runner = rig.runner_hooked_switched(RunLog(log), ScriptedSwitch(log, Flag(False)).recording(rig.state))
    say(rig.fake, Step.VERIFY, PENDING(), PENDING(), OK())
    check_finished(runner.run(rig.order()), ok_finished())
    assert_equal(_count_of(log, "switch Confirmed"), 1)
    assert_equal(
        _log(log),
        "run prepare|switch Target|run cutover|run verify|run cleanup|switch Confirmed|record cleanup done|run verify|run verify",
    )


def _recorded(rig: Rig) raises -> Finished:
    var rec = rig.record()
    assert_true(rec.state.is_finished())
    return Finished(rec.state.verdict.copy(), rec.state.reason.copy())


# Proves a cutover that the switch ended with exit 1 and a release report rolls back as a failed cutover does: the rollback is
# switched Back and run, the cutover hook is never launched, and the verdict is `Failed(before_commit, release)` with the
# report's reason. Catches an ended switch that is not read as the step's exit.
def test_a_switch_that_ends_cutover_in_failure_rolls_back_with_its_reason() raises:
    var rig = _rig("ended_cutover")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(
        Toward.TARGET, Optional[Int](1), Optional[String]('{"class":"release","reason":"dpkg_error"}')
    )
    var got = rig.runner_switched(switch^).run(rig.order())
    check_finished(got, fin_why(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE), "dpkg_error"))
    expect_steps(rig.fake, "prepare rollback")
    assert_equal(_log(log), "switch Target|switch Back")
    check_finished(_recorded(rig), got)


# Proves a cutover that the switch ended with exit 75 is a deferral: rollback, then `Deferred` with the hook's wait and reason.
# Catches a deferral that is lost on the switch's path.
def test_a_switch_that_ends_cutover_with_75_defers_the_update() raises:
    var rig = _rig("ended_deferred")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(
        Toward.TARGET,
        Optional[Int](75),
        Optional[String]('{"class":"environment","reason":"apt_busy","retry_after_secs":100}'),
    )
    var got = rig.runner_switched(switch^).run(rig.order())
    check_finished(got, fin_why(Verdict.deferred(Optional[UInt64](100)), "apt_busy"))
    expect_steps(rig.fake, "prepare rollback")


# Proves a switch that ends the step with no code (killed) is a failure like a hook that was killed. Catches a missing code read
# as a success.
def test_a_switch_that_ends_cutover_without_a_code_fails_the_step() raises:
    var rig = _rig("ended_no_code")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(Toward.TARGET, None, None)
    var got = rig.runner_switched(switch^).run(rig.order())
    assert_true(got.verdict.kind == VerdictKind.FAILED)
    expect_steps(rig.fake, "prepare rollback")


# Proves a rollback that the switch ended follows the rollback rows: exit 1 before the commit is a halt, and the hook of the
# rollback is not launched. Catches an ended rollback that runs its hook.
def test_a_switch_that_ends_the_rollback_follows_the_rollback_rows() raises:
    var rig = _rig("ended_rollback")
    if rig.place_is_open():
        return
    say(rig.fake, Step.CUTOVER, FAIL())
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(
        Toward.BACK, Optional[Int](1), Optional[String]('{"reason":"dpkg_error"}')
    )
    var got = rig.runner_switched(switch^).run(rig.order())
    assert_true(got.verdict.kind == VerdictKind.HALT)
    expect_steps(rig.fake, "prepare cutover")
    assert_equal(_log(log), "switch Target|switch Back")


# Proves an ended confirmation is a failed switch: `SWITCH` with the text of the exit, no verdict written, the record still at
# `cleanup` done. Catches an ended confirmation that closes the update.
def test_an_ended_confirmation_stops_the_runner_and_writes_no_verdict() raises:
    var rig = _rig("ended_confirmed")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(False)).ending(Toward.CONFIRMED, Optional[Int](1), Optional[String]("no"))
    var err = run_error(rig.runner_switched(switch^), rig.order())
    assert_equal(err.kind, RunError.SWITCH)
    assert_equal(err.text, 'the step ended in the switch: exit Some(1), last line Some("no")')
    var lines = log.lines()
    assert_equal(lines[len(lines) - 1], "switch Confirmed")
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "cleanup")
    assert_equal(rec.state.kind, State.DONE)


# Proves a failed switch keeps its behaviour: the runner stops with `SWITCH` and the failure's text, the step stays pending and
# the cutover hook did not run. Catches a failed switch run through as an ended one.
def test_a_failed_switch_still_stops_the_runner_with_its_text() raises:
    var rig = _rig("ended_failed")
    if rig.place_is_open():
        return
    var log = Notes()
    var switch = ScriptedSwitch(log, Flag(True))
    switch.fail_text = "no link"
    var err = run_error(rig.runner_switched(switch^), rig.order())
    assert_equal(err.kind, RunError.SWITCH)
    assert_equal(err.text, "no link")
    expect_steps(rig.fake, "prepare")
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "cutover")
    assert_equal(rec.state.kind, State.PENDING)


# Proves a failed switch prints as its text, equals only a failed switch of that text, and is not an ended one. Catches a
# switch error whose text or equality is wrong.
def test_a_string_is_a_failed_switch() raises:
    var error = SwitchError.failed("why")
    assert_equal(error.kind, SwitchError.FAILED)
    assert_equal(String(error), "why")
    assert_true(error == SwitchError.failed("why"))
    assert_true(error != SwitchError.failed("other"))
    assert_true(error != SwitchError.ended(StepExit(None, None, List[String]())))


# Proves the text of an ended switch is the debug form of its exit: the code, and the last line quoted and escaped, or `None`
# for either that is missing. Catches a text that differs from the Rust one.
def test_ended_texts_are_the_debug_forms_of_the_exit() raises:
    var none = SwitchError.ended(StepExit(None, None, List[String]()))
    assert_equal(String(none), "the step ended in the switch: exit None, last line None")
    var quoted = SwitchError.ended(StepExit(Optional[Int](75), Optional[String]('a "b"'), List[String]()))
    assert_equal(String(quoted), 'the step ended in the switch: exit Some(75), last line Some("a \\"b\\"")')
    assert_equal(String(Toward.TARGET), "Target")
    assert_equal(String(Toward.BACK), "Back")
    assert_equal(String(Toward.CONFIRMED), "Confirmed")
    assert_true(Toward.TARGET != Toward.BACK)


# Proves built-in steps with no hook program run through the port: each step of the update is called with its step, the order's
# service and its bound, nothing is launched, and the update succeeds. Catches a built-in step launched as a command or run
# without its bound.
def test_builtin_steps_without_a_hook_program_run_through_the_port() raises:
    var rig = _rig("builtin_port")
    if rig.place_is_open():
        return
    var calls = Notes()
    var runner = rig.runner_built(ScriptedBuiltin(calls))
    check_finished(runner.run(_builtin_order(rig)), ok_finished())
    assert_equal(_log(calls), "prepare svc 600|cutover svc 300|verify svc 1000|cleanup svc 1300")
    assert_equal(len(rig.fake.events()), 0)


def _builtin_order(rig: Rig) raises -> UpdateOrder:
    var order = rig.order()
    order.builtin_steps = True
    order.hook_binary = String()
    return order^


# Proves built-in steps with no port end as before: exit 0, nothing launched, even with no hook program. Catches a built-in step
# that needs a port.
def test_builtin_steps_without_a_port_still_exit_zero() raises:
    var rig = _rig("builtin_no_port")
    if rig.place_is_open():
        return
    var got = rig.runner().run(_builtin_order(rig))
    assert_true(got.verdict.kind == VerdictKind.SUCCEEDED)
    assert_equal(len(rig.fake.events()), 0)


# Proves a port that fails `cutover` makes the update roll back, and the rollback is a built-in step too. Catches a built-in
# failure that is not read, or a rollback that launches a command.
def test_a_builtin_that_fails_cutover_rolls_back() raises:
    var rig = _rig("builtin_fails")
    if rig.place_is_open():
        return
    var calls = Notes()
    var port = ScriptedBuiltin(calls).answering(Step.CUTOVER, 1, '{"class":"release","reason":"units_down"}')
    var got = rig.runner_built(port^).run(_builtin_order(rig))
    check_finished(got, fin_why(Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE), "units_down"))
    assert_equal(_log(calls), "prepare svc 600|cutover svc 300|rollback svc 600")


# Proves built-in steps check the tree, not a hook: a release changed after sealing halts the update with `artifact_changed` and
# the port is never called. Catches a built-in step run on a tree that is not what was verified.
def test_builtin_steps_check_the_tree_before_each_step() raises:
    var rig = _rig("builtin_changed")
    if rig.place_is_open():
        return
    var order = _builtin_order(rig)
    put(join(rig.new_dir, "lib"), "data", "changed")
    var calls = Notes()
    var got = rig.runner_built(ScriptedBuiltin(calls)).run(order)
    check_finished(got, fin_why(Verdict.halt(), "artifact_changed"))
    assert_equal(len(calls.lines()), 0)


# Proves a hook run is not affected by a port: with built-in steps off the hook launches and the port is not called. Catches a
# port called for a step that has a hook.
def test_a_port_is_not_called_for_hook_steps() raises:
    var rig = _rig("builtin_off")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, Reply.exit(0, None))
    var calls = Notes()
    var got = rig.runner_built(ScriptedBuiltin(calls)).run(rig.order())
    assert_true(got.verdict.kind == VerdictKind.SUCCEEDED)
    assert_equal(len(calls.lines()), 0)
    assert_equal(String(rig.fake.steps()[0].name()), "prepare")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
