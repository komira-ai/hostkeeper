# =============================================================================
# test_runner_record.mojo -- what the runner keeps in the step record and what it reads back of it: the deferrals and the cause of a
# failure, a record of a newer schema, the names the runner shares with kbf at its tag, the dead-man beside the runner, and the
# releases of the rig.
# =============================================================================
#
# The port of the runner tests of crates/hostkeeper-steps/tests/record_detail.rs
# (a_verify_that_fails_of_its_own_after_deferrals_is_reported_as_it_says,
# a_failure_keeps_its_reason_and_detail_through_a_rollback_that_says_its_own,
# a_deferral_is_on_disk_before_the_wait_and_counted_once_across_a_restart,
# an_abort_read_before_the_wait_of_a_deferral_ends_the_update_without_it and verify_that_defers_past_the_window_rolls_back), of the
# runner's part of a_newer_kbf_record_is_read_only and of constants_match_kbf_at_the_tag (the runner's constants and the links of
# `Layout`) of crates/hostkeeper-steps/tests/kbf_tag.rs, of the two tests of crates/hostkeeper-steps/tests/deadman.rs that run the
# runner (a_verify_past_the_window_is_stopped_and_the_update_rolls_back and a_step_past_its_own_bound_is_stopped), and of
# the_rigs_two_releases_differ of crates/hostkeeper-steps/tests/artifact.rs.
#
# The two tests of record_detail.rs that run the runner through a verify window (a_verify_cut_off_by_its_window_after_deferrals_is_
# reported_with_the_last_one and a_window_that_ends_on_a_deferral_says_so_in_words) are in test_runner_window.mojo, and the rest of
# record_detail.rs, kbf_tag.rs, deadman.rs and artifact.rs is in the test file of its module.
#
# Changes from the Rust: the gate that kills the updater at the first write that leaves a deferral on disk, which the Rust makes of a
# closure reading the file, is a `CrashGate.at()` the point of which the test finds first by playing the update once with a gate that
# stops nowhere (`CrashGate.file_at` gives the record as it was durable at each point); the clock that asks the runner to abort
# holds the `AbortHandle` the runner reads (`StepRunner.with_abort`) where the Rust holds the runner itself; the dead-man of the two
# deadman.rs tests is called by the hook of the fake launcher at the moment the step runs (`RunHook.on_run`), as the Rust calls it
# from the effect, on the watch the runner was given (`StepRunner.with_watch`), and what its ticks say is noted and compared after
# the run.
#
# Files read: golden/kbf-v0.0.64/newer-schema.json (staged from //crates/hostkeeper-steps:tests/fixtures/kbf-v0.0.64).
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import join, list_names, lstat, mkdir, read_text, readlink
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.clock import BootId, BootIdError, Stamp, StepClock
from hostkeeper_steps.deadman import DeadMan, Watch
from hostkeeper_steps.fakes import FakeClock, FakeLauncher, Flag, HookedFake, Notes, Reply, RunHook, scratch
from hostkeeper_steps.fakes import DEFER
from hostkeeper_steps.launcher import StepCall
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.order import (
    DEFAULT_RETRY_SECS,
    MAX_RETRY_SECS,
    REASON_ABORTED,
    REASON_ARTIFACT_CHANGED,
    REASON_HALT_CLEARED,
    REASON_VERIFY_DEADLINE,
    UPDATER_PROTOCOL,
    WATCH_POLL_SECS,
    AbortHandle,
    RunError,
)
from hostkeeper_steps.record import CrashPoint, Deferrals, Finished, Loaded, RECORD_FILE, State
from hostkeeper_steps.record_json import record_from_json
from hostkeeper_steps.record_store import CrashGate, RecordStore
from hostkeeper_steps.rig import (
    Rig,
    RunLog,
    check_finished,
    expect_slept,
    expect_steps,
    fin,
    fin_why,
    ok_finished,
    put,
    run_error,
    say,
    strings_text,
)
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch


def _rig(name: String) raises -> Rig:
    return Rig.new(test_tmpdir(), "runr_" + name)


def _busy() -> Reply:
    """A deferral of `verify` for the environment's fault, as tierstore's hook writes one: the node's mount provider is busy."""
    return Reply.exit(
        75,
        Optional[String](
            '{"class":"environment","reason":"provider_busy","retry_after_secs":100,"detail":"the tree was not made: too many'
            + ' placements"}'
        ),
    )


def _finished(phase: Phase, class_: Class, reason: String) -> Finished:
    return fin_why(Verdict.failed(phase, class_), reason)


def _verify_bounds(rig: Rig) -> String:
    """The seconds of the bound of each run of `verify`, separated by a space."""
    var runs = rig.fake.runs()
    var out = String()
    for i in range(len(runs)):
        if runs[i].step == Step.VERIFY:
            if out.byte_length() > 0:
                out += " "
            out += String(runs[i].bound.secs)
    return out^


# Proves a `verify` that defers for the environment and then fails of its own inside the window is reported as its line says (the
# release's class, its own reason and detail), and one stopped by its own bound while the window still has time is the release's
# failure with no reason. Catches the class rule reaching past the window.
def test_a_verify_that_fails_of_its_own_after_deferrals_is_reported_as_it_says() raises:
    var rig = _rig("deferrals_then_fail")
    if rig.place_is_open():
        return
    var failed = Reply.exit(
        1, Optional[String]('{"class":"release","reason":"wrong_build","detail":"the gauge says 0.3.211"}')
    )
    say(rig.fake, Step.VERIFY, _busy(), failed)
    check_finished(rig.runner().run(rig.order()), _finished(Phase.GATE_RELEASE, Class.RELEASE, "wrong_build"))
    assert_equal(rig.record().finished_detail().value(), "the gauge says 0.3.211")

    var rig2 = _rig("deferrals_then_hung")
    var order = rig2.order()
    order.bounds.verify_secs = 50
    say(rig2.fake, Step.VERIFY, _busy(), Reply.killed())
    check_finished(rig2.runner().run(order), fin(Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE)))
    assert_false(Bool(rig2.record().finished_detail()))


def _cause_case(name: String, step: Step, line: String, want: Finished, detail: String) raises:
    """`step` fails saying `line`; a `rollback` defers once with a text of its own and then says a reason of its own."""
    var draining = Reply.exit(
        75,
        Optional[String]('{"reason":"draining","retry_after_secs":10,"detail":"the old instance drains"}'),
    )
    var rolled_back = Reply.exit(0, Optional[String]('{"reason":"rolled_back"}'))
    var rig = _rig("cause_" + name)
    say(rig.fake, step, Reply.exit(1, Optional[String](line)))
    say(rig.fake, Step.ROLLBACK, draining, rolled_back)
    check_finished(rig.runner().run(rig.order()), want)
    expect_slept(rig.clock, "10")
    var rec = rig.record()
    assert_equal(rec.finished_detail().value(), detail)
    assert_false(Bool(rec.progress.cause))


# Proves a `verify` that fails at once, and a `prepare` that fails, each saying why, followed by a `rollback` that defers once with a
# text of its own and then succeeds saying a reason of its own, are reported with the reason and the detail of the step that failed,
# and the record keeps no cause. Catches the cause of a failure lost to the `rollback` that follows it.
def test_a_failure_keeps_its_reason_and_detail_through_a_rollback_that_says_its_own() raises:
    var first = _rig("cause_place")
    if first.place_is_open():
        return
    _cause_case(
        "verify",
        Step.VERIFY,
        '{"class":"release","reason":"wrong_build","detail":"the gauge says 0.3.211"}',
        _finished(Phase.GATE_RELEASE, Class.RELEASE, "wrong_build"),
        "the gauge says 0.3.211",
    )
    _cause_case(
        "prepare",
        Step.PREPARE,
        '{"class":"environment","reason":"config_missing","detail":"no /etc/tierstore/node.toml"}',
        _finished(Phase.BEFORE_COMMIT, Class.ENVIRONMENT, "config_missing"),
        "no /etc/tierstore/node.toml",
    )


def _first_deferral_write() raises -> UInt64:
    """The number of the first write of the record that leaves a `verify` done and a deferral counted: the update is played once
    with a gate that stops nowhere, which keeps the record as it was durable after each write."""
    var rig = _rig("deferrals_probe")
    say(rig.fake, Step.VERIFY, _busy())
    var gate = CrashGate.never()
    _ = rig.runner_gated(gate).run(rig.order())
    for n in range(1, gate.before_writes() + 1):
        var bytes = gate.file_at(CrashPoint.after_write(UInt64(n)))
        if not bytes:
            continue
        var text = String(unsafe_from_utf8=Span(bytes.value()))
        var rec = record_from_json(text)
        if rec.state.kind == State.DONE and Bool(rec.progress.deferrals):
            return UInt64(n)
    raise Error("no write of the record left a deferral on disk")


# Proves the record is written with the deferral counted before the runner waits (the heartbeat reads it there), and an updater that
# dies just after that write and runs the order again counts the same run of `verify` once, and waits the 100 seconds the deferral
# asked for only then. Catches a deferral that is only on disk once the wait is over, and one counted twice.
def test_a_deferral_is_on_disk_before_the_wait_and_counted_once_across_a_restart() raises:
    var rig = _rig("deferrals_on_disk")
    if rig.place_is_open():
        return
    var n = _first_deferral_write()
    say(rig.fake, Step.VERIFY, _busy())
    var points = List[CrashPoint]()
    points.append(CrashPoint.after_write(n))
    var order = rig.order()
    var died = run_error(rig.runner_gated(CrashGate.at(points)), order)
    assert_equal(died.kind, RunError.RECORD)
    expect_slept(rig.clock, "")
    var rec = rig.record()
    assert_true(rec.state.kind == State.DONE)
    assert_equal(Int(rec.state.code.value()), 75)
    var since = Stamp(Optional[BootId](BootId.new("a test", "boot-a")), 1000)
    var want = Deferrals(
        1,
        since^,
        Class.ENVIRONMENT,
        Optional[String]("provider_busy"),
        Optional[String]("the tree was not made: too many placements"),
        1,
    )
    assert_true(rec.progress.deferrals.value() == want)
    check_finished(rig.runner().run(order), ok_finished())
    expect_slept(rig.clock, "100")
    assert_equal(Int(rig.record().progress.deferrals.value().count), 1)


struct _AbortingClock(StepClock, Copyable, Movable):
    """A clock that asks the runner, once armed, to abort its update at the next read of the boot id: a read the runner makes as
    it stamps a deferral of `verify`, after the run ended and before the record is written for the wait. What the ask answered is
    noted."""

    var inner: FakeClock
    var armed: Flag
    var handle: AbortHandle
    var store: RecordStore
    var seen: Notes

    def __init__(out self, inner: FakeClock, armed: Flag, handle: AbortHandle, store: RecordStore, seen: Notes):
        self.inner = inner.copy()
        self.armed = armed.copy()
        self.handle = handle.copy()
        self.store = store.copy()
        self.seen = seen.copy()

    def mono_secs(self) -> UInt64:
        return self.inner.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        if self.armed.swap(False):
            try:
                var asked = self.handle.ask(self.store)
                if asked:
                    self.seen.add("asked")
                else:
                    self.seen.add("nothing to abort")
            except e:
                self.seen.add("failed: " + String(e))
        return self.inner.boot_id()

    def sleep_secs(self, secs: UInt64):
        self.inner.sleep_secs(secs)


# Proves an abort asked as a `verify` deferral is read, before the wait, is read by the write that puts the deferral on disk, and the
# update is closed `aborted_by_operator` with no wait and nothing more run. Catches a runner that waits out a deferral of an update an
# abort has already ended.
def test_an_abort_read_before_the_wait_of_a_deferral_ends_the_update_without_it() raises:
    var rig = _rig("deferrals_aborted")
    if rig.place_is_open():
        return
    say(rig.fake, Step.VERIFY, _busy())
    var armed = Flag(False)
    var seen = Notes()
    var handle = AbortHandle()
    var runner = StepRunner[HookedFake[RunLog], _AbortingClock, NoSwitch, NoBuiltin](
        HookedFake(rig.fake, RunLog(Notes(), Step.VERIFY, armed)),
        _AbortingClock(rig.clock, armed, handle, rig.store(), seen),
        rig.store(),
        NoSwitch(),
        NoBuiltin(),
    ).with_abort(handle)
    check_finished(runner.run(rig.order()), fin_why(Verdict.halt(), String(REASON_ABORTED)))
    assert_equal(len(seen.lines()), 1)
    assert_equal(seen.lines()[0], "asked")
    expect_slept(rig.clock, "")
    expect_steps(rig.fake, "prepare cutover verify")
    assert_equal(Int(rig.record().progress.deferrals.value().count), 1)


# Proves a `verify` that keeps deferring past `verify_deadline_secs` is followed by `rollback`, each run is bounded by the time the
# window has left, and it is reported with the reason `verify_deadline` when its deferrals gave none. Catches a verify window that is
# not enforced.
def test_verify_that_defers_past_the_window_rolls_back() raises:
    var rig = _rig("run_window")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.verify_deadline_secs = 250
    say(rig.fake, Step.VERIFY, DEFER(), DEFER(), DEFER(), DEFER())
    check_finished(
        rig.runner().run(order), _finished(Phase.GATE_RELEASE, Class.RELEASE, String(REASON_VERIFY_DEADLINE))
    )
    assert_equal(_verify_bounds(rig), "250 150 50")
    var steps = rig.fake.steps()
    assert_true(steps[len(steps) - 1] == Step.ROLLBACK)
    expect_slept(rig.clock, "100 100")


def _runner_error_kind(rig: Rig, what: String) -> Int:
    """The kind of the error `last_result` (`what` `last_result`) or `clear_halt` (`clear_halt`) of the rig's runner stops with,
    -1 when it does not."""
    try:
        if what == "last_result":
            _ = rig.runner().last_result()
        else:
            _ = rig.runner().clear_halt()
    except e:
        return e.kind
    return -1


# Proves a record of a newer schema is never run over, rewritten or answered as if it were ours: it loads as `Newer`, `run`,
# `last_result` and `clear_halt` each refuse it with its schema (and `run` with the text that says so), the file keeps its bytes,
# nothing else appears beside it and no step runs. Catches a record of a newer schema run over or rewritten by the runner.
def test_a_newer_kbf_record_is_read_only_for_the_runner() raises:
    var rig = _rig("kbf_newer")
    if rig.place_is_open():
        return
    var text = read_text("golden/kbf-v0.0.64/newer-schema.json")
    put(rig.state, String(RECORD_FILE), text)
    assert_true(rig.store().load() == Loaded.newer(2))

    var err = run_error(rig.runner(), rig.order())
    assert_equal(err.kind, RunError.RECORD_NEWER)
    assert_equal(Int(err.schema), 2)
    assert_equal(String(err), "the step record has schema 2, newer than this updater writes")
    assert_equal(_runner_error_kind(rig, "last_result"), RunError.RECORD_NEWER)
    assert_equal(_runner_error_kind(rig, "clear_halt"), RunError.RECORD_NEWER)

    assert_equal(read_text(join(rig.state, String(RECORD_FILE))), text)
    var names = list_names(rig.state)
    assert_equal(len(names), 1)
    assert_equal(names[0], String(RECORD_FILE))
    assert_equal(len(rig.fake.events()), 0)


# Proves the numbers and texts of the runner that a host or a unit sees are what kbf had at the tag, and the links of the binary
# directory: `current` and `previous` are at their places, and staging and switching two versions leaves both staged and the links
# at the last and the one before. Catches a runner constant, or a link of the layout, that changed from what kbf had.
def test_the_runners_constants_and_the_layouts_links_match_kbf_at_the_tag() raises:
    assert_equal(UPDATER_PROTOCOL, UInt32(1))
    assert_equal(DEFAULT_RETRY_SECS, UInt64(60))
    assert_equal(WATCH_POLL_SECS, UInt64(30))
    assert_equal(MAX_RETRY_SECS, UInt64(3600))
    assert_equal(String(REASON_ARTIFACT_CHANGED), "artifact_changed")
    assert_equal(String(REASON_HALT_CLEARED), "halt_cleared")

    var fixed = Layout.new("/opt/updater")
    assert_equal(fixed.current_path(), "/opt/updater/current")
    assert_equal(fixed.previous_path(), "/opt/updater/previous")

    var dir = scratch(test_tmpdir(), "runr_kbf_layout")
    var bin = join(dir, "bin")
    mkdir(bin)
    put(dir, "updater", "binary")
    var source = join(dir, "updater")
    var layout = Layout.new(bin)
    var versions: List[String] = ["1.0.0", "2.0.0"]
    for version in versions:
        layout.stage(version, source)
        layout.switch(version)
    for version in versions:
        var found = lstat(join(join(bin, "versions"), version))
        assert_true(Bool(found))
        assert_true(found.value().kind == FileKind.REGULAR)
    assert_equal(readlink(join(bin, "current")), "versions/2.0.0")
    assert_equal(readlink(join(bin, "previous")), "versions/1.0.0")


struct _Ticks(RunHook, Copyable, Movable):
    """Calls the dead-man as `step` runs: the clock is moved by `first` seconds (when it is not 0) and the dead-man ticks, and then,
    when `second` is not 0, the clock is moved by `second` seconds and it ticks again. What each tick said is noted."""

    var step: Step
    var man: DeadMan[FakeLauncher, FakeClock]
    var clock: FakeClock
    var first: UInt64
    var second: UInt64
    var seen: Notes

    def __init__(
        out self,
        step: Step,
        man: DeadMan[FakeLauncher, FakeClock],
        clock: FakeClock,
        first: UInt64,
        second: UInt64,
        seen: Notes,
    ):
        self.step = step
        self.man = man.copy()
        self.clock = clock.copy()
        self.first = first
        self.second = second
        self.seen = seen.copy()

    def _tick(self):
        try:
            if self.man.tick():
                self.seen.add("stopped")
            else:
                self.seen.add("left alone")
        except e:
            self.seen.add("failed: " + String(e))

    def on_run(self, call: StepCall, run: Int):
        if call.invocation.step == self.step:
            self.clock.advance(self.first)
            self._tick()
            if self.second != 0:
                self.clock.advance(self.second)
                self._tick()

    def decide(self, step: Step) -> Optional[Reply]:
        return None


# Proves a verify allowed 1000 seconds by its own bound but only 300 by the window is stopped by the dead-man at 300 (a tick at 299
# leaves it alone, the one at 300 stops it); the stopped step ends with no code and the update rolls back, as a failure of the
# release before the commit's gate, with the unit of the verify stopped once and `rollback` the last step. Catches a verify window
# that is not enforced by the daemon.
def test_a_verify_past_the_window_is_stopped_and_the_update_rolls_back() raises:
    var rig = _rig("dm_window")
    if rig.place_is_open():
        return
    var order = rig.order()
    order.bounds.verify_deadline_secs = 300
    var watch = Watch()
    var man = DeadMan(watch, rig.fake.copy(), rig.clock.copy())
    say(rig.fake, Step.VERIFY, Reply.killed())
    var seen = Notes()
    var runner = rig.runner_hooked(_Ticks(Step.VERIFY, man, rig.clock, 299, 1, seen)).with_watch(watch)
    var got = runner.run(order)
    assert_true(got.verdict == Verdict.failed(Phase.GATE_RELEASE, Class.RELEASE))
    assert_equal(len(seen.lines()), 2)
    assert_equal(seen.lines()[0], "left alone")
    assert_equal(seen.lines()[1], "stopped")
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-verify-1")
    var steps = rig.fake.steps()
    assert_true(steps[len(steps) - 1] == Step.ROLLBACK)


# Proves a `cutover` that passes its own bound is stopped by the dead-man whatever the rest of the updater does, and the update
# fails before the commit with the unit of the cutover stopped. Catches a step bound that only the launcher knows.
def test_a_step_past_its_own_bound_is_stopped() raises:
    var rig = _rig("dm_bound")
    if rig.place_is_open():
        return
    var watch = Watch()
    var man = DeadMan(watch, rig.fake.copy(), rig.clock.copy())
    say(rig.fake, Step.CUTOVER, Reply.killed())
    var seen = Notes()
    var runner = rig.runner_hooked(_Ticks(Step.CUTOVER, man, rig.clock, 300, 0, seen)).with_watch(watch)
    var got = runner.run(rig.order())
    assert_true(got.verdict == Verdict.failed(Phase.BEFORE_COMMIT, Class.RELEASE))
    assert_equal(len(seen.lines()), 1)
    assert_equal(seen.lines()[0], "stopped")
    assert_equal(strings_text(rig.fake.stops()), "updater-svc-cutover-1")


# Proves the rig's two staged releases hash differently. Catches the two releases hashing alike, which would hide a swap of one for
# the other.
def test_the_rigs_two_releases_differ() raises:
    var rig = _rig("art_rig")
    assert_true(tree_digest(rig.new_dir) != tree_digest(rig.old_dir))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
