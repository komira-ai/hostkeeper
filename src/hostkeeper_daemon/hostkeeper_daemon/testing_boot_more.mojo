# =============================================================================
# testing_boot_more.mojo -- what the tests of the start pass's crash sweeps, its post-success watchers and its unstoppable steps
# share: the watched host, the threads of a start pass, a watcher's stop and a daemon's end, and the sweep over every write of a
# step record.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/tests/boot_sweep.rs, boot_watchers.rs and boot_unstopped.rs. It is library
# code because a Mojo test cannot share a helper file with another test; no production module imports it.
#
# Deviations from the Rust:
#   * `NativeHost::like(id, template)` is not ported, so a run of a sweep makes its host from scratch (`host_for`): the package
#     staged and a booted daemon's boot id written, as the template holds them. The sweep runs on one thread: Rust spreads the
#     points over eight threads (`spread`), which a host of the Mojo harness does not need to be told to be safe for.
#   * `rig.verdict(service)` of the Rust rig is an `Optional[Finished]` (the reason too); here that is `finished_of`.
#   * A closure that runs on a thread is a `Job`: `StartPass` (the start pass, its report in a `Slot`), `StopWatcher` (`Watchers.stop`)
#     and `DaemonEnd` (the end of the daemon: its last handle dropped on the thread).
# =============================================================================

from std.testing import assert_equal, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict
from hostkeeper_steps._sys import chmod, join, mkdir_p
from hostkeeper_steps.record import CrashPoint, Finished, RECORD_FILE, Record, State
from hostkeeper_steps.record_store import CrashGate
from hostkeeper_steps.resume import ResumeAction

from hostkeeper_daemon.boot import boot_pass
from hostkeeper_daemon.boot_types import BootReport, Outcome
from hostkeeper_daemon.ports import StoreSeam
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_launcher import StepReply
from hostkeeper_daemon.testing_manifest import manifest_with
from hostkeeper_daemon.testing_orders import BASE
from hostkeeper_daemon.testing_seams import crash_after_writing
from hostkeeper_daemon.testing_signal import Slot
from hostkeeper_daemon.testing_start import WatchEndText, watcher_ends
from hostkeeper_daemon.testing_threads import Job
from hostkeeper_daemon.watchers import WatchEnd, Watchers

comptime IRREVERSIBLE = '{"reversible":false}'
"""The last line of a step that reports nothing after it can be undone."""
comptime PENDING_LINE = '{"promotion_pending":true}'
"""The last line of a `verify` whose promotion is pending."""
comptime DEFER_LINE = '{"retry_after_secs":100}'
"""The last line of a step that defers."""


# ---- the results of the rig, as the Rust rig gives them ---------------------------------------------------------------------


def finished_of(rig: StdHost, service: String) -> Optional[Finished]:
    """How the update of `service` ended, with its reason; none while it is unfinished or there is no record."""
    try:
        var rec = rig.record(service)
        if rec.state.kind == State.FINISHED:
            return Optional[Finished](Finished(rec.state.verdict.copy(), rec.state.reason.copy()))
    except:
        pass
    return Optional[Finished]()


def same_finished(got: Optional[Finished], want: Finished, what: String) raises:
    """`got` is a verdict equal to `want`."""
    if not got:
        raise Error(what + ": no verdict, want " + String(want))
    assert_true(got.value() == want, what + ": " + String(got.value()) + ", want " + String(want))


def ok_finished() -> Finished:
    """`Succeeded` with no promotion pending and no reason."""
    return Finished(Verdict.succeeded(False), Optional[String]())


def after_commit() -> Finished:
    """`Failed(after_commit)` of class `release`, no reason."""
    return Finished(Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String]())


def halt_finished() -> Finished:
    """`Halt` with no reason."""
    return Finished(Verdict.halt(), Optional[String]())


def steps_are(got: List[Step], want: List[Step], what: String) raises:
    """The steps `got` are exactly `want`, in order."""
    assert_equal(len(got), len(want), what + ": the count")
    for i in range(len(got)):
        assert_true(got[i] == want[i], what + ": step " + String(i) + " is " + String(got[i]))


def has_step(steps: List[Step], step: Step) -> Bool:
    """Whether `step` is among `steps`."""
    for i in range(len(steps)):
        if steps[i] == step:
            return True
    return False


# ---- the threads a test runs ------------------------------------------------------------------------------------------------


struct StartPass(Job, Movable):
    """A start pass run on a thread of its own; its report is in the slot once it ended."""

    var daemon: TestDaemon
    var report: Slot[BootReport]

    def __init__(out self, var daemon: TestDaemon, report: Slot[BootReport]):
        self.daemon = daemon^
        self.report = report.copy()

    def run(mut self) raises:
        self.report.set(boot_pass(self.daemon))

    def describe(self) -> String:
        return "the start pass ended"


struct StopWatcher(Job, Movable):
    """`Watchers.stop` of one service on a thread of its own; what the watcher ended with is in the slot."""

    var watchers: Watchers
    var service: String
    var ended: Slot[WatchEnd]

    def __init__(out self, watchers: Watchers, service: String, ended: Slot[WatchEnd]):
        self.watchers = watchers.copy()
        self.service = service.copy()
        self.ended = ended.copy()

    def run(mut self) raises:
        var end = self.watchers.stop(name(self.service))
        if not end:
            raise Error("there was no watcher of " + self.service)
        self.ended.set(end.take())

    def describe(self) -> String:
        return "the watcher of " + self.service + " was stopped"


struct DaemonEnd(Job, Movable):
    """The end of a daemon on a thread of its own: the last handle of it is dropped there, which stops every watcher and waits
    for it."""

    var daemon: Optional[TestDaemon]

    def __init__(out self, var daemon: TestDaemon):
        self.daemon = Optional[TestDaemon](daemon^)

    def run(mut self) raises:
        self.daemon = Optional[TestDaemon]()

    def describe(self) -> String:
        return "the daemon ended"


# ---- the watched host -------------------------------------------------------------------------------------------------------


def watched(rig: StdHost) raises:
    """`web`'s update to 2.0.0, whose promotion ceiling is 100 seconds, reached the post-success watcher when the daemon died: its
    record is in the watcher."""
    var hook_lines = List[String]()
    hook_lines.append("promotion_ceiling_secs = 100")
    var ceiling = manifest_with("web", "2.0.0", hook_lines)
    rig.running("web", String(BASE))
    _ = rig.publish_manifest("web", "2.0.0", ceiling)
    _ = rig.booted()
    rig.launcher.replies("web", Step.VERIFY, StepReply(0, String(PENDING_LINE)))
    var record = join(join(rig.state, "web"), RECORD_FILE)
    var dying = rig.daemon().with_stores(crash_after_writing(record, String('"watching": {')))
    var reply = dying.order(rig.update("web", "2.0.0", 1))
    assert_true(reply.kind == Reply.INTERRUPTED, String(reply))
    var rec = rig.record("web")
    assert_true(Bool(rec.progress.watching), "the record is in the watcher")
    assert_equal(len(rig.launcher.steps("web")), 4)


def booted_watched(rig: StdHost) raises -> Tuple[TestDaemon, BootReport, WatchEndText]:
    """What `StdHost.booted` makes, and the party of the watcher of `web`: over once that watcher ends. It is set before the start
    pass, since only ends after it is set are seen."""
    mkdir_p(rig.state)
    chmod(rig.state, 0o700)
    var daemon = rig.daemon()
    var ends = watcher_ends(daemon.ctx.watchers)
    var report = boot_pass(daemon)
    return Tuple[TestDaemon, BootReport, WatchEndText](daemon^, report^, ends^)


def later_steps(rig: StdHost) -> List[Step]:
    """The steps the launcher ran for `web` after its first four."""
    var all = rig.launcher.steps("web")
    var out = List[Step]()
    for i in range(4, len(all)):
        out.append(all[i])
    return out^


def alert(kind: String, why: String) -> String:
    """The alert line of `web`."""
    return "hostkeeper daemon: level=error alert=" + kind + " service=web: " + why


# ---- the sweep ----------------------------------------------------------------------------------------------------------------

comptime SUCCESS = 0
"""The update runs to `Succeeded`."""
comptime ROLLED_BACK_BEFORE_COMMIT = 1
"""`verify` fails before the commit: the update is rolled back."""
comptime COMMITTED_THEN_VERIFY_FAILS = 2
"""`cutover` reports `reversible: false`, then `verify` fails."""
comptime DEFERRED = 3
"""`prepare` defers."""
comptime WATCHED = 4
"""`verify` reports the promotion pending, so the update is watched."""


def fixture_name(fixture: Int) -> String:
    """The fixture as the Rust `Debug` writes it."""
    if fixture == SUCCESS:
        return "Success"
    if fixture == ROLLED_BACK_BEFORE_COMMIT:
        return "RolledBackBeforeCommit"
    if fixture == COMMITTED_THEN_VERIFY_FAILS:
        return "CommittedThenVerifyFails"
    if fixture == DEFERRED:
        return "Deferred"
    return "Watched"


def _times(n: Int, value: Int) -> List[Int]:
    var out = List[Int]()
    for _ in range(n):
        out.append(value)
    return out^


def _lines(n: Int, text: String) -> List[String]:
    var out = List[String]()
    for _ in range(n):
        out.append(text.copy())
    return out^


def script(rig: StdHost, fixture: Int):
    """Scripts the hook of `web` for the fixture. A step run again answers as it did the first time, as a hook deciding from the
    world would."""
    ref launcher = rig.launcher
    if fixture == ROLLED_BACK_BEFORE_COMMIT:
        launcher.exits_seq("web", Step.VERIFY, _times(10, 1))
    elif fixture == COMMITTED_THEN_VERIFY_FAILS:
        launcher.replies_seq("web", Step.CUTOVER, _times(10, 0), _lines(10, String(IRREVERSIBLE)))
        launcher.exits_seq("web", Step.VERIFY, _times(10, 1))
    elif fixture == DEFERRED:
        launcher.replies_seq("web", Step.PREPARE, _times(10, 75), _lines(10, String(DEFER_LINE)))
    elif fixture == WATCHED:
        var texts = List[String]()
        texts.append(String(PENDING_LINE))
        texts.append(String())
        var codes = List[Int]()
        codes.append(0)
        codes.append(0)
        launcher.replies_seq("web", Step.VERIFY, codes, texts)


def host_for(fixture: Int, id: String) raises -> StdHost:
    """A host with `web` running its base version, `web`'s package 2.0.0 staged and a booted daemon's boot id written, and the hook
    of `web` scripted for the fixture."""
    var rig = StdHost.new(id)
    rig.add_staged("web", "2.0.0")
    _ = rig.booted()
    script(rig, fixture)
    return rig^


def point_label(at: CrashPoint) -> String:
    """The crash point as a word fit for a directory name."""
    return ("after" if at.kind == CrashPoint.AFTER_WRITE else "before") + String(at.n)


def baseline(fixture: Int) raises -> Tuple[Finished, Int]:
    """The verdict of the fixture run without a crash, and how many record writes it took."""
    var rig = host_for(fixture, "sweep-base-" + fixture_name(fixture))
    var count = CrashGate.never()
    var daemon = rig.daemon().with_stores(StoreSeam.crashing(count.copy()))
    var reply = daemon.order(rig.update("web", "2.0.0", 1))
    assert_true(reply.kind == Reply.FINISHED, fixture_name(fixture) + ": " + String(reply))
    _ = rig^
    return Tuple[Finished, Int](Finished(reply.verdict.copy(), reply.reason.copy()), count.before_writes())


def expected_cell(rec: Record) -> ResumeAction:
    """The cell of the table of design section 6.5 for a record of boot 1 read in boot 2: every step it holds as pending or running
    was cut off by the boot."""
    if rec.state.kind == State.FINISHED:
        return ResumeAction(ResumeAction.NOTHING_FINISHED)
    if Bool(rec.progress.watching):
        return ResumeAction(ResumeAction.WATCHER_RESTART)
    if rec.state.kind == State.DONE:
        return ResumeAction(ResumeAction.RECOMPUTE_NEXT)
    if rec.step == Step.PREPARE:
        return ResumeAction.rollback_then_deferred("rebooted")
    if rec.step == Step.CUTOVER:
        if rec.progress.committed:
            return ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT)
        return ResumeAction.rollback_then_failed(Phase.BEFORE_COMMIT)
    if rec.step == Step.VERIFY:
        if rec.progress.committed:
            return ResumeAction(ResumeAction.CONTINUE_VERIFY_FRESH_WINDOW)
        return ResumeAction.rollback_then_failed(Phase.GATE_RELEASE)
    return ResumeAction(ResumeAction.RERUN_STEP)


def by_the_table(action: ResumeAction) -> Optional[Finished]:
    """What the cell says the update ends as, none when the uninterrupted run decides."""
    if action.kind == ResumeAction.ROLLBACK_THEN_DEFERRED:
        return Optional[Finished](
            Finished(Verdict.deferred(Optional[UInt64]()), Optional[String](action.reason.copy()))
        )
    if action.kind == ResumeAction.ROLLBACK_THEN_FAILED:
        return Optional[Finished](Finished(Verdict.failed(action.phase, Class.RELEASE), Optional[String]()))
    return Optional[Finished]()


struct Crashed(Movable):
    """A fixture's update run by a daemon killed at a point: the host, the record the daemon left, and how many steps had run."""

    var rig: StdHost
    var found: Optional[Record]
    var before: Int

    def __init__(out self, var rig: StdHost, var found: Optional[Record], before: Int):
        self.rig = rig^
        self.found = found^
        self.before = before


def first_crash(fixture: Int, at: CrashPoint, id: String) raises -> Crashed:
    """The fixture's update run by a daemon killed at `at`."""
    var rig = host_for(fixture, id)
    var dying = rig.daemon().with_stores(StoreSeam.crashing(CrashGate.across(at)))
    var reply = dying.order(rig.update("web", "2.0.0", 1))
    var what = fixture_name(fixture) + " killed at " + String(at)
    assert_true(reply.kind == Reply.INTERRUPTED, what + ": " + String(reply))
    _ = dying^
    var before = len(rig.launcher.steps("web"))
    var found = Optional[Record]()
    try:
        found = Optional[Record](rig.record("web"))
    except:
        pass
    return Crashed(rig^, found^, before)


def settle(daemon: TestDaemon, report: BootReport) raises:
    """Waits for the watcher the start left, if it left one."""
    var web = report.services.get("web")
    if web and web.value().outcome.kind == Outcome.WATCHING:
        _ = daemon.ctx.watchers.wait(name("web"))


def check(rig: StdHost, found: Record, before: Int, want: Finished, what: String) raises:
    """The update ended as the table says for `found`, ran no committed step again and skipped no rollback."""
    var action = expected_cell(found)
    var table = by_the_table(action)
    var expected = table.value().copy() if table else want.copy()
    same_finished(finished_of(rig, "web"), expected, what)
    var after = List[Step]()
    var all = rig.launcher.steps("web")
    for i in range(before, len(all)):
        after.append(all[i])
    if found.progress.committed:
        assert_true(
            not has_step(after, Step.PREPARE) and not has_step(after, Step.CUTOVER),
            what + ": a committed step ran again, " + String(len(after)) + " steps after",
        )
    if table:
        assert_true(len(after) > 0 and after[0] == Step.ROLLBACK, what + ": the first step after is not rollback")


def crash_once(fixture: Int, at: CrashPoint, want: Finished) raises:
    """The fixture killed at `at`, the host rebooted and started: the update ends as the table says."""
    var what = fixture_name(fixture) + " killed at " + String(at)
    var crashed = first_crash(fixture, at, "sweep-" + fixture_name(fixture) + "-" + point_label(at))
    crashed.rig.reboot()
    var pair = crashed.rig.booted()
    var daemon = pair[0].copy()
    var report = pair[1].copy()
    settle(daemon, report)
    if not crashed.found:
        assert_true(report.services.of("web").outcome == Outcome.idle(), what + ": not idle")
        assert_equal(len(crashed.rig.launcher.steps("web")), crashed.before, what)
        return
    var found = crashed.found.value().copy()
    var action = report.services.of("web").action.copy()
    assert_true(Bool(action) and action.value() == expected_cell(found), what + ": the start's cell")
    check(crashed.rig, found, crashed.before, want, what)


def points(writes: Int) -> List[CrashPoint]:
    """Both crash points of each write from the first to the `writes`th."""
    var out = List[CrashPoint]()
    for n in range(1, writes + 1):
        out.append(CrashPoint.before_write(UInt64(n)))
        out.append(CrashPoint.after_write(UInt64(n)))
    return out^


def sweep(fixture: Int) raises:
    """The fixture killed at every write, then started: each ends as the table says."""
    var base = baseline(fixture)
    var want = base[0].copy()
    var writes = base[1]
    assert_true(writes >= 7, fixture_name(fixture) + ": " + String(writes) + " writes")
    var all = points(writes)
    for i in range(len(all)):
        crash_once(fixture, all[i], want)


def crash_during_start(fixture: Int, at: CrashPoint, want: Finished) raises:
    """The start after the boot killed at every write of its own, then a third start: the verdict is still the one the table gives
    the record the first start found."""
    var counted = first_crash(fixture, at, "sweep2-count-" + fixture_name(fixture) + "-" + point_label(at))
    if not counted.found:
        return
    var found = counted.found.value().copy()
    counted.rig.reboot()
    var count = CrashGate.never()
    var counting = counted.rig.daemon().with_stores(StoreSeam.crashing(count.copy()))
    var counted_report = boot_pass(counting)
    settle(counting, counted_report)
    _ = counting^
    start_killed_at_each(fixture, at, found, points(count.before_writes()), want)


def start_killed_at_each(fixture: Int, at: CrashPoint, found: Record, again: List[CrashPoint], want: Finished) raises:
    """The fixture killed at `at` and the host rebooted, with the start after the reboot killed at each of the points `again` in
    a run of its own; each run is then started a third time, and the update ends as the table says for `found`, the record the
    first start found."""
    for i in range(len(again)):
        var what = fixture_name(fixture) + " killed at " + String(at) + ", its start killed at " + String(again[i])
        var id = "sweep2-" + fixture_name(fixture) + "-" + point_label(at) + "-" + point_label(again[i])
        var run = first_crash(fixture, at, id)
        run.rig.reboot()
        var dying = run.rig.daemon().with_stores(StoreSeam.crashing(CrashGate.across(again[i])))
        var dying_report = boot_pass(dying)
        settle(dying, dying_report)
        _ = dying^
        var pair = run.rig.booted()
        var daemon = pair[0].copy()
        var report = pair[1].copy()
        settle(daemon, report)
        check(run.rig, found, run.before, want, what)
