# =============================================================================
# test_handover.mojo -- what a binary's start reads of a hand-over
# (docs/design/two-programs.md, section 4.3).
# =============================================================================
#
# The port of crates/hostkeeper-steps/tests/handover.rs, every test: the binary `current`
# names execs `next` while the start count lasts and settles the update failed once it
# cannot, the binary the hand-over waits for finishes the switch and confirms, and a wait
# written the old way is settled as before. Every case runs on links and records in a scratch
# directory; nothing is exec'd (`at_start` only decides: it answers `AtStart.exec` and the
# daemon makes the exec).
#
# The host of every case loads the record the Rust crate wrote, `golden/hand-over/record.json`
# (and `golden/awaiting-restart/record.json` for the old way): the "hand-over cases of
# handover.rs, with a Rust-written record" of the step. The crash cases go through the crash
# gate of the record store (`CrashGate.at()`).
#
# The `before_confirm` closure of the Rust is a `BeforeConfirm`: `_Look` (looks at the links and
# the record when the settlement calls it) and `_Stops` (returns an error).
#
# New in the Mojo port: the text of `AtStart`, a record that cannot be read, and a `next` that is a
# directory (its link cannot be read, so the hand-over starts nothing).
#
# Files read, staged from //crates/hostkeeper-steps:tests/fixtures under golden/: hand-over/record.json,
# awaiting-restart/record.json.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Verdict

from hostkeeper_steps._sys import (
    IoError,
    chmod,
    join,
    lstat,
    mkdir,
    mkdir_p,
    read_file,
    read_text,
    symlink,
    unlink,
)
from hostkeeper_steps.bad import BAD_VERSIONS_FILE, BadVersions
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.handover import HAND_OVER_TRIES, NEXT, AtStart, at_start, exec_failed, pending
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.record import (
    REASON_SELF_UPDATE_FALLBACK,
    RECORD_FILE,
    AwaitingRestart,
    CrashPoint,
    Loaded,
    Record,
    State,
)
from hostkeeper_steps.record_store import CrashGate, RecordError, RecordStore
from hostkeeper_steps.selfupdate import BeforeConfirm, settle, settle_with

comptime BEFORE = "1.3.0"
"""The version before the one that runs."""
comptime OLD = "1.4.0"
"""The version `current` names: the old binary."""
comptime NEW = "1.5.0"
"""The version the hand-over waits for: the new binary, `next`."""


def _put(path: String, text: String) raises:
    """Writes the file `path` with `text`."""
    with open(path, "w") as f:
        f.write(text)


def _links_text(layout: Layout) raises IoError -> String:
    """`current`, `previous` and `next` as one text, `-` for none: `<current>,<previous>,<next>`."""
    var out = String()
    var first = True
    var named = List[Optional[String]]()
    named.append(layout.current())
    named.append(layout.previous())
    named.append(layout.next())
    for i in range(len(named)):
        if not first:
            out += ","
        first = False
        if named[i]:
            out += named[i].value()
        else:
            out += "-"
    return out^


struct _Look(BeforeConfirm, Movable):
    """The closure that looks at the links and at whether a hand-over waits, when the settlement calls it."""

    var state: String
    var layout: Layout
    var links: List[String]
    var waits: List[Bool]

    def __init__(out self, state: String, layout: Layout):
        self.state = state.copy()
        self.layout = layout.copy()
        self.links = List[String]()
        self.waits = List[Bool]()

    def before_confirm(mut self) raises SelfUpdateError:
        try:
            self.links.append(_links_text(self.layout))
        except e:
            raise SelfUpdateError.from_io(e)
        self.waits.append(Bool(pending(RecordStore(self.state))))


struct _Stops(BeforeConfirm, Copyable, Movable):
    """The closure that returns an error."""

    def __init__(out self):
        pass

    def before_confirm(mut self) raises SelfUpdateError:
        raise SelfUpdateError.from_io(IoError.other("stopped"))


struct _Host(Movable):
    """A host whose binary directory has `BEFORE` as `previous`, `OLD` as `current` and `NEW` staged with `next` naming it,
    and whose record waits for a hand-over into `NEW` as a release that hands over writes it (`golden/hand-over/record.json`,
    a start count of 0). The state directory is the scratch directory: the record and the list of bad versions."""

    var dir: String
    var layout: Layout

    def __init__(out self, name: String) raises:
        var dir = scratch(test_tmpdir(), "ho_" + name)
        var layout = Layout.new(join(dir, "bin"))
        mkdir_p(layout.dir())
        var versions = List[String]()
        versions.append(BEFORE)
        versions.append(OLD)
        versions.append(NEW)
        for i in range(len(versions)):
            var file = join(dir, "binary-" + versions[i])
            _put(file, "#!hostkeeper " + versions[i] + "\n")
            layout.stage(versions[i], file)
        layout.switch(BEFORE)
        layout.switch(OLD)
        symlink("versions/" + String(NEW), layout.next_path())
        _put(join(dir, String(RECORD_FILE)), read_text("golden/hand-over/record.json"))
        self.dir = dir^
        self.layout = layout^

    def store(self) -> RecordStore:
        return RecordStore(self.dir)

    def gated(self, point: CrashPoint) -> RecordStore:
        """The store, stopped at `point`."""
        var points = List[CrashPoint]()
        points.append(point)
        return RecordStore(self.dir).with_crash_gate(CrashGate.at(points))

    def record_path(self) -> String:
        return join(self.dir, String(RECORD_FILE))

    def record(self) raises -> Record:
        var loaded = self.store().load()
        assert_equal(loaded.kind, Loaded.CURRENT)
        return loaded.record.take()

    def record_bytes(self) raises -> List[UInt8]:
        return read_file(self.record_path())

    def with_starts(self, starts: Optional[UInt32]) raises:
        """Rewrites the wait with the count `starts`."""
        var rec = self.record()
        var wait = rec.progress.awaiting_restart.take()
        wait.starts = starts
        rec.progress.awaiting_restart = Optional[AwaitingRestart](wait^)
        self.store().save(rec)

    def links(self) raises -> String:
        try:
            return _links_text(self.layout)
        except e:
            raise Error(String(e))

    def bad(self) raises -> List[String]:
        return BadVersions.load(self.dir).versions()

    def new_binary(self) -> String:
        return self.layout.version_path(NEW)

    def at_start(self, running: String) raises -> AtStart:
        return at_start(self.layout, self.store(), running)

    def at_start_err(self, store: RecordStore, running: String) -> Optional[SelfUpdateError]:
        try:
            _ = at_start(self.layout, store, running)
        except e:
            return Optional[SelfUpdateError](e.copy())
        return None

    def settle(self, running: String) raises -> Settled:
        return settle(self.layout, self.store(), running)


def _fell_back_state() -> State:
    return State.finished(
        Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE),
        Optional[String](String(REASON_SELF_UPDATE_FALLBACK)),
    )


def _assert_fell_back(host: _Host) raises:
    """The record of a hand-over step 3 settled: `Failed` after the commit, of class release, `self_update_fallback`, no wait
    left, and the order id kept for the verdict."""
    var rec = host.record()
    assert_true(rec.state == _fell_back_state())
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_equal(rec.progress.report_order_id.value(), "order-hostkeeper-1.5.0")
    var bad = host.bad()
    assert_equal(len(bad), 1)
    assert_equal(bad[0], NEW)
    assert_equal(host.links(), "1.4.0,1.3.0,-")


def _assert_confirmed(host: _Host) raises:
    """The record of a hand-over the new binary confirmed: `Succeeded` with the promotion the wait kept, no wait left, the order
    id kept for the verdict."""
    var rec = host.record()
    assert_true(rec.state == State.finished(Verdict.succeeded(True), None))
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_equal(rec.progress.report_order_id.value(), "order-hostkeeper-1.5.0")
    assert_equal(len(host.bad()), 0)


def _crashed(err: Optional[SelfUpdateError], point: CrashPoint, what: String) raises:
    """`err` is the stop of the gate at `point`."""
    assert_true(Bool(err), what)
    assert_equal(err.value().kind, SelfUpdateError.RECORD, what)
    assert_equal(err.value().record.kind, RecordError.CRASHED, what)
    assert_true(err.value().record.point == point, what)


def _same_file(text: String, wanted: String) -> Bool:
    """Whether `text` is `wanted` but for a line feed at the end of either."""
    return text == wanted or text + "\n" == wanted or text == wanted + "\n"


# Proves that with a hand-over waiting and a count of none, 0, 1 or 2 the start of the old binary raises the count by one in the
# record and answers the exec of `versions/1.5.0`; nothing else of the record, no link and no list changes. Catches an old binary
# that does not hand over, hands over past its count, or execs before the count is durable.
def test_the_old_binary_with_a_hand_over_waiting_and_a_count_of_0_1_or_2_execs_next_and_raises_the_count() raises:
    var counts = List[Optional[UInt32]]()
    counts.append(None)
    counts.append(Optional[UInt32](UInt32(0)))
    counts.append(Optional[UInt32](UInt32(1)))
    counts.append(Optional[UInt32](UInt32(2)))
    var raised = List[UInt32]()
    raised.append(UInt32(1))
    raised.append(UInt32(1))
    raised.append(UInt32(2))
    raised.append(UInt32(3))
    for i in range(len(counts)):
        var host = _Host("raise_" + String(i))
        host.with_starts(counts[i])
        var before = host.record()
        var at = host.at_start(OLD)
        assert_true(at == AtStart.exec(host.new_binary(), raised[i]), String(at))
        var expected = before.copy()
        var wait = expected.progress.awaiting_restart.take()
        wait.starts = Optional[UInt32](raised[i])
        expected.progress.awaiting_restart = Optional[AwaitingRestart](wait^)
        assert_true(host.record() == expected, String(i))
        assert_equal(host.links(), "1.4.0,1.3.0,1.5.0")
        assert_false(Bool(lstat(join(host.dir, String(BAD_VERSIONS_FILE)))))


# Proves that with the count at 3 the old binary execs nothing, puts 1.5.0 on the list of bad versions, settles the update
# `Failed` after the commit, `self_update_fallback`, keeping its order id, and removes `next`, `current` and `previous` staying
# where they were; a second start finds nothing waiting. Catches a hand-over that tries a fourth start or leaves the wait standing.
def test_with_a_count_of_3_the_old_binary_settles_the_update_failed_and_runs() raises:
    var host = _Host("spent")
    host.with_starts(Optional[UInt32](HAND_OVER_TRIES))
    assert_true(host.at_start(OLD) == AtStart.fell_back())
    _assert_fell_back(host)
    var written = host.record_bytes()
    assert_true(host.at_start(OLD) == AtStart.not_pending())
    assert_true(host.record_bytes() == written)


# Proves each of these settles the update `Failed` at once, with the count below its limit and no exec: `next` missing;
# `versions/1.5.0` not executable; `versions/1.5.0` gone, `next` dangling; `next` a file and not a link; `next` naming another
# version than the wait; the wait's own `next` naming another version than it waits for. Catches an old binary that execs what it
# cannot start or what the hand-over did not name.
def test_next_missing_not_executable_or_not_the_awaited_version_settles_failed_at_once() raises:
    for which in range(6):
        var host = _Host("cannot_" + String(which))
        if which == 0:
            unlink(host.layout.next_path())
        elif which == 1:
            chmod(host.new_binary(), 0o644)
        elif which == 2:
            unlink(host.new_binary())
        elif which == 3:
            unlink(host.layout.next_path())
            _put(host.layout.next_path(), "not a link")
        elif which == 4:
            unlink(host.layout.next_path())
            symlink("versions/" + String(BEFORE), host.layout.next_path())
        else:
            var rec = host.record()
            var wait = rec.progress.awaiting_restart.take()
            wait.next = Optional[String](String(BEFORE))
            rec.progress.awaiting_restart = Optional[AwaitingRestart](wait^)
            host.store().save(rec)
        assert_true(host.at_start(OLD) == AtStart.fell_back(), String(which))
        assert_false(Bool(host.record().progress.awaiting_restart), String(which))
        var bad = host.bad()
        assert_equal(len(bad), 1, String(which))
        assert_equal(bad[0], NEW, String(which))
        assert_false(Bool(lstat(host.layout.next_path())), String(which) + ": next is removed")
        assert_true(host.links().startswith(String(OLD) + ","), String(which))


# Proves a `next` whose link cannot be read (here a directory) starts nothing: the update is settled at once, and the removal of
# the `next` that is not a link is what fails, after the list and the record were written. Catches an exec of a binary a
# link that cannot be read names, or a failure that is passed over.
def test_a_next_that_cannot_be_read_starts_nothing() raises:
    var host = _Host("next_unreadable")
    unlink(host.layout.next_path())
    mkdir(host.layout.next_path())
    var err = host.at_start_err(host.store(), OLD)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_true(Bool(lstat(host.layout.next_path())))
    assert_false(Bool(host.record().progress.awaiting_restart))
    var bad = host.bad()
    assert_equal(len(bad), 1)
    assert_equal(bad[0], NEW)


# Proves that after step 1 raised the count, an exec that came back settles the update `Failed` at once, as step 3 does; called
# again with nothing waiting it writes nothing. Catches an exec that returns being retried or left waiting.
def test_an_exec_that_returns_settles_the_update_failed_at_once() raises:
    var host = _Host("exec")
    var at = host.at_start(OLD)
    assert_equal(at.kind, AtStart.EXEC, String(at))
    assert_equal(at.starts, UInt32(1))
    assert_true(exec_failed(host.layout, host.store()) == Settled.FELL_BACK)
    _assert_fell_back(host)
    var written = host.record_bytes()
    assert_true(exec_failed(host.layout, host.store()) == Settled.NOT_PENDING)
    assert_true(host.record_bytes() == written)


# Proves that started with `current` still the old binary, the new one's start writes nothing, and its settlement points
# `previous` at the old `current` and `current` at itself, runs the work before the confirmation with the switch done and the wait
# and `next` still there, confirms `Succeeded`, and only then removes `next`. Catches the new binary execing again, confirming
# before `current` names it, or removing `next` before the confirmation.
def test_the_new_binary_started_with_current_still_old_finishes_the_switch_and_confirms() raises:
    var host = _Host("new")
    var written = host.record_bytes()
    assert_true(host.at_start(NEW) == AtStart.settles())
    assert_true(host.record_bytes() == written)

    var look = _Look(host.dir, host.layout)
    assert_true(settle_with(host.layout, host.store(), NEW, look) == Settled.CONFIRMED)
    assert_equal(len(look.links), 1)
    assert_equal(look.links[0], "1.5.0,1.4.0,1.5.0")
    assert_true(look.waits[0])
    _assert_confirmed(host)
    assert_equal(host.links(), "1.5.0,1.4.0,-")
    assert_true(host.settle(NEW) == Settled.NOT_PENDING)


# Proves the new binary started with `current` already its own and `previous` the old one (power lost after the switch and before
# the confirmation) execs nothing and confirms, leaving `previous` at the old binary. Catches a confirmation that switches twice and
# loses the old binary.
def test_the_new_binary_started_after_the_switch_and_before_the_confirm_confirms_with_no_exec() raises:
    var host = _Host("switched")
    host.layout.switch(NEW)
    assert_equal(host.links(), "1.5.0,1.4.0,1.5.0")
    assert_true(host.at_start(NEW) == AtStart.settles())
    assert_true(host.settle(NEW) == Settled.CONFIRMED)
    _assert_confirmed(host)
    assert_equal(host.links(), "1.5.0,1.4.0,-")


# Proves a settlement by a binary that is not the one waited for settles the hand-over as step 3 does, `Failed`, the version bad
# and `next` removed, with `current` unchanged. Catches a settlement that leaves a hand-over standing when the start's own step did
# not run.
def test_a_settlement_by_another_binary_settles_the_hand_over_failed() raises:
    var host = _Host("settle_old")
    assert_true(host.settle(OLD) == Settled.FELL_BACK)
    _assert_fell_back(host)


# Proves a settlement with no wait (a finished record, or none) removes `next` and writes nothing else, with a newer record it
# removes nothing, and the start execs nothing in any of them. Catches a `next` left by a hand-over that crashed between the link
# and the wait being kept, and a `next` beside a record of a newer binary being touched.
def test_a_link_next_with_no_wait_is_removed_and_one_beside_a_newer_record_is_kept() raises:
    var host = _Host("stale")
    var rec = host.record()
    rec.progress.awaiting_restart = None
    host.store().save(rec)
    var written = host.record_bytes()
    assert_true(host.at_start(OLD) == AtStart.not_pending())
    assert_true(host.settle(OLD) == Settled.NOT_PENDING)
    assert_equal(host.links(), "1.4.0,1.3.0,-")
    assert_true(host.record_bytes() == written)

    var absent = _Host("stale_absent")
    unlink(absent.record_path())
    assert_true(absent.at_start(OLD) == AtStart.not_pending())
    assert_true(absent.settle(OLD) == Settled.NOT_PENDING)
    assert_equal(absent.links(), "1.4.0,1.3.0,-")

    var newer_host = _Host("stale_newer")
    var newer = '{"schema": 2, "anything": true}'
    _put(newer_host.record_path(), newer)
    assert_true(newer_host.at_start(OLD) == AtStart.not_pending())
    assert_false(Bool(pending(newer_host.store())))
    assert_true(newer_host.settle(OLD) == Settled.NOT_PENDING)
    assert_equal(newer_host.links(), "1.4.0,1.3.0,1.5.0")
    assert_equal(read_text(newer_host.record_path()), newer)


# Proves a record that waits with no `next` is no hand-over at the start of either binary (nothing written, nothing exec'd, even
# with a link `next` there), and its settlement is today's: the new binary that `current` names confirms it and moves no link,
# any other binary records it fallen back and moves no link either. Catches a wait written the old way being read as a hand-over.
def test_an_old_way_record_is_left_to_the_settlement_which_settles_it_as_before() raises:
    var runnings = List[String]()
    var currents = List[String]()
    var outcomes = List[Settled]()
    runnings.append(NEW)
    currents.append(NEW)
    outcomes.append(Settled.CONFIRMED)
    runnings.append(OLD)
    currents.append(OLD)
    outcomes.append(Settled.FELL_BACK)
    runnings.append(NEW)
    currents.append(OLD)
    outcomes.append(Settled.FELL_BACK)
    for i in range(len(runnings)):
        var what = runnings[i] + " with current " + currents[i]
        var host = _Host("old_way_" + String(i))
        _put(host.record_path(), read_text("golden/awaiting-restart/record.json"))
        if currents[i] == NEW:
            host.layout.switch(NEW)
        var links = host.links()
        var written = host.record_bytes()
        assert_false(Bool(pending(host.store())), what)
        assert_true(host.at_start(runnings[i]) == AtStart.not_pending(), what)
        assert_true(host.record_bytes() == written, what)
        assert_true(host.settle(runnings[i]) == outcomes[i], what)
        assert_equal(host.links(), links, "the old way moves no link")
        var rec = host.record()
        assert_false(Bool(rec.progress.awaiting_restart), what)
        assert_true(rec.state.is_finished(), what)


# Proves the record a release that hands over writes (`golden/hand-over/record.json`) loads with `next` and `starts`, is written
# back with both and every other key as it was, and settles as the old binary (exec at a count of 1, written as `"starts": 1`)
# and as the new one (confirmed); the old-way record (`golden/awaiting-restart/record.json`) loads with neither and is written back
# without them. Catches a reader that drops or misreads the two fields before any release writes them.
def test_a_reader_of_today_settles_a_hand_over_record_and_an_old_way_record() raises:
    var host = _Host("stage2")
    var rec_w = host.record()
    var wait = rec_w.progress.awaiting_restart.take()
    assert_true(
        wait
        == AwaitingRestart(
            NEW, True, Optional[String]("order-hostkeeper-1.5.0"), Optional[String](String(NEW)), Optional[UInt32](UInt32(0))
        )
    )
    var committed = read_text("golden/hand-over/record.json")
    host.store().save(host.record())
    assert_true(_same_file(read_text(host.record_path()), committed))

    var at = host.at_start(OLD)
    assert_equal(at.kind, AtStart.EXEC, String(at))
    assert_equal(at.starts, UInt32(1))
    assert_true(_same_file(read_text(host.record_path()), committed.replace('"starts": 0', '"starts": 1')))
    assert_true(host.settle(NEW) == Settled.CONFIRMED)
    _assert_confirmed(host)

    var old_host = _Host("old_fixture")
    _put(old_host.record_path(), read_text("golden/awaiting-restart/record.json"))
    var rec_o = old_host.record()
    var old_wait = rec_o.progress.awaiting_restart.take()
    assert_false(Bool(old_wait.next))
    assert_false(Bool(old_wait.starts))
    old_host.store().save(old_host.record())
    var text = read_text(old_host.record_path())
    assert_false('"next"' in text, text)
    assert_false('"starts"' in text, text)
    old_host.layout.switch(NEW)
    assert_true(old_host.settle(NEW) == Settled.CONFIRMED)


# Proves power lost before the count is written leaves the record as it was, and the next start makes the same try again, with the
# count 1. Catches a count raised in memory only, or a crash that spends a try.
def test_a_crash_before_the_count_is_written_makes_the_same_try_again() raises:
    var host = _Host("crash_count")
    var written = host.record_bytes()
    _crashed(
        host.at_start_err(host.gated(CrashPoint.before_write(UInt64(1))), OLD),
        CrashPoint.before_write(UInt64(1)),
        "the count",
    )
    assert_true(host.record_bytes() == written)
    var at = host.at_start(OLD)
    assert_equal(at.kind, AtStart.EXEC, String(at))
    assert_equal(at.starts, UInt32(1))


# Proves the work before the confirmation failing leaves the switch done and the wait standing, and the next start of the new
# binary confirms with no second switch; a crash after the confirmation is written and before `next` is removed leaves `next`,
# which the next start removes. Catches a confirmation a crash can lose or one that moves the links twice.
def test_a_crash_in_the_settlement_is_finished_by_the_next_start() raises:
    var host = _Host("crash_confirm")
    var failed = Optional[SelfUpdateError]()
    try:
        var stops = _Stops()
        _ = settle_with(host.layout, host.store(), NEW, stops)
    except e:
        failed = Optional[SelfUpdateError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, SelfUpdateError.IO)
    assert_true(Bool(pending(host.store())))
    assert_equal(host.links(), "1.5.0,1.4.0,1.5.0")
    assert_true(host.settle(NEW) == Settled.CONFIRMED)
    assert_equal(host.links(), "1.5.0,1.4.0,-")

    var after = _Host("crash_remove")
    var err = Optional[SelfUpdateError]()
    try:
        _ = settle(after.layout, after.gated(CrashPoint.after_write(UInt64(1))), NEW)
    except e:
        err = Optional[SelfUpdateError](e.copy())
    _crashed(err, CrashPoint.after_write(UInt64(1)), "the confirmation")
    _assert_confirmed(after)
    assert_equal(after.links(), "1.5.0,1.4.0,1.5.0")
    assert_true(after.settle(NEW) == Settled.NOT_PENDING)
    assert_equal(after.links(), "1.5.0,1.4.0,-")


# Proves power lost after the list is written and before the record leaves 1.5.0 bad and the wait standing, and the next start
# settles it with the version on the list once. Catches a step 3 that loses the bad mark or writes it twice.
def test_a_crash_between_the_bad_mark_and_the_record_settles_at_the_next_start() raises:
    var host = _Host("crash_bad")
    host.with_starts(Optional[UInt32](HAND_OVER_TRIES))
    _crashed(
        host.at_start_err(host.gated(CrashPoint.before_write(UInt64(1))), OLD),
        CrashPoint.before_write(UInt64(1)),
        "the record",
    )
    var bad = host.bad()
    assert_equal(len(bad), 1)
    assert_equal(bad[0], NEW)
    assert_true(Bool(pending(host.store())))
    assert_true(host.at_start(OLD) == AtStart.fell_back())
    _assert_fell_back(host)


# Proves a settlement with no wait whose `next` is a directory with something in it fails, naming the cause, and changes nothing
# else. Catches a `next` that cannot be removed being passed over in silence.
def test_a_next_that_cannot_be_removed_fails_the_settlement() raises:
    var host = _Host("next_dir")
    unlink(host.record_path())
    var next = host.layout.next_path()
    unlink(next)
    mkdir(next)
    _put(join(next, "inside"), "x")
    var err = Optional[SelfUpdateError]()
    try:
        _ = settle(host.layout, host.store(), OLD)
    except e:
        err = Optional[SelfUpdateError](e.copy())
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.IO)
    assert_true(Bool(lstat(join(next, "inside"))))
    assert_equal(next, join(host.layout.dir(), String(NEXT)))


# Proves a record that cannot be read stops the start with the record's own error, in the decision and in the look at the wait.
# Catches a start that takes a record it cannot read for none.
def test_a_record_that_cannot_be_read_stops_the_start() raises:
    var host = _Host("corrupt")
    _put(host.record_path(), "{")
    var err = host.at_start_err(host.store(), OLD)
    assert_true(Bool(err))
    assert_equal(err.value().kind, SelfUpdateError.RECORD)
    assert_equal(err.value().record.kind, RecordError.CORRUPT)
    var looked = Optional[SelfUpdateError]()
    try:
        _ = pending(host.store())
    except e:
        looked = Optional[SelfUpdateError](e.copy())
    assert_true(Bool(looked))
    assert_equal(looked.value().record.kind, RecordError.CORRUPT)


# Proves `AtStart` writes as Rust's `Debug` does and compares by kind and, for the exec, by binary and count. Catches a text or an
# equality that drifts from the Rust.
def test_at_start_writes_as_debug_and_compares_by_what_it_says() raises:
    assert_equal(String(AtStart.not_pending()), "NotPending")
    assert_equal(String(AtStart.settles()), "Settles")
    assert_equal(String(AtStart.fell_back()), "FellBack")
    assert_equal(String(AtStart.exec("/bin/x", UInt32(2))), 'Exec { binary: "/bin/x", starts: 2 }')
    assert_true(AtStart.exec("/bin/x", UInt32(2)) == AtStart.exec("/bin/x", UInt32(2)))
    assert_true(AtStart.exec("/bin/x", UInt32(2)) != AtStart.exec("/bin/x", UInt32(3)))
    assert_true(AtStart.exec("/bin/x", UInt32(2)) != AtStart.exec("/bin/y", UInt32(2)))
    assert_true(AtStart.settles() != AtStart.fell_back())
    assert_equal(String(NEXT), "next")
    assert_equal(HAND_OVER_TRIES, UInt32(3))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
