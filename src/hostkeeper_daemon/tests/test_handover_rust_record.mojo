# =============================================================================
# test_handover_rust_record.mojo -- the Mojo daemon's hand-over at start, on the step record the Rust daemon wrote.
# =============================================================================
#
# New in the Mojo port (design 2.2, step H20: "a hand-over from a Rust-written record"); the Rust file it answers to is
# crates/hostkeeper-daemon/tests/handover.rs, whose cases test_handover.mojo ports on records the Mojo daemon wrote itself. Here the
# record is the one the Rust crate committed, `crates/hostkeeper-steps/tests/fixtures/hand-over/record.json` (the step record of a
# release that hands over: `done` at `cleanup`, waiting for the restart into 1.5.0 with `next` and `starts` 0; its README says it is
# committed as written and never regenerated), and, for the old way, `awaiting-restart/record.json`. Each case stages a binary
# directory (1.4.0 `current`, 0.1.0 `previous`, 1.5.0 staged and named by `next`), puts the record where the daemon reads it, and
# runs the daemon's own `hand_over` and `settle_self_update`: the old binary raises the count to 1 and execs `versions/1.5.0` with
# the state directory's lock held (the exec is a fake that records what it saw and returns an error: a real exec cannot run in a
# test), and settles the update failed when the exec comes back; the new binary execs nothing and its settlement confirms; a wait
# written the old way is no hand-over.
#
# Ported: the two tests below, both new: the_old_mojo_daemon_hands_over_a_record_the_rust_daemon_wrote,
# the_new_mojo_daemon_settles_the_rust_records_wait. Not ported: nothing.
#
# Files read, staged by the BUCK `test_data` of this file (the keys are the paths below the test's working directory):
#   golden/hand-over            from //crates/hostkeeper-steps:tests/fixtures/hand-over              (record.json)
#   golden/awaiting-restart     from //crates/hostkeeper-steps:tests/fixtures/awaiting-restart       (record.json)
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Verdict

from hostkeeper_daemon.handover import Exec, Handed, hand_over
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.selfupdate_start import settle_self_update
from hostkeeper_daemon.state_lock import try_hold
from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_daemon.testing_selfupdate import SelfRig

from hostkeeper_steps._sys import IoError, join, lstat, read_text, symlink
from hostkeeper_steps.bad import BAD_VERSIONS_FILE, BadVersions
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.handover import pending
from hostkeeper_steps.layout import Layout, Settled
from hostkeeper_steps.record import REASON_SELF_UPDATE_FALLBACK, RECORD_FILE, Loaded, Record, State
from hostkeeper_steps.record_store import RecordStore

comptime BEFORE = "0.1.0"
"""The version the rig's binary directory starts with: it becomes `previous`."""
comptime OLD = "1.4.0"
"""The version `current` names: the old binary."""
comptime NEW = "1.5.0"
"""The version the record waits for: the new binary, `next`."""


struct _FakeExec(Exec, Copyable, Movable):
    """An exec that runs nothing: it notes `binary|starts|locked` (the count the record held then, and whether the state directory's
    lock was held) and returns an error, as an exec that could not be made does."""

    var state: String
    var calls: Notes

    def __init__(out self, state: String):
        self.state = state.copy()
        self.calls = Notes()

    def exec(self, binary: String) -> IoError:
        var starts = String("unreadable")
        try:
            var wait = pending(RecordStore(join(self.state, String(SELF_SERVICE))))
            if wait and wait.value().starts:
                starts = String(Int(wait.value().starts.value()))
            else:
                starts = String("none")
        except:
            pass
        var locked = String("unknown")
        try:
            locked = String(not Bool(try_hold(self.state)))
        except:
            pass
        self.calls.add(binary + "|" + starts + "|" + locked)
        return IoError.other("the fake exec runs nothing")


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _links(layout: Layout) raises -> String:
    """`current,previous,next`, `-` for none."""
    var out = String()
    var named = List[Optional[String]]()
    named.append(layout.current())
    named.append(layout.previous())
    named.append(layout.next())
    for i in range(len(named)):
        if i > 0:
            out += ","
        out += named[i].value() if named[i] else String("-")
    return out^


def _host(name: String, fixture: String) raises -> SelfRig:
    """A host of 0.1.0 whose binary directory has `OLD` as `current` (`BEFORE` `previous`), `NEW` staged and `next` naming it, and
    whose record of hostkeeper is the Rust-written `golden/<fixture>/record.json`."""
    var s = SelfRig.bootstrapped(name)
    var layout = s.layout()
    var versions = List[String]()
    versions.append(OLD)
    versions.append(NEW)
    for i in range(len(versions)):
        var file = join(s.rig.dir.path, "binary-" + versions[i])
        _put(file, "#!hostkeeper " + versions[i] + "\n")
        layout.stage(versions[i], file)
    layout.switch(OLD)
    symlink("versions/" + String(NEW), layout.next_path())
    _put(join(s.hk_state(), String(RECORD_FILE)), read_text("golden/" + fixture + "/record.json"))
    return s^


def _record(s: SelfRig) raises -> Record:
    var loaded = RecordStore(s.hk_state()).load()
    assert_equal(loaded.kind, Loaded.CURRENT)
    return loaded.record.take()


def _record_text(s: SelfRig) raises -> String:
    return read_text(join(s.hk_state(), String(RECORD_FILE)))


def _same_file(text: String, wanted: String) -> Bool:
    """Whether `text` is `wanted` but for a line feed at the end of either."""
    return text == wanted or text + "\n" == wanted or text == wanted + "\n"


# Proves the Mojo daemon of the old binary, started on the record the Rust daemon wrote for a hand-over into 1.5.0, hands over as
# the Rust one does: it takes the state directory's lock, raises the count in the record to 1 and execs `versions/1.5.0` once, with the count 1 in the record and the lock held; the exec having come back, it
# settles the update `Failed` after the commit with `self_update_fallback`, drops the wait, keeps the order id for the verdict,
# writes the list of bad versions as the Rust list does (`{"schema":1,"versions":["1.5.0"]}`), removes `next` and leaves `current`
# and `previous`. Catches a Mojo daemon that reads the Rust record's `next` or `starts` wrongly, execs without the lock or before the
# count is durable, or writes a list or a record the Rust reader would not read.
def test_the_old_mojo_daemon_hands_over_a_record_the_rust_daemon_wrote() raises:
    var s: SelfRig
    try:
        s = _host("ho_rust_old", "hand-over")
    except e:
        raise Error("the host of the old binary was not made: " + String(e))
    var committed: String
    try:
        committed = read_text("golden/hand-over/record.json")
    except e:
        raise Error("the committed record was not read: " + String(e))
    var before_text = String()
    var before_links = String()
    try:
        before_text = _record_text(s)
        before_links = _links(s.layout())
    except e:
        raise Error("the host before the hand-over was not read: " + String(e))
    assert_true(_same_file(before_text, committed))
    assert_equal(before_links, "1.4.0,0.1.0,1.5.0")

    var exec = _FakeExec(s.rig.state)
    var handed: Handed
    try:
        handed = hand_over(s.rig.state, OLD, exec.copy())
    except e:
        # Names the call that raised: an error of the hand-over carries no location of its own.
        raise Error("hand_over of the old binary raised: " + String(e))
    assert_true(handed == Handed.exec_failed(s.layout().version_path(NEW), "the fake exec runs nothing"), String(handed))
    var calls = exec.calls.lines()
    assert_equal(len(calls), 1)
    assert_equal(calls[0], s.layout().version_path(NEW) + "|1|True")

    var rec: Record
    var after_links = String()
    var bad: List[String]
    var bad_text = String()
    try:
        rec = _record(s)
    except e:
        raise Error("the record after the hand-over was not read: " + String(e))
    try:
        after_links = _links(s.layout())
    except e:
        raise Error("the links after the hand-over were not read: " + String(e))
    try:
        bad = BadVersions.load(s.hk_state()).versions()
    except e:
        raise Error("the list of bad versions after the hand-over was not loaded: " + String(e))
    try:
        bad_text = read_text(join(s.hk_state(), String(BAD_VERSIONS_FILE)))
    except e:
        raise Error("the file of bad versions after the hand-over was not read: " + String(e))
    assert_true(
        rec.state
        == State.finished(
            Verdict.failed(Phase.AFTER_COMMIT, Class.RELEASE), Optional[String](String(REASON_SELF_UPDATE_FALLBACK))
        )
    )
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_equal(rec.progress.report_order_id.value(), "order-hostkeeper-1.5.0")
    assert_equal(rec.target_version, NEW)
    assert_equal(after_links, "1.4.0,0.1.0,-")
    assert_equal(len(bad), 1)
    assert_equal(bad[0], NEW)
    assert_equal(bad_text, '{"schema":1,"versions":["1.5.0"]}')
    # The host's scratch directory is removed when its last handle ends, which Mojo does at the last use: keep it to here.
    _ = s^


# Proves the new binary on the Rust record execs nothing and writes nothing at start (the state directory is as it was, no lock
# file made), that the settlement of its start finishes the switch (`current` 1.5.0, `previous` 1.4.0), confirms the update
# `Succeeded` with the promotion the wait kept, keeps the order id and removes `next`, with nothing on the bad list; and that a
# wait written the old way (`awaiting-restart/record.json`, no `next`, no `starts`) is no hand-over for the old binary (no exec, the
# record's bytes untouched) and is confirmed by the new one. Catches a new binary that execs again or takes the lock at start, a
# confirmation that loses the promotion or the order id of the Rust record, and an old-way wait mistaken for a hand-over.
def test_the_new_mojo_daemon_settles_the_rust_records_wait() raises:
    var s = _host("ho_rust_new", "hand-over")
    var before = snapshot(s.rig.state)
    var exec = _FakeExec(s.rig.state)
    assert_true(hand_over(s.rig.state, NEW, exec.copy()) == Handed.settles())
    assert_equal(len(exec.calls.lines()), 0)
    assert_true(snapshot(s.rig.state) == before)

    assert_true(settle_self_update(s.daemon_at(NEW).ctx) == Settled.CONFIRMED)
    var rec = _record(s)
    assert_true(rec.state == State.finished(Verdict.succeeded(True), None))
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_equal(rec.progress.report_order_id.value(), "order-hostkeeper-1.5.0")
    assert_equal(_links(s.layout()), "1.5.0,1.4.0,-")
    assert_equal(len(BadVersions.load(s.hk_state()).versions()), 0)
    assert_false(Bool(lstat(join(s.hk_state(), String(BAD_VERSIONS_FILE)))))
    _ = s^

    var old_way = _host("ho_rust_old_way", "awaiting-restart")
    var written = _record_text(old_way)
    var old_exec = _FakeExec(old_way.rig.state)
    assert_false(Bool(pending(RecordStore(old_way.hk_state()))))
    assert_true(hand_over(old_way.rig.state, OLD, old_exec.copy()) == Handed.not_pending())
    assert_equal(len(old_exec.calls.lines()), 0)
    assert_equal(_record_text(old_way), written)
    old_way.layout().switch(NEW)
    assert_true(settle_self_update(old_way.daemon_at(NEW).ctx) == Settled.CONFIRMED)
    var settled = _record(old_way)
    assert_false(Bool(settled.progress.awaiting_restart))
    assert_true(settled.state.is_finished())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
