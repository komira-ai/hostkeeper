# =============================================================================
# test_runner.mojo -- the step runner: what runs after each outcome, what is persisted, and what never runs.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/runner.rs, every test of it. The runs are the rig's (`rig.mojo`): two staged
# releases, a state directory, a clock that moves only when told to and a launcher that plays a script. A test says why and
# stops where the place the rig stands in is not one `Staged.check` accepts (`Rig.place_is_open`).
#
# New in the Mojo port: the params file is read as text (komira's `Params` has no reader, as the updater has none), so a key is
# asserted as the line it is written as; `the_runner_hands_out_one_watch` shows the two handles are one watch by arming through
# one and having the dead-man of the other stop the unit, where Rust compares the `Arc`s.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict, VerdictKind

from hostkeeper_steps._sys import chmod, join, lstat, read_text, unlink
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.deadman import DeadMan
from hostkeeper_steps.fakes import (
    DEFER,
    ENV_FAIL,
    FAIL,
    HALT,
    IRREVERSIBLE_OK,
    OK,
    PENDING,
    Event,
    Reply,
    RunHook,
)
from hostkeeper_steps.launcher import LaunchError, StepCall
from hostkeeper_steps.order import RunError, UPDATER_PROTOCOL
from hostkeeper_steps.record import Finished, HookSel, RECORD_FILE, State
from hostkeeper_steps.rig import (
    Rig,
    check_finished,
    expect_slept,
    expect_steps,
    failed,
    fin,
    fin_why,
    ok_finished,
    put,
    repeat,
    run_error,
    run_once,
    say,
    say_n,
    steps_text,
    strings_text,
    units_of,
)

comptime DEFAULT_RETRY = 60
comptime WATCH_POLL = 30


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "runner_" + name)


def _rollback_stuck() -> Reply:
    return Reply.exit(1, Optional[String]('{"reversible":false}'))


def _count(steps: List[Step], step: Step) -> Int:
    var n = 0
    for i in range(len(steps)):
        if steps[i] == step:
            n += 1
    return n


def _bounds_of(runs: List[Event], step: Step) -> String:
    """The seconds of the bound of each run of `step`, separated by a space."""
    var out = String()
    for i in range(len(runs)):
        if runs[i].step == step:
            if out.byte_length() > 0:
                out += " "
            out += String(runs[i].bound.secs)
    return out^


def _has(text: String, line: String) raises:
    """Raises unless `text` holds the line `line`."""
    assert_true((line + "\n") in text, "no line " + line + " in " + text)


def _data(rig: Rig) -> String:
    return join(rig.new_dir, "lib")


struct _TamperAt(RunHook, Copyable, Movable):
    """Changes a file of the staged release when `step` is run."""

    var step: Step
    var dir: String

    def __init__(out self, step: Step, dir: String):
        self.step = step
        self.dir = dir.copy()

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == self.step:
            try:
                put(self.dir, "data", "tampered")
            except:
                pass

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves the five-step success path runs `prepare`, `cutover`, `verify`, `cleanup` once each from the new release, each in the
# unit named for it, with its own bound, and `prepare` alone is given the artifact. Catches a runner that skips a step, runs
# them out of order, or loses what a step needs.
def test_a_successful_update_runs_the_four_steps_from_the_new_release() raises:
    var rig = _rig("run_ok")
    if rig.place_is_open():
        return
    check_finished(run_once(rig), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup")
    var runs = rig.fake.runs()
    assert_equal(
        strings_text(units_of(runs)),
        "updater-svc-prepare-1|updater-svc-cutover-1|updater-svc-verify-1|updater-svc-cleanup-1",
    )
    var bounds = String()
    for i in range(len(runs)):
        assert_equal(runs[i].executable, join(rig.new_dir, "hook"))
        bounds += String(runs[i].bound.secs) + " "
        assert_equal(Bool(runs[i].artifact), i == 0)
    assert_equal(bounds, "600 300 1000 1300 ")
    assert_equal(runs[0].artifact.value(), rig.new_dir)
    assert_equal(len(rig.fake.stops()), 0)


# Proves one params file, the same bytes in every step, the params table beside the reserved keys, and the artifact of `prepare`
# the staged release the file names. Catches a params file that differs between steps, loses a reserved key, or lets the artifact
# of `prepare` differ from `updater.staged_release`.
def test_every_step_gets_the_same_params_file() raises:
    var rig = _rig("run_params")
    if rig.place_is_open():
        return
    _ = run_once(rig)
    var runs = rig.fake.runs()
    assert_equal(len(runs), 4)
    for i in range(len(runs)):
        assert_equal(runs[i].params_file, join(rig.state, "params.toml"))
        assert_equal(runs[i].params, runs[0].params)
    var text = runs[0].params.copy()
    _has(text, '"updater.staged_release" = "' + rig.new_dir + '"')
    _has(text, '"updater.previous_release" = "' + rig.old_dir + '"')
    _has(text, '"updater.target_version" = "2.0.0"')
    _has(text, '"updater.previous_version" = "1.0.0"')
    _has(text, '"updater.promotion_ceiling_secs" = 3600')
    _has(text, "promotion_bound_secs = 900")
    assert_equal(runs[0].artifact.value(), rig.new_dir)


# Proves a first install has neither previous key. Catches reserved keys written for a first install that has no previous
# release.
def test_a_first_install_has_no_previous_keys() raises:
    var rig = _rig("run_first")
    if rig.place_is_open():
        return
    _ = rig.runner().run(rig.first_install())
    var text = rig.fake.runs()[0].params.copy()
    assert_false("updater.previous_release" in text)
    assert_false("updater.previous_version" in text)
    _has(text, '"updater.target_version" = "2.0.0"')


# Proves a failed or deferred `prepare` or a killed `cutover` rolls back and reports the original verdict, without `cleanup`.
# Catches a failure that does not roll back, or runs `cleanup`.
def test_a_failure_before_the_commit_rolls_back_and_reports_the_failure() raises:
    var rig = _rig("run_prepare_fails")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    check_finished(run_once(rig), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    expect_steps(rig.fake, "prepare rollback")

    var rig2 = _rig("run_prepare_defers")
    say(rig2.fake, Step.PREPARE, DEFER())
    check_finished(run_once(rig2), fin(Verdict.deferred(Optional[UInt64](100))))
    expect_steps(rig2.fake, "prepare rollback")

    var rig3 = _rig("run_cutover_killed")
    say(rig3.fake, Step.CUTOVER, Reply.killed())
    check_finished(run_once(rig3), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    expect_steps(rig3.fake, "prepare cutover rollback")

    var rig4 = _rig("run_cutover_defers")
    say(rig4.fake, Step.CUTOVER, DEFER())
    check_finished(run_once(rig4), fin(Verdict.deferred(Optional[UInt64](100))))


# Proves the hook's class and reason reach the verdict of a failed `verify`, and the phase says whether the commit had
# happened. Catches a failed `verify` that runs `cleanup`, or a class lost on the way.
def test_a_failed_verify_rolls_back_with_the_hooks_class_and_reason() raises:
    var rig = _rig("run_verify_env")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, ENV_FAIL())
    check_finished(run_once(rig), fin_why(Verdict.failed(Phase.GATE_ENVIRONMENT, Class.ENVIRONMENT), "remote_down"))
    expect_steps(rig.fake, "prepare cutover verify rollback")

    var rig2 = _rig("run_verify_release")
    say(rig2.fake, Step.VERIFY, FAIL())
    check_finished(run_once(rig2), failed(Phase.GATE_RELEASE, Class.RELEASE))

    var rig3 = _rig("run_verify_after_commit")
    say(rig3.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say(rig3.fake, Step.VERIFY, FAIL())
    check_finished(run_once(rig3), failed(Phase.AFTER_COMMIT, Class.RELEASE))
    assert_equal(_count(rig3.fake.steps(), Step.CLEANUP), 0)


# Proves a `verify` that defers is run again after the wait the hook asked for, under the same unit, and success goes on to
# `cleanup`. Catches a deferred `verify` that is not tried again, or tried again without that wait.
def test_a_deferred_verify_is_run_again_after_its_wait() raises:
    var rig = _rig("run_verify_again")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, DEFER(), DEFER(), OK())
    check_finished(run_once(rig), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify verify verify cleanup")
    expect_slept(rig.clock, "100 100")


# Proves a failed `rollback` is a halt before the commit, `Failed(after_commit)` after it only when the hook says it is
# irreversible, and a halt when it says nothing. Catches a failed `rollback` read as a failure to page for when nothing can
# repair the host.
def test_a_failed_rollback_is_a_halt_before_the_commit() raises:
    var rig = _rig("run_rollback_fails")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say(rig.fake, Step.ROLLBACK, FAIL())
    check_finished(run_once(rig), fin(Verdict.halt()))

    var rig2 = _rig("run_rollback_fails_after_commit")
    say(rig2.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say(rig2.fake, Step.VERIFY, FAIL())
    say(rig2.fake, Step.ROLLBACK, _rollback_stuck())
    check_finished(run_once(rig2), failed(Phase.AFTER_COMMIT, Class.RELEASE))

    var rig3 = _rig("run_rollback_silent_after_commit")
    say(rig3.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say(rig3.fake, Step.VERIFY, FAIL())
    say(rig3.fake, Step.ROLLBACK, FAIL())
    check_finished(run_once(rig3), fin(Verdict.halt()))


def _halts_at(step: Step, ran: Int) raises:
    var rig = _rig("run_halt_" + String(step.name()))
    if rig.place_is_open():
        return
    say(rig.fake, step, HALT())
    check_finished(run_once(rig), fin(Verdict.halt()))
    assert_equal(len(rig.fake.steps()), ran)


# Proves `76` from any step ends the update with nothing more run, `rollback` and `cleanup` included. Catches a halt that runs
# another step.
def test_a_halt_runs_nothing_further() raises:
    _halts_at(Step.PREPARE, 1)
    _halts_at(Step.CUTOVER, 2)
    _halts_at(Step.VERIFY, 3)
    _halts_at(Step.CLEANUP, 4)


# Proves a `cleanup` is run again `cleanup_retries` times, then `Failed(after_commit)`, and `rollback` never runs; and that a
# `cleanup` that recovers succeeds. Catches a `cleanup` that is rolled back, or retried without end.
def test_a_failing_cleanup_is_retried_forward_and_never_rolled_back() raises:
    var rig = _rig("run_cleanup_fails")
    if rig.place_is_open():
        return
    say_n(rig.fake, Step.CLEANUP, FAIL(), 5)
    check_finished(run_once(rig), failed(Phase.AFTER_COMMIT, Class.RELEASE))
    var steps = rig.fake.steps()
    assert_equal(_count(steps, Step.CLEANUP), 4)
    assert_equal(_count(steps, Step.ROLLBACK), 0)
    expect_slept(rig.clock, "60 60 60")

    var rig2 = _rig("run_cleanup_recovers")
    say(rig2.fake, Step.CLEANUP, FAIL(), DEFER(), OK())
    check_finished(run_once(rig2), ok_finished())
    expect_slept(rig2.clock, "60 100")


# Proves a `verify` reporting `promotion_pending` is run again until it exits `0` without the flag, and the update is then
# `Succeeded`. Catches a promotion that is not watched.
def test_a_pending_promotion_is_watched_until_it_clears() raises:
    var rig = _rig("run_watch")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, PENDING(), PENDING(), OK())
    check_finished(run_once(rig), ok_finished())
    expect_steps(rig.fake, "prepare cutover verify cleanup verify verify")
    expect_slept(rig.clock, "30")
    assert_equal(_bounds_of(rig.fake.runs(), Step.VERIFY), "1000 1000 1000")


# Proves `promotion_ceiling_secs` ends the watcher as `Failed(after_commit)` with no `rollback`. Catches a watcher that outlives
# the ceiling, or that rolls back.
def test_the_promotion_ceiling_ends_the_watch_without_a_rollback() raises:
    var rig = _rig("run_ceiling")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.promotion_ceiling_secs = 100
    say_n(rig.fake, Step.VERIFY, PENDING(), 10)
    check_finished(rig.runner().run(order), failed(Phase.AFTER_COMMIT, Class.RELEASE))
    assert_equal(_count(rig.fake.steps(), Step.ROLLBACK), 0)
    expect_slept(rig.clock, "30 30 30 30")


def _watch_ends(name: String, reply: Reply, want: Finished) raises:
    var rig = _rig("run_watch_ends_" + name)
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, PENDING(), reply)
    check_finished(run_once(rig), want)
    assert_equal(_count(rig.fake.steps(), Step.ROLLBACK), 0)


# Proves a failed, deferred or halting `verify` while watching ends the update with the hook's class (or a halt), and runs
# nothing more. Catches a watcher that rolls back or hides what ended it.
def test_a_failure_while_watching_is_after_the_commit_and_never_a_rollback() raises:
    _watch_ends("fail", FAIL(), failed(Phase.AFTER_COMMIT, Class.RELEASE))
    _watch_ends("defer", DEFER(), failed(Phase.AFTER_COMMIT, Class.RELEASE))
    _watch_ends("killed", Reply.killed(), failed(Phase.AFTER_COMMIT, Class.RELEASE))
    _watch_ends("halt", HALT(), fin(Verdict.halt()))
    _watch_ends(
        "env", ENV_FAIL(), fin_why(Verdict.failed(Phase.AFTER_COMMIT, Class.ENVIRONMENT), "remote_down")
    )


# Proves an order for another update stops the watcher (and its live `verify`) and starts the next generation, the same order
# resumes, and another order during `cutover` is `Busy`. Catches a new order refused while only a watcher runs, or one that runs
# beside an update that is under way.
def test_a_new_order_stops_the_watcher_but_not_an_update() raises:
    var rig = _rig("run_new_order")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, PENDING(), PENDING())
    # Run 5 is the first `verify` of the watcher: the updater dies there.
    rig.fake.lose(5)
    assert_equal(run_error(rig.runner(), rig.order()).kind, RunError.LAUNCH)
    var next = rig.order()
    next.target_version = "3.0.0"
    rig.fake.clear()
    check_finished(rig.runner().run(next), ok_finished())
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-verify-1")
    assert_equal(rig.fake.runs()[0].unit, "updater-svc-prepare-2")

    var rig2 = _rig("run_busy")
    rig2.fake.lose(2)
    assert_equal(run_error(rig2.runner(), rig2.order()).kind, RunError.LAUNCH)
    var other = rig2.order()
    other.target_version = "3.0.0"
    var err = run_error(rig2.runner(), other)
    assert_equal(err.kind, RunError.BUSY)
    assert_equal(err.text, "svc")
    assert_equal(err.target, "2.0.0")
    assert_true("not finished" in String(err))
    check_finished(rig2.runner().run(rig2.order()), ok_finished())


# Proves a hook that needs a newer updater is deferred as `updater_old`, nothing runs and no record is made, and an order the
# updater satisfies runs. Catches an order for an updater that is too old being run.
def test_a_hook_that_needs_a_newer_updater_is_deferred() raises:
    var rig = _rig("run_protocol")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.min_updater_protocol = Optional[UInt32](UPDATER_PROTOCOL + 1)
    check_finished(rig.runner().run(order), fin_why(Verdict.deferred(None), "updater_old"))
    assert_equal(len(rig.fake.events()), 0)
    assert_false(Bool(rig.runner().last_result()))
    assert_false(Bool(lstat(join(rig.state, RECORD_FILE))))
    order.min_updater_protocol = Optional[UInt32](UPDATER_PROTOCOL)
    check_finished(rig.runner().run(order), ok_finished())


# Proves a tree changed before the first step halts the update with nothing run. Catches an artifact altered after it was
# verified being run.
def test_an_artifact_altered_after_verification_never_runs() raises:
    var rig = _rig("run_altered")
    if rig.place_is_open():
        return
    var order = rig.order()
    put(_data(rig), "data", "tampered")
    var got = rig.runner().run(order)
    check_finished(got, fin_why(Verdict.halt(), "artifact_changed"))
    assert_equal(len(rig.fake.events()), 0)
    check_finished(rig.runner().last_result().value(), got)


# Proves a tree altered by a step is caught before the next step runs, and no `rollback` from the altered tree runs either.
# Catches the check being made once.
def test_an_artifact_altered_between_steps_halts_before_the_next() raises:
    var rig = _rig("run_altered_between")
    if rig.place_is_open():
        return
    var runner = rig.runner_hooked(_TamperAt(Step.CUTOVER, _data(rig)))
    check_finished(runner.run(rig.order()), fin_why(Verdict.halt(), "artifact_changed"))
    expect_steps(rig.fake, "prepare cutover")


# Proves the check is made on resume: the updater dies in `cutover`, the tree is altered, and the resumed update stops the old
# unit and then halts without running the step again. Catches the check being skipped on resume.
def test_an_artifact_altered_while_the_updater_was_down_never_runs_on_resume() raises:
    var rig = _rig("run_altered_resume")
    if rig.place_is_open():
        return
    rig.fake.lose(2)
    var order = rig.order()
    assert_equal(run_error(rig.runner(), order).kind, RunError.LAUNCH)
    put(_data(rig), "data", "tampered")
    rig.fake.clear()
    assert_true(rig.runner().run(order).verdict.kind == VerdictKind.HALT)
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-cutover-1")
    assert_equal(len(rig.fake.steps()), 0)


# Proves the previous release's hook, from the previous release, runs `rollback` when the new hook cannot start; when that
# cannot start either, or there is no previous release, the host is a `halt`; a hook that does not start in any other step is a
# failed step. Catches a `rollback` that has no way out, or a fallback taken for another step.
def test_rollback_falls_back_to_the_previous_hook_only_when_the_new_one_cannot_start() raises:
    # The staged release carries no hook at all.
    var rig = _rig("run_fallback_missing")
    if rig.place_is_open():
        return
    unlink_hook(rig.new_dir)
    check_finished(run_once(rig), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    var runs = rig.fake.runs()
    assert_equal(len(runs), 1)
    assert_equal(String(runs[0].step.name()), "rollback")
    assert_equal(runs[0].executable, join(rig.old_dir, "hook"))

    # Neither release has one.
    var rig2 = _rig("run_fallback_neither")
    unlink_hook(rig2.new_dir)
    unlink_hook(rig2.old_dir)
    check_finished(run_once(rig2), fin(Verdict.halt()))
    assert_equal(len(rig2.fake.events()), 0)

    # No previous release.
    var rig3 = _rig("run_fallback_first_install")
    unlink_hook(rig3.new_dir)
    check_finished(rig3.runner().run(rig3.first_install()), fin(Verdict.halt()))

    # The launcher says the new hook did not start in `rollback`.
    var rig4 = _rig("run_fallback_nostart")
    say(rig4.fake, Step.PREPARE, FAIL())
    say(rig4.fake, Step.ROLLBACK, Reply.no_start())
    check_finished(run_once(rig4), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    var exes = String()
    var runs4 = rig4.fake.runs()
    for i in range(len(runs4)):
        if runs4[i].step == Step.ROLLBACK:
            exes += runs4[i].executable + "|"
    assert_equal(exes, join(rig4.new_dir, "hook") + "|" + join(rig4.old_dir, "hook") + "|")

    # A hook that does not start in any other step is a failed step, not a fallback.
    var rig5 = _rig("run_nostart_cutover")
    say(rig5.fake, Step.CUTOVER, Reply.no_start())
    check_finished(run_once(rig5), failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    expect_steps(rig5.fake, "prepare cutover rollback")


def unlink_hook(dir: String) raises:
    unlink(join(dir, "hook"))


# Proves a hook program of `../x` never runs, and the update fails as a hook that cannot start: the halt is the record's
# verdict, reached through a failed `prepare` and a `rollback` that could not start either. Catches a hook path that leads out of
# the release.
def test_a_hook_path_outside_the_release_never_runs() raises:
    var rig = _rig("run_hook_path")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.hook_binary = "../old/hook"
    var got = rig.runner().run(order)
    check_finished(got, fin(Verdict.halt()))
    assert_equal(len(rig.fake.events()), 0)
    check_finished(rig.runner().last_result().value(), got)
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "rollback")
    assert_true(rec.hook == HookSel.PREVIOUS)


# Proves a launcher failure stops the runner with the error, the step stays `running` in the record, and the next run stops the
# unit by name before it runs the step again; a stop that fails leaves the record as it was. Catches a launcher failure swallowed.
def test_a_launcher_failure_stops_the_runner_and_resume_stops_the_unit_first() raises:
    var rig = _rig("run_launcher_fails")
    if rig.place_is_open():
        return
    say(rig.fake, Step.CUTOVER, Reply.lost())
    var err = run_error(rig.runner(), rig.order())
    assert_equal(err.kind, RunError.LAUNCH)
    assert_true("launcher" in String(err))
    var rec = rig.record()
    assert_equal(String(rec.step.name()), "cutover")
    assert_equal(rec.state.kind, State.RUNNING)
    assert_false(Bool(rig.runner().last_result()))

    rig.fake.clear()
    check_finished(run_once(rig), ok_finished())
    var events = rig.fake.events()
    assert_equal(events[0].kind, Event.STOP)
    assert_equal(events[0].unit, "updater-svc-cutover-1")
    expect_steps(rig.fake, "cutover verify cleanup")
    check_finished(rig.runner().last_result().value(), ok_finished())

    # A stop that fails leaves the record as it was.
    var rig2 = _rig("run_stop_fails")
    rig2.fake.lose(2)
    assert_equal(run_error(rig2.runner(), rig2.order()).kind, RunError.LAUNCH)
    rig2.fake.fail_stops(1)
    assert_equal(run_error(rig2.runner(), rig2.order()).kind, RunError.LAUNCH)
    check_finished(run_once(rig2), ok_finished())


# Proves a record of a newer updater is refused with its schema and the file is not touched. Catches a record of a newer updater
# being changed or run.
def test_a_record_of_a_newer_schema_is_never_run_over() raises:
    var rig = _rig("run_newer")
    if rig.place_is_open():
        return
    var text = String('{"schema": 99}')
    put(rig.state, RECORD_FILE, text)
    var err = run_error(rig.runner(), rig.order())
    assert_equal(err.kind, RunError.RECORD_NEWER)
    assert_equal(err.schema, 99)
    assert_true("99" in String(err))
    var last = String()
    try:
        _ = rig.runner().last_result()
    except e:
        last = String(e)
    assert_true("99" in last)
    assert_equal(read_text(join(rig.state, RECORD_FILE)), text)
    assert_equal(len(rig.fake.events()), 0)


def _reboots(reboot: Bool, want: String) raises:
    var rig = _rig("run_reboot_" + String(reboot))
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.verify_secs = 1000
    # The updater dies in the first `verify` (run 3).
    rig.fake.lose(3)
    assert_equal(run_error(rig.runner(), order).kind, RunError.LAUNCH)
    rig.clock.advance(1200)
    if reboot:
        rig.clock.reboot("boot-b")
    rig.fake.clear()
    check_finished(rig.runner().run(order), ok_finished())
    assert_equal(_bounds_of(rig.fake.runs(), Step.VERIFY), want)


# Proves the monotonic clock restarting with a boot restarts a window begun in another boot, and in the same boot the time
# already spent is subtracted. Catches the verify window surviving a reboot as if the time had passed.
def test_the_verify_window_restarts_after_a_reboot() raises:
    _reboots(False, "400")
    _reboots(True, "1000")


# Proves the commit survives a crash: the updater dies after a `cutover` that reported `reversible: false`, and the verdict of
# the resumed update still says `after_commit`. Catches a resume that loses the record's memory of the commit.
def test_the_commit_survives_a_crash() raises:
    var rig = _rig("run_commit_resume")
    if rig.place_is_open():
        return
    say(rig.fake, Step.CUTOVER, IRREVERSIBLE_OK())
    say(rig.fake, Step.VERIFY, FAIL(), FAIL())
    rig.fake.lose(3)
    assert_equal(run_error(rig.runner(), rig.order()).kind, RunError.LAUNCH)
    check_finished(rig.runner().run(rig.order()), failed(Phase.AFTER_COMMIT, Class.RELEASE))


# Proves the runner hands out one watch: a unit armed through one handle is stopped by the dead-man given the other. Catches a
# runner that gives each handle its own watch.
def test_the_runner_hands_out_one_watch() raises:
    var rig = _rig("run_watch_handle")
    if rig.place_is_open():
        return
    var runner = rig.runner()
    runner.watch().arm("unit-x", 0)
    var man = DeadMan(runner.watch(), rig.fake.copy(), rig.clock.copy())
    assert_true(man.tick())
    assert_equal(strings_text(rig.fake.stops()), "unit-x")


# Proves an order that differs in the service, the target, the digest of the staged release or of the previous one is not the
# unfinished update (it is `Busy`), and only the same order resumes it. Catches an update taken for the one under way when it is
# not.
def test_only_the_same_order_resumes_an_unfinished_update() raises:
    var rig = _rig("run_same_order")
    if rig.place_is_open():
        return
    rig.fake.lose(2)
    assert_equal(run_error(rig.runner(), rig.order()).kind, RunError.LAUNCH)
    var service = rig.order()
    service.service = "other"
    var target = rig.order()
    target.target_version = "2.0.1"
    var staged = rig.order()
    staged.staged = Staged.seal(rig.old_dir)
    var first = rig.order()
    first.previous = None
    first.previous_version = None
    var previous = rig.order()
    previous.previous = Optional[Staged](Staged.seal(rig.new_dir))
    assert_equal(run_error(rig.runner(), service).kind, RunError.BUSY)
    assert_equal(run_error(rig.runner(), target).kind, RunError.BUSY)
    assert_equal(run_error(rig.runner(), staged).kind, RunError.BUSY)
    assert_equal(run_error(rig.runner(), first).kind, RunError.BUSY)
    assert_equal(run_error(rig.runner(), previous).kind, RunError.BUSY)
    check_finished(rig.runner().run(rig.order()), ok_finished())


# Proves an order for another target, or for another artifact, after `Succeeded` or `Failed` starts the next generation (its
# units are numbered 2). Catches a new order after a verdict being refused or run as the old generation.
def test_a_new_order_after_a_verdict_starts_the_next_generation() raises:
    var rig = _rig("run_generation_ok")
    if rig.place_is_open():
        return
    check_finished(run_once(rig), ok_finished())
    rig.fake.clear()
    var next = rig.order()
    next.target_version = "3.0.0"
    check_finished(rig.runner().run(next), ok_finished())
    assert_equal(rig.fake.runs()[0].unit, "updater-svc-prepare-2")
    assert_equal(len(rig.fake.stops()), 0)

    var rig2 = _rig("run_generation_failed")
    say(rig2.fake, Step.VERIFY, FAIL())
    check_finished(run_once(rig2), failed(Phase.GATE_RELEASE, Class.RELEASE))
    rig2.fake.clear()
    put(_data(rig2), "data", "a rebuilt release")
    var rebuilt = rig2.order()
    check_finished(rig2.runner().run(rebuilt), ok_finished())
    assert_equal(rig2.fake.runs()[0].unit, "updater-svc-prepare-2")


def _redelivered(name: String, verify: Reply) raises:
    var rig = _rig("run_redeliver_" + name)
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, verify)
    var order = rig.order()
    var first = rig.runner().run(order)
    rig.fake.clear()
    check_finished(rig.runner().run(order), first)
    check_finished(rig.runner().run(order), first)
    assert_equal(len(rig.fake.events()), 0)
    check_finished(rig.runner().last_result().value(), first)


# Proves an identical order delivered again after `Succeeded` or `Failed` gets the stored verdict and nothing runs, and a
# `Deferred` is run again. Catches an identical order run again after a verdict.
def test_a_redelivered_order_gets_the_stored_verdict_and_runs_nothing() raises:
    _redelivered("ok", OK())
    _redelivered("failed", FAIL())
    var rig = _rig("run_redeliver_deferred")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, DEFER())
    var order = rig.order()
    assert_true(rig.runner().run(order).verdict.kind == VerdictKind.DEFERRED)
    rig.fake.clear()
    check_finished(rig.runner().run(order), ok_finished())
    assert_equal(len(rig.fake.steps()), 4)


# Proves after `halt` nothing runs for the service, whatever the order, until `clear_halt`; clearing says whether there was a
# halt, and after it the next order runs. Catches a halt that a new order or the same one runs over.
def test_a_halt_holds_the_service_until_it_is_cleared() raises:
    var rig = _rig("run_halt_held")
    if rig.place_is_open():
        return
    assert_false(rig.runner().clear_halt())
    say(rig.fake, Step.PREPARE, HALT())
    var order = rig.order()
    check_finished(rig.runner().run(order), fin(Verdict.halt()))
    rig.fake.clear()
    var newer = rig.order()
    newer.target_version = "3.0.0"
    check_finished(rig.runner().run(order), fin(Verdict.halt()))
    check_finished(rig.runner().run(newer), fin(Verdict.halt()))
    assert_equal(len(rig.fake.events()), 0)
    assert_true(rig.runner().clear_halt())
    assert_false(rig.runner().clear_halt())
    check_finished(rig.runner().run(newer), ok_finished())
    assert_false(rig.runner().clear_halt())

    var rig2 = _rig("run_halt_clear_newer")
    put(rig2.state, RECORD_FILE, '{"schema": 99}')
    var failed_with = RunError.bad_order("none")
    try:
        _ = rig2.runner().clear_halt()
    except e:
        failed_with = e.copy()
    assert_equal(failed_with.kind, RunError.RECORD_NEWER)
    assert_equal(failed_with.schema, 99)


# Proves a `verify` resumed after its window has passed (a computed bound of 0) is not started, the update rolls back, and no run
# is unbounded. Catches the unbounded form leaking from `prepare` to another step.
def test_a_verify_whose_window_is_used_up_is_still_not_started() raises:
    var rig = _rig("run_window_gone")
    if rig.place_is_open():
        return
    var order = rig.order()
    rig.fake.lose(3)
    assert_equal(run_error(rig.runner(), order).kind, RunError.LAUNCH)
    rig.clock.advance(2000)
    rig.fake.clear()
    check_finished(rig.runner().run(order), failed(Phase.GATE_RELEASE, Class.RELEASE))
    expect_steps(rig.fake, "rollback")
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-verify-1")
    var runs = rig.fake.runs()
    for i in range(len(runs)):
        assert_false(runs[i].bound.is_unbounded)


# Proves a tree writable by group halts the update with nothing run (the parents and links are in the artifact tests). Catches a
# staged release that others can change being run.
def test_a_release_in_an_untrusted_place_never_runs() raises:
    var rig = _rig("run_untrusted")
    if rig.place_is_open():
        return
    var order = rig.order()
    chmod(rig.new_dir, 0o775)
    check_finished(rig.runner().run(order), fin_why(Verdict.halt(), "artifact_changed"))
    assert_equal(len(rig.fake.events()), 0)


# Proves the params file is the path the record names, the same for every step including those after a resume, and gone once the
# update has ended. Catches a params file that is not kept for the whole update or is left behind.
def test_the_params_file_lives_as_long_as_the_update() raises:
    var rig = _rig("run_params_life")
    if rig.place_is_open():
        return
    rig.fake.lose(3)
    assert_equal(run_error(rig.runner(), rig.order()).kind, RunError.LAUNCH)
    var rec = rig.record()
    assert_equal(rec.params, join(rig.state, "params.toml"))
    var before = read_text(rec.params)
    rig.fake.clear()
    check_finished(run_once(rig), ok_finished())
    var runs = rig.fake.runs()
    assert_true(len(runs) > 0)
    for i in range(len(runs)):
        assert_equal(runs[i].params_file, rec.params)
        assert_equal(runs[i].params, before)
    assert_false(Bool(lstat(rec.params)))


# Proves a state directory that others can read or write is refused before anything runs. Catches a params file held in a
# directory others can read or write.
def test_a_state_directory_open_to_others_is_refused() raises:
    var rig = _rig("run_open_state")
    if rig.place_is_open():
        return
    chmod(rig.state, 0o755)
    assert_equal(run_error(rig.runner(), rig.order()).kind, RunError.RECORD)
    assert_equal(len(rig.fake.events()), 0)


# Proves every step of an update, `rollback` included, is given `updater.artifact_digest` as `sha256:` and the digest of the
# artifact the order names (its tarball), which is not the digest of the unpacked tree. Catches a params file that names the
# staged tree instead of the artifact the updater verified.
def test_every_steps_params_file_names_the_verified_artifact() raises:
    var rig = _rig("run_params_digest")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, FAIL())
    var order = rig.order()
    assert_true(order.artifact_digest != order.staged.digest())
    _ = rig.runner().run(order)
    var runs = rig.fake.runs()
    assert_equal(len(runs), 4)
    assert_equal(_count(rig.fake.steps(), Step.ROLLBACK), 1)
    for i in range(len(runs)):
        _has(runs[i].params, '"updater.artifact_digest" = "sha256:' + order.artifact_digest + '"')


# Proves anything but 64 lower-case hex digits is refused as an artifact digest before anything runs. Catches an artifact digest
# that is not a sha256 being written to the hooks.
def test_an_artifact_digest_that_is_not_a_sha256_is_refused() raises:
    var rig = _rig("run_bad_artifact_digest")
    if rig.place_is_open():
        return
    var bad = List[String]()
    bad.append("")
    bad.append("abc")
    bad.append(repeat("AB", 32))
    bad.append(repeat("zz", 32))
    bad.append(repeat("ab", 33))
    for i in range(len(bad)):
        var order = rig.order()
        order.artifact_digest = bad[i].copy()
        var err = run_error(rig.runner(), order)
        assert_equal(err.kind, RunError.BAD_ORDER)
        assert_equal(String(err), "the order is not valid: the artifact digest")
    assert_equal(len(rig.fake.events()), 0)


# Proves a digest of 64 lower-case hex characters that has both digits and letters in it is accepted and the update runs. Catches
# a sha256 refused for its digits.
def test_an_artifact_digest_of_digits_and_letters_is_accepted() raises:
    var rig = _rig("run_digit_artifact_digest")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.artifact_digest = repeat("0123456789abcdef", 4)
    check_finished(rig.runner().run(order), ok_finished())
    assert_equal(len(rig.fake.runs()), 4)


# Proves a `retry_after_secs` of a billion is waited as the longest wait the runner allows, after a deferred `rollback`, a deferred
# `cleanup` and a pending promotion. Catches a hook parking the runner for years.
def test_a_huge_retry_after_is_clamped() raises:
    var huge_defer = Reply.exit(75, Optional[String]('{"retry_after_secs":1000000000}'))
    var huge_pending = Reply.exit(0, Optional[String]('{"promotion_pending":true,"retry_after_secs":1000000000}'))
    var rig = _rig("run_clamp_rollback")
    if rig.place_is_open():
        return
    say(rig.fake, Step.PREPARE, FAIL())
    say(rig.fake, Step.ROLLBACK, huge_defer, OK())
    # A window longer than the wait, so that the window does not cut it.
    var order = rig.order()
    order.bounds.rollback_defer_secs = 7200
    _ = rig.runner().run(order)
    expect_slept(rig.clock, "3600")

    var rig2 = _rig("run_clamp_cleanup")
    say(rig2.fake, Step.CLEANUP, huge_defer, OK())
    check_finished(run_once(rig2), ok_finished())
    expect_slept(rig2.clock, "3600")

    var rig3 = _rig("run_clamp_watch")
    say(rig3.fake, Step.VERIFY, PENDING(), huge_pending, OK())
    check_finished(run_once(rig3), ok_finished())
    expect_slept(rig3.clock, "3600")


# Proves an order that names another artifact digest is not the unfinished update (`Busy`), and after a verdict it starts the next
# generation instead of getting the stored verdict. Catches two tarballs with the same unpacked tree being one update.
def test_another_tarball_is_another_update_even_with_the_same_tree() raises:
    var rig = _rig("run_tarball_busy")
    if rig.place_is_open():
        return
    rig.fake.lose(2)
    var order = rig.order()
    assert_equal(run_error(rig.runner(), order).kind, RunError.LAUNCH)
    var other = rig.order()
    other.artifact_digest = repeat("cd", 32)
    assert_equal(run_error(rig.runner(), other).kind, RunError.BUSY)
    check_finished(rig.runner().run(order), ok_finished())
    rig.fake.clear()
    check_finished(rig.runner().run(order), ok_finished())
    assert_equal(len(rig.fake.events()), 0)
    check_finished(rig.runner().run(other), ok_finished())
    assert_equal(rig.fake.runs()[0].unit, "updater-svc-prepare-2")


# Proves the same order delivered again answers with the verdict and removes a params file the updater left between the verdict
# and the removal. Catches a params file left behind when the updater died there.
def test_a_redelivered_order_removes_a_params_file_left_behind() raises:
    var rig = _rig("run_params_leftover")
    if rig.place_is_open():
        return
    var order = rig.order()
    check_finished(rig.runner().run(order), ok_finished())
    put(rig.state, "params.toml", "left = 1\n")
    check_finished(rig.runner().run(order), ok_finished())
    assert_false(Bool(lstat(join(rig.state, "params.toml"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
