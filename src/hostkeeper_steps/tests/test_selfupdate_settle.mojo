# =============================================================================
# test_selfupdate_settle.mojo -- the updater's own update until its new binary has
# run: the step record waits for the restart, the next start settles it, a fallback
# marks the version bad.
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/selfupdate_settle.rs, but for the tests that
# are the runner's, the bad list's or the record's:
#   * `a_held_success_is_returned_and_left_for_the_new_binary` and
#     `a_record_that_waits_for_the_restart_is_not_an_unfinished_update` need the runner (the
#     second the resume table too) and are in test_runner_resume.mojo;
#   * the three bad-versions tests (`the_list_of_bad_versions_keeps_the_last_versions_added`,
#     `a_list_of_bad_versions_that_cannot_be_used_is_an_error_naming_it`,
#     `a_record_and_a_bad_list_with_unknown_keys_still_load`) are in test_bad_versions.mojo;
#   * `a_record_with_awaiting_restart_loads_in_the_old_reader_shape` and
#     `only_the_deferrals_of_an_old_updater_are_cleared` test the record alone and are in
#     test_record_fixtures.mojo (`test_a_record_with_awaiting_restart_loads_in_the_old_reader_shape`) and test_record_ops.mojo
#     (`test_clear_updater_old_removes_only_a_deferral_a_newer_updater_clears` and
#     `test_a_record_that_is_not_cleared_keeps_its_bytes`).
#
# The closure `before_confirm` of the Rust is a `BeforeConfirm`: `_Fails` (the closure that
# returns an error) and `_Seen` (the closure that looks at the record and keeps what it saw).
# The count of the record's writes is the crash gate's `before_writes` (the Rust counted the
# `BeforeWrite` points in a closure).
#
# A test that stages a release (`Staged.check`) passes only where the scratch directory and every
# directory above it are closed to group and others and owned by this user or root; where that is
# not so the test says why and stops (`_place_is_open`).
#
# No fixture file is read.
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Step, Verdict

from hostkeeper_steps._sys import (
    chmod,
    geteuid,
    join,
    lstat,
    mkdir,
    mkdir_p,
    read_file,
    real_path,
    remove_tree,
    unlink_if_there,
)
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.bad import BAD_VERSIONS_FILE, BadVersions, BadVersionsError
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.record import (
    REASON_SELF_UPDATE_FALLBACK,
    RECORD_FILE,
    SCHEMA,
    AwaitingRestart,
    CrashPoint,
    Finished,
    HookSel,
    Loaded,
    Progress,
    Record,
    Settlement,
    State,
)
from hostkeeper_steps.record_store import CrashGate, RecordError, RecordStore
from hostkeeper_steps.selfupdate import BeforeConfirm, FollowOn, follow_on, settle, settle_with

comptime UPDATER = "bin/updater"
"""The updater binary of a release, in its own staged tree."""


struct _Fails(BeforeConfirm, Copyable, Movable):
    """The closure that returns an error."""

    def __init__(out self):
        pass

    def before_confirm(mut self) raises SelfUpdateError:
        raise SelfUpdateError.no_update("hook")


struct _Seen(BeforeConfirm, Movable):
    """The closure that looks at the record when the settlement calls it and keeps the wait it saw."""

    var state: String
    var seen: List[Optional[AwaitingRestart]]

    def __init__(out self, state: String):
        self.state = state.copy()
        self.seen = List[Optional[AwaitingRestart]]()

    def before_confirm(mut self) raises SelfUpdateError:
        var loaded: Loaded
        try:
            loaded = RecordStore(self.state).load()
        except e:
            raise SelfUpdateError.from_record(e)
        var rec = loaded.record.take()
        self.seen.append(rec.progress.awaiting_restart.copy())


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "ss_" + name))
    chmod(dir, 0o755)
    return dir^


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _binary(dir: String, name: String, text: String) raises -> String:
    """A file `name` of `dir` holding `text`; its path."""
    var path = join(dir, name)
    _put(path, text)
    return path^


def _release(dir: String, name: String, text: String) raises -> Staged:
    """A release tree under `dir` whose updater binary holds `text`, sealed."""
    var tree = join(dir, "release-" + name)
    mkdir_p(join(tree, "bin"))
    chmod(tree, 0o755)
    chmod(join(tree, "bin"), 0o755)
    _put(join(tree, UPDATER), text)
    chmod(join(tree, UPDATER), 0o644)
    return Staged.seal(tree)


def _place_is_open(dir: String) raises -> Bool:
    """Whether `dir`, or a directory above it, is not a directory closed to group and others and owned by this user or
    root: the tests that pass `check` cannot pass there. Says why, as a skip does."""
    var me = geteuid()
    var parts = List[String]()
    for piece in dir.split("/"):
        var part = String(piece)
        if part.byte_length() > 0:
            parts.append(part^)
    var at = String("/")
    var i = 0
    while True:
        var found = lstat(at)
        var closed = False
        if found:
            var st = found.value()
            closed = st.kind == FileKind.DIRECTORY and (st.mode & 0o022) == 0 and (st.uid == me or st.uid == 0)
        if not closed:
            print("skipped: " + at + " is not a directory closed to group and others and owned by this user or root")
            return True
        if i == len(parts):
            return False
        at = join(at, parts[i])
        i += 1


def _rep(text: String, n: Int) -> String:
    """`text` `n` times."""
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _ok() -> Finished:
    return Finished(Verdict.succeeded(False), None)


def _steps_ran(version: String) -> Record:
    """The step record of the updater's own update to `version` whose steps ran, as the runner leaves it when it holds the
    success back: `done` at `cleanup`, unfinished."""
    var progress = Progress()
    progress.committed = True
    var rec = Record(
        SCHEMA,
        "hostkeeper",
        version,
        _rep("ab", 32),
        _rep("cd", 32),
        Optional[String](_rep("ef", 32)),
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
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart(version.copy(), False, None, None, None)
    )
    return rec^


def _handed_over(var rec: Record, version: String) -> Record:
    """`rec` waiting for the restart into `version` by a hand-over: `next` names it, no start yet."""
    rec.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart(
            version.copy(), False, None, Optional[String](version.copy()), Optional[UInt32](UInt32(0))
        )
    )
    return rec^


def _fell_back() -> State:
    return State.finished(
        Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE),
        Optional[String](String(REASON_SELF_UPDATE_FALLBACK)),
    )


def _confirmed() -> State:
    return State.finished(Verdict.succeeded(False), None)


struct _Host(Movable):
    """A host whose updater runs `v1` (staged, `current`), with a state directory and the release of `v2`."""

    var dir: String
    var layout: Layout
    var state: String
    var v2: Staged

    def __init__(out self, dir: String) raises:
        var layout = Layout.new(join(dir, "bin"))
        layout.stage("v1", _binary(dir, "a", "a"))
        layout.switch("v1")
        var state = join(dir, "state")
        mkdir_p(state)
        self.v2 = _release(dir, "v2", "b")
        self.dir = dir.copy()
        self.layout = layout^
        self.state = state^

    def store(self) -> RecordStore:
        return RecordStore(self.state)

    def counted(self, gate: CrashGate) -> RecordStore:
        """The store, every write counted by `gate`."""
        return RecordStore(self.state).with_crash_gate(gate)

    def stopped(self, point: CrashPoint) -> RecordStore:
        """The store, stopped at `point`."""
        var points = List[CrashPoint]()
        points.append(point)
        return RecordStore(self.state).with_crash_gate(CrashGate.at(points))

    def record(self) raises -> Record:
        var loaded = self.store().load()
        assert_equal(loaded.kind, Loaded.CURRENT)
        return loaded.record.take()

    def current(self) raises -> String:
        var current = self.layout.current()
        if current:
            return current.value()
        return "-"

    def next(self) raises -> String:
        var next = self.layout.next()
        if next:
            return next.value()
        return "-"

    def bad(self) raises -> List[String]:
        return BadVersions.load(self.state).versions()

    def follow(self, store: RecordStore) raises -> FollowOn:
        return follow_on(_ok(), store, self.layout, "v1", "v2", self.v2, String(UPDATER), Optional[String]())

    def follow_err(self, store: RecordStore) -> Optional[SelfUpdateError]:
        try:
            _ = follow_on(_ok(), store, self.layout, "v1", "v2", self.v2, String(UPDATER), Optional[String]())
        except e:
            return Optional[SelfUpdateError](e.copy())
        return None

    def settle(self, store: RecordStore, running: String) raises -> Settled:
        return settle(self.layout, store, running)

    def settle_err(self, store: RecordStore, running: String) -> Optional[SelfUpdateError]:
        try:
            _ = settle(self.layout, store, running)
        except e:
            return Optional[SelfUpdateError](e.copy())
        return None

    def record_path(self) -> String:
        return join(self.state, String(RECORD_FILE))


def _crashed(err: Optional[SelfUpdateError], point: CrashPoint, what: String) raises:
    """`err` is the stop of the gate at `point`."""
    assert_true(Bool(err), what)
    assert_equal(err.value().kind, SelfUpdateError.RECORD, what)
    assert_equal(err.value().record.kind, RecordError.CRASHED, what)
    assert_true(err.value().record.point == point, what)


# Proves the follow-on leaves the record `done` at `cleanup`, naming the version it waits for with `next` and a start count of
# 0, `next` naming the staged new binary, and `current` still the old one. Catches a follow-on that switches `current`, that
# finishes the record itself, or that writes a wait that names no hand-over.
def test_the_follow_on_hands_over_and_moves_no_current() raises:
    var dir = _dir("wait")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v2"))
    assert_true(host.follow(host.store()) == FollowOn.RESTART)
    assert_true(host.record() == _handed_over(_steps_ran("v2"), "v2"))
    assert_equal(host.current(), "v1")
    assert_false(Bool(host.layout.previous()))
    assert_equal(host.next(), "v2")
    assert_true(lstat(host.layout.version_path("v2")).value().kind == FileKind.REGULAR)


# Proves that whatever point the updater dies at while it hands over (before the record is written, after it, after the whole
# hand-over), the next start by the old binary, and (separately) by the new one, settles the record `FellBack` or `Confirmed`,
# or finds nothing to settle with the update still unfinished and removes the link; the record says `Succeeded` only where the
# new binary runs and `current` names it. Catches a crash that leaves a `Succeeded` for a binary that never ran, or a link `next`
# that outlives its wait.
def test_a_crash_between_the_link_and_the_record_settles_correctly() raises:
    # The point (0: before the write, 1: after it, 2: none), and what a start of the old binary, then of the new one, settles.
    var points = List[Int]()
    var outcomes = List[Settled]()
    points.append(0)
    outcomes.append(Settled.NOT_PENDING)
    outcomes.append(Settled.NOT_PENDING)
    points.append(1)
    outcomes.append(Settled.FELL_BACK)
    outcomes.append(Settled.CONFIRMED)
    points.append(2)
    outcomes.append(Settled.FELL_BACK)
    outcomes.append(Settled.CONFIRMED)
    var runnings = List[String]()
    runnings.append("v1")
    runnings.append("v2")
    for n in range(len(points)):
        for r in range(2):
            var running = runnings[r]
            var what = String(n) + " " + running
            var dir = _dir("crash_" + what.replace(" ", "_"))
            if _place_is_open(dir):
                return
            var host = _Host(dir)
            host.store().save(_steps_ran("v2"))
            if points[n] == 2:
                assert_true(host.follow(host.store()) == FollowOn.RESTART, what)
            else:
                var at = CrashPoint.before_write(UInt64(1))
                if points[n] == 1:
                    at = CrashPoint.after_write(UInt64(1))
                _crashed(host.follow_err(host.stopped(at)), at, what)
            # The follow-on moves no `current`, whatever point it stopped at.
            assert_equal(host.current(), "v1", what)
            var want = outcomes[n * 2 + r]
            assert_true(host.settle(host.store(), running) == want, what)
            var rec = host.record()
            var succeeded = rec.state.is_finished() and rec.state.verdict.kind == Verdict.succeeded(False).kind
            var new_runs = running == "v2" and host.current() == "v2"
            assert_true(not succeeded or new_runs, what)
            var state = _steps_ran("v2").state.copy()
            if want == Settled.FELL_BACK:
                state = _fell_back()
            elif want == Settled.CONFIRMED:
                state = _confirmed()
            assert_true(rec.state == state, what)
            assert_false(Bool(rec.progress.awaiting_restart), what)
            assert_equal(host.next(), "-", what)
            var bad = host.bad()
            if want == Settled.FELL_BACK:
                assert_equal(len(bad), 1, what)
                assert_equal(bad[0], "v2", what)
            else:
                assert_equal(len(bad), 0, what)


# Proves the new binary that `current` names confirms the update in one write, after its hook ran and while the record still
# waited (so a crash in between confirms again); a hook that fails leaves the record waiting; the second start writes nothing;
# and the promotion the update recorded is kept. Catches a confirmation that is skipped, written twice, or written before what
# must precede it.
def test_the_new_binary_confirms_once_after_its_hook() raises:
    var dir = _dir("confirm")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    var rec = _waiting(_steps_ran("v2"), "v2")
    host.store().save(rec)
    host.layout.stage("v2", _binary(dir, "b", "b"))
    host.layout.switch("v2")

    var refused = Optional[SelfUpdateError]()
    try:
        var fails = _Fails()
        _ = settle_with(host.layout, host.store(), "v2", fails)
    except e:
        refused = Optional[SelfUpdateError](e.copy())
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, SelfUpdateError.NO_UPDATE)
    assert_true(host.record() == rec)

    var gate = CrashGate.never()
    var store = host.counted(gate)
    var seen = _Seen(host.state)
    assert_true(settle_with(host.layout, store, "v2", seen) == Settled.CONFIRMED)
    assert_equal(len(seen.seen), 1)
    assert_true(seen.seen[0].value() == rec.progress.awaiting_restart.value())
    assert_true(settle(host.layout, store, "v2") == Settled.NOT_PENDING)
    assert_equal(gate.before_writes(), 1)
    rec.progress.awaiting_restart = None
    rec.state = _confirmed()
    assert_true(host.record() == rec)
    assert_equal(len(host.bad()), 0)

    # A promotion still pending when the steps ended is what the confirmation reports.
    var pending = _waiting(_steps_ran("v2"), "v2")
    pending.progress.awaiting_restart = Optional[AwaitingRestart](
        AwaitingRestart("v2", True, None, None, None)
    )
    host.store().save(pending)
    assert_true(host.store().settle_awaiting_restart(Settlement.CONFIRMED))
    assert_true(host.record().state == State.finished(Verdict.succeeded(True), None))


# Proves the version goes on the list before the record is closed, so a start that dies between the two leaves the record
# waiting and the mark there, and the next start closes the record without adding the version again. Catches a bad mark lost to
# a crash, or written twice.
def test_a_fallback_marks_the_version_bad_before_it_closes_the_record() raises:
    var dir = _dir("bad_first")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_waiting(_steps_ran("v2"), "v2"))
    _crashed(host.settle_err(host.stopped(CrashPoint.before_write(UInt64(1))), "v1"), CrashPoint.before_write(UInt64(1)), "dies")
    var bad = host.bad()
    assert_equal(len(bad), 1)
    assert_equal(bad[0], "v2")
    assert_true(host.record() == _waiting(_steps_ran("v2"), "v2"))
    var list = read_file(join(host.state, String(BAD_VERSIONS_FILE)))

    assert_true(host.settle(host.store(), "v1") == Settled.FELL_BACK)
    assert_true(host.record().state == _fell_back())
    assert_true(read_file(join(host.state, String(BAD_VERSIONS_FILE))) == list)
    assert_true(host.settle(host.store(), "v1") == Settled.NOT_PENDING)


# Proves no record, a finished record, an unfinished one that waits for nothing and one of a newer schema are each left as they
# are by a start, no list of bad versions is made, and the settlement of the record alone writes nothing either. Catches a
# start that writes something when no update waits for it.
def test_a_start_with_nothing_waiting_writes_nothing() raises:
    var dir = _dir("nothing")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    assert_true(host.settle(host.store(), "v1") == Settled.NOT_PENDING)
    var finished = _steps_ran("v2")
    finished.state = _confirmed()
    var recs = List[Record]()
    recs.append(finished^)
    recs.append(_steps_ran("v2"))
    for i in range(len(recs)):
        host.store().save(recs[i])
        var before = read_file(host.record_path())
        assert_true(host.settle(host.store(), "v1") == Settled.NOT_PENDING)
        assert_false(host.store().settle_awaiting_restart(Settlement.CONFIRMED))
        assert_true(read_file(host.record_path()) == before)
    _put(host.record_path(), '{"schema":2}')
    assert_true(host.settle(host.store(), "v1") == Settled.NOT_PENDING)
    assert_false(host.store().settle_awaiting_restart(Settlement.CONFIRMED))
    assert_false(host.store().settle_awaiting_restart(Settlement.FELL_BACK))
    _ = unlink_if_there(host.record_path())
    assert_false(host.store().settle_awaiting_restart(Settlement.FELL_BACK))
    assert_false(Bool(lstat(join(host.state, String(BAD_VERSIONS_FILE)))))


# Proves a fallback whose list of bad versions is garbage is an error naming the file, and the record still waits. Catches a list
# that cannot be read being taken for an empty one.
def test_a_garbage_list_of_bad_versions_stops_the_fallback_naming_the_file() raises:
    var dir = _dir("garbage")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_waiting(_steps_ran("v2"), "v2"))
    var path = join(host.state, String(BAD_VERSIONS_FILE))
    _put(path, "not json")
    var err = host.settle_err(host.store(), "v1")
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.BAD_VERSIONS)
    assert_equal(err.value().bad.kind, BadVersionsError.GARBAGE)
    assert_equal(err.value().bad.path, path)
    assert_true(path in String(err.value()))
    assert_true(host.record() == _waiting(_steps_ran("v2"), "v2"))


# Proves no record, a finished one and an update to another version are each `NoUpdate` for the follow-on, with the text, and
# nothing is staged or linked and `current` and the record are as they were. Catches a follow-on that hands over with no record to
# wait in.
def test_the_follow_on_needs_the_unfinished_update_to_its_version() raises:
    var dir = _dir("no_update")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    var finished = _steps_ran("v2")
    finished.state = _confirmed()
    var recs = List[Optional[Record]]()
    recs.append(None)
    recs.append(Optional[Record](finished^))
    recs.append(Optional[Record](_steps_ran("v3")))
    for i in range(len(recs)):
        _ = unlink_if_there(host.record_path())
        if recs[i]:
            host.store().save(recs[i].value())
        var err = host.follow_err(host.store())
        assert_true(Bool(err), String(i))
        assert_equal(err.value().kind, SelfUpdateError.NO_UPDATE, String(i))
        assert_equal(err.value().version, "v2")
        assert_equal(String(err.value()), "the step record holds no unfinished update to v2")
        assert_equal(host.current(), "v1")
        assert_equal(host.next(), "-")
        assert_false(Bool(lstat(host.layout.version_path("v2"))))
        if recs[i]:
            assert_true(host.record() == recs[i].value())
        else:
            assert_equal(host.store().load().kind, Loaded.ABSENT)


# Proves that with the name `next` is made through taken by a directory the follow-on fails, `current` and `next` are unchanged
# and the record waits for nothing, and once the way is clear a repeat hands over and the record waits for the restart. Catches a
# link that fails being reported as done, or leaving a record the next start would settle as a hand-over that failed.
def test_a_failed_link_stops_before_the_wait_and_is_repeated() raises:
    var dir = _dir("link_fails")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v2"))
    var blocker = join(host.layout.dir(), "next.tmp")
    mkdir(blocker)
    var err = host.follow_err(host.store())
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_equal(host.current(), "v1")
    assert_equal(host.next(), "-")
    assert_true(host.record() == _steps_ran("v2"))
    assert_true(host.settle(host.store(), "v1") == Settled.NOT_PENDING)
    remove_tree(blocker)
    assert_true(host.follow(host.store()) == FollowOn.RESTART)
    assert_equal(host.current(), "v1")
    assert_equal(host.next(), "v2")
    assert_true(host.record() == _handed_over(_steps_ran("v2"), "v2"))


# Proves a record that cannot be written leaves the follow-on failing with the link `next` removed again, `current` unmoved
# and the record as it was. Catches a record that cannot be written leaving the link standing, or the update reported as handed
# over.
def test_a_record_that_cannot_be_written_takes_the_link_back() raises:
    var dir = _dir("record_fails")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v2"))
    _crashed(
        host.follow_err(host.stopped(CrashPoint.before_write(UInt64(1)))),
        CrashPoint.before_write(UInt64(1)),
        "the write",
    )
    assert_equal(host.next(), "-")
    assert_equal(host.current(), "v1")
    assert_true(host.record() == _steps_ran("v2"))


# Proves that once the record waits for the restart a second follow-on (a resend before the exit) writes nothing. Catches a repeat
# of the follow-on writing the record again.
def test_a_repeated_follow_on_writes_the_record_once() raises:
    var dir = _dir("twice")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v2"))
    var gate = CrashGate.never()
    for _ in range(2):
        assert_true(host.follow(host.counted(gate)) == FollowOn.RESTART)
    assert_equal(gate.before_writes(), 1)


# Proves the binary that runs being the target finishes its unfinished update as the steps ended, the reason kept; a record of
# another version is left alone; a record that cannot be read is an error. Catches an update to the version that already runs
# being left unfinished, or another record being changed.
def test_an_update_to_the_running_binary_is_finished_at_once() raises:
    var dir = _dir("running")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v1"))
    var with_reason = Finished(Verdict.succeeded(False), Optional[String]("kept"))
    assert_true(
        follow_on(with_reason, host.store(), host.layout, "v1", "v1", host.v2, String(UPDATER), None)
        == FollowOn.NOT_NEEDED
    )
    assert_true(host.record().state == State.finished(Verdict.succeeded(False), Optional[String]("kept")))
    host.store().save(_steps_ran("v9"))
    assert_true(
        follow_on(_ok(), host.store(), host.layout, "v1", "v1", host.v2, String(UPDATER), None) == FollowOn.NOT_NEEDED
    )
    assert_true(host.record() == _steps_ran("v9"))
    _put(host.record_path(), "{")
    var failed = Optional[SelfUpdateError]()
    try:
        _ = follow_on(_ok(), host.store(), host.layout, "v1", "v1", host.v2, String(UPDATER), None)
    except e:
        failed = Optional[SelfUpdateError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, SelfUpdateError.RECORD)
    assert_equal(failed.value().record.kind, RecordError.CORRUPT)
    assert_equal(host.current(), "v1")


# Proves the running binary's own update, whose finished record cannot be written, is a record error and the record stays
# unfinished. Catches a follow-on that reports a finish it did not write.
def test_a_finish_that_cannot_be_written_is_a_record_error() raises:
    var dir = _dir("finish_fails")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v1"))
    var failed = Optional[SelfUpdateError]()
    try:
        _ = follow_on(
            _ok(),
            host.stopped(CrashPoint.before_write(UInt64(1))),
            host.layout,
            "v1",
            "v1",
            host.v2,
            String(UPDATER),
            None,
        )
    except e:
        failed = Optional[SelfUpdateError](e.copy())
    _crashed(failed, CrashPoint.before_write(UInt64(1)), "the finish")
    assert_true(host.record() == _steps_ran("v1"))


# Proves a start whose step record cannot be read is a record error naming it as corrupt, with nothing else written. Catches a
# start that takes an unreadable record for none.
def test_a_start_with_a_corrupt_record_is_a_record_error() raises:
    var dir = _dir("corrupt")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    _put(host.record_path(), "{")
    var err = host.settle_err(host.store(), "v1")
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.RECORD)
    assert_equal(err.value().record.kind, RecordError.CORRUPT)
    assert_false(Bool(lstat(join(host.state, String(BAD_VERSIONS_FILE)))))


# Proves a wait of the old shape whose binary directory cannot say what `current` names is an I/O error and the wait stands.
# Catches a settlement that confirms or fails the update without knowing which binary is current.
def test_a_wait_of_the_old_shape_with_an_unreadable_current_is_an_io_error() raises:
    var dir = _dir("old_unreadable")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_waiting(_steps_ran("v2"), "v2"))
    _ = unlink_if_there(host.layout.current_path())
    _put(host.layout.current_path(), "not a link")
    var err = host.settle_err(host.store(), "v2")
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_true(host.record() == _waiting(_steps_ran("v2"), "v2"))
    assert_false(Bool(lstat(join(host.state, String(BAD_VERSIONS_FILE)))))


# Proves the new binary of a hand-over whose file is gone cannot finish the switch: the settlement is an I/O error, `current`
# stays and the record still waits. Catches a confirmation of a binary that could not be switched to.
def test_a_hand_over_whose_binary_is_gone_does_not_confirm() raises:
    var dir = _dir("switch_fails")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v2"))
    assert_true(host.follow(host.store()) == FollowOn.RESTART)
    _ = unlink_if_there(host.layout.version_path("v2"))
    var err = host.settle_err(host.store(), "v2")
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_equal(host.current(), "v1")
    assert_true(host.record() == _handed_over(_steps_ran("v2"), "v2"))


# Proves a hand-over that fell back, whose list of bad versions is garbage, is an error naming the file, with the record still
# waiting and `next` in place. Catches a fallback that closes the record without the mark on the version.
def test_a_hand_over_that_fell_back_stops_at_a_garbage_list() raises:
    var dir = _dir("hand_over_garbage")
    if _place_is_open(dir):
        return
    var host = _Host(dir)
    host.store().save(_steps_ran("v2"))
    assert_true(host.follow(host.store()) == FollowOn.RESTART)
    var path = join(host.state, String(BAD_VERSIONS_FILE))
    _put(path, "not json")
    var err = host.settle_err(host.store(), "v1")
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.BAD_VERSIONS)
    assert_equal(err.value().bad.kind, BadVersionsError.GARBAGE)
    assert_equal(err.value().bad.path, path)
    assert_equal(host.next(), "v2")
    assert_true(host.record() == _handed_over(_steps_ran("v2"), "v2"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
