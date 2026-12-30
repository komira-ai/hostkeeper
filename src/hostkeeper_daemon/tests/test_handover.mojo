# =============================================================================
# test_handover.mojo -- the hand-over at the start of `hostkeeper daemon` (docs/design/two-programs.md, section 4.3): before its
# config, the old binary execs the one the hand-over waits for, under the state directory's lock and with the count raised, and
# settles the update failed when it cannot; the new binary takes no lock here, and its start confirms the hand-over.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/handover.rs, all seven tests:
# the_old_daemon_execs_the_new_binary_with_the_count_raised_under_the_lock,
# with_the_count_spent_the_old_daemon_settles_failed_and_starts,
# the_new_daemon_execs_nothing_and_its_start_confirms_the_hand_over,
# with_no_hand_over_the_start_writes_nothing_and_takes_no_lock,
# a_daemon_holding_the_state_directory_leaves_the_hand_over_alone,
# a_hand_over_that_cannot_be_locked_or_read_is_left_to_the_start and
# the_process_exec_returns_the_error_of_a_binary_it_cannot_run.
#
# Not ported: none. The exec is a fake that records what it was given (`binary|count|locked`, as one line); the real exec is run
# by the binary's own tests. `at_daemon_start` says what went wrong through an `AlertSink` here: the tests give it a `Notes` to
# fill. The Rust test's `Call` is the line `<binary>|<count in the record, or none>|<whether the lock was held>`.
# =============================================================================

from hostkeeper_daemon.handover import Exec, HandOverError, Handed, ProcessExec, at_daemon_start, hand_over
from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate_start import settle_self_update
from hostkeeper_daemon.settings import LOCK_FILE
from hostkeeper_daemon.start import startup
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import try_hold
from hostkeeper_daemon.testing_assert import snapshot
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon.testing_selfupdate import HK, NEW, OLD, SelfRig, awaiting, fell_back, own
from hostkeeper_hook import VerdictKind
from hostkeeper_steps._sys import IoError, join, lstat, read_text, symlink
from hostkeeper_steps.bad import BadVersions
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.handover import pending
from hostkeeper_steps.layout import Layout, SelfUpdateError, Settled
from hostkeeper_steps.record import RECORD_FILE, AwaitingRestart, State
from hostkeeper_steps.record_store import RecordStore
from std.testing import TestSuite, assert_equal, assert_false, assert_true


# An exec that runs nothing: it notes `binary|starts|locked` (the count the record held then, `none` when it held none, and whether
# the state directory's lock was held) and returns an error, as an exec that could not be made returns.
struct _FakeExec(Exec, Copyable, Movable):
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


# Rewrites the wait of the record of hostkeeper with `starts` and, when `old_way`, without its `next` and count.
def _rewrite_wait(s: SelfRig, starts: Optional[UInt32], old_way: Bool) raises:
    var store = RecordStore(s.hk_state())
    var rec = s.rig.record(HK)
    assert_true(Bool(rec.progress.awaiting_restart), msg="the wait")
    var wait = rec.progress.awaiting_restart.take()
    if old_way:
        wait.next = Optional[String]()
        wait.starts = Optional[UInt32]()
    else:
        wait.starts = starts
    rec.progress.awaiting_restart = Optional[AwaitingRestart](wait^)
    store.save(rec)


# A host of `OLD` that an update to `NEW` handed over to, as the daemon's own update leaves it: `NEW` staged as `versions/0.2.0`,
# `next` naming it, `current` still `OLD` with no `previous`, and the record waiting for `NEW` with `next` and a start count of
# `starts`.
def _handed_over(name: String, starts: UInt32) raises -> SelfRig:
    var s = SelfRig.new(name)
    assert_true(s.daemon().order(s.order(NEW, 1)) == awaiting(False))
    var rec = s.rig.record(HK)
    assert_true(Bool(rec.progress.awaiting_restart), msg="the wait")
    ref wait = rec.progress.awaiting_restart.value()
    assert_true(Bool(wait.next) and wait.next.value() == String(NEW))
    assert_true(Bool(wait.starts) and wait.starts.value() == 0)
    _rewrite_wait(s, Optional[UInt32](starts), False)
    return s^


# `current,previous,next`, `-` for none.
def _links(s: SelfRig) raises -> String:
    var layout = s.layout()
    var named = List[Optional[String]]()
    named.append(layout.current())
    named.append(layout.previous())
    named.append(layout.next())
    var out = String()
    for i in range(len(named)):
        if i > 0:
            out += ","
        out += named[i].value() if named[i] else String("-")
    return out^


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# The update settled as the hand-over's step 3 settles it: `Failed` after the commit, `self_update_fallback`, `NEW` bad, `next`
# removed and `current` still `OLD`.
def _assert_fell_back(s: SelfRig) raises:
    var rec = s.rig.record(HK)
    var fb = fell_back()
    assert_true(rec.state == State.finished(fb[0].copy(), fb[1].copy()))
    assert_false(Bool(rec.progress.awaiting_restart))
    assert_true(BadVersions.load(s.hk_state()).contains(String(NEW)))
    assert_equal(_links(s), String(OLD) + ",-,-")


# Proves an old daemon that execs the new binary once, with the count durable and the lock held: its start execs `versions/0.2.0`
# once, with the count 1 in the record and the state directory's lock held, and, the exec having returned, settles the update
# `Failed`, marks 0.2.0 bad and removes `next`; the lock is let go after. Catches an old daemon that starts on with a hand-over
# waiting, execs before the count is durable, execs without the lock, or retries an exec that came back.
def test_the_old_daemon_execs_the_new_binary_with_the_count_raised_under_the_lock() raises:
    var s = _handed_over("ho-exec", 0)
    var exec = _FakeExec(s.rig.state)
    var log = Notes()
    var handed = at_daemon_start(s.rig.state, String(OLD), exec.copy(), AlertSink.into(log))
    var binary = s.layout().version_path(String(NEW))
    assert_true(handed == Handed.exec_failed(binary, "the fake exec runs nothing"), msg=String(handed))
    var calls = exec.calls.lines()
    assert_equal(len(calls), 1)
    assert_equal(calls[0], binary + "|1|True")
    assert_equal(len(log.lines()), 1)
    assert_equal(
        log.lines()[0],
        "hostkeeper daemon: " + binary + " could not be started, and the update is recorded failed: the fake exec runs nothing",
    )
    _assert_fell_back(s)
    var again = try_hold(s.rig.state)
    assert_true(Bool(again), msg="the lock is let go")
    again.take().release()
    _ = s^


# Proves an old daemon that does not hand over past the count: with the count at 3 its start execs nothing and settles the update
# `Failed`; the daemon then starts, finds nothing to settle, and answers a resend of the order with the failure from the list of
# bad versions. Catches an old daemon that hands over past the count.
def test_with_the_count_spent_the_old_daemon_settles_failed_and_starts() raises:
    var s = _handed_over("ho-spent", 3)
    var exec = _FakeExec(s.rig.state)
    assert_true(hand_over(s.rig.state, String(OLD), exec.copy()) == Handed.fell_back())
    assert_equal(len(exec.calls.lines()), 0)
    _assert_fell_back(s)
    var started = startup(s.rig.settings(), s.ports(), own(String(OLD)))
    var report = started.boot_report()
    assert_true(Bool(report.self_update) and Bool(report.self_update.value().settled))
    assert_true(report.self_update.value().settled.value() == Settled.NOT_PENDING)
    var fb = fell_back()
    assert_true(
        started.daemon_handle().order(s.order(NEW, 1)) == Reply.finished(fb[0].copy(), fb[1].copy(), True)
    )
    started^.end()
    _ = s^


# Proves the new binary execs nothing and its start confirms the hand-over: the start of 0.2.0 takes no lock and changes nothing
# here; the daemon's start then finishes the switch (`previous` the old `current`, `current` 0.2.0), confirms the update
# `Succeeded`, removes `next`, and answers a resend of the order `Succeeded`. Catches the new binary execing again or writing
# before its lock, and a start that does not confirm the hand-over.
def test_the_new_daemon_execs_nothing_and_its_start_confirms_the_hand_over() raises:
    var s = _handed_over("ho-new", 1)
    var exec = _FakeExec(s.rig.state)
    var before = snapshot(s.rig.state)
    assert_true(hand_over(s.rig.state, String(NEW), exec.copy()) == Handed.settles())
    assert_equal(len(exec.calls.lines()), 0)
    assert_true(snapshot(s.rig.state) == before)

    var started = startup(s.rig.settings(), s.ports(), own(String(NEW)))
    var report = started.boot_report()
    assert_true(Bool(report.self_update) and Bool(report.self_update.value().settled))
    assert_true(report.self_update.value().settled.value() == Settled.CONFIRMED)
    assert_equal(_links(s), String(NEW) + "," + String(OLD) + ",-")
    var reply = started.daemon_handle().order(s.order(NEW, 1))
    assert_true(reply.kind == Reply.FINISHED and reply.verdict.kind == VerdictKind.SUCCEEDED and reply.resent, msg=String(reply))
    started^.end()
    _ = s^


# Proves a start that writes, locks or execs nothing when no hand-over waits: with no state directory none is made; with a wait
# written the old way (`current` already switched) nothing changes, and the start of the new binary settles it as it always did.
# Catches a start that writes, locks or execs with no hand-over waiting.
def test_with_no_hand_over_the_start_writes_nothing_and_takes_no_lock() raises:
    var s = SelfRig.new("ho-none")
    var exec = _FakeExec(s.rig.state)
    var missing = s.rig.dir.join("no-state")
    assert_true(hand_over(missing, String(OLD), exec.copy()) == Handed.not_pending())
    assert_false(Bool(lstat(missing)))

    # The old updater switched `current` first and wrote a wait with no `next`; a link `next` stands beside it.
    assert_true(s.daemon().order(s.order(NEW, 1)) == awaiting(False))
    s.layout().switch(String(NEW))
    _rewrite_wait(s, Optional[UInt32](), True)
    var before = snapshot(s.rig.state)
    var log = Notes()
    assert_true(at_daemon_start(s.rig.state, String(OLD), exec.copy(), AlertSink.into(log)) == Handed.not_pending())
    assert_equal(len(exec.calls.lines()), 0)
    assert_true(snapshot(s.rig.state) == before)
    assert_false(Bool(lstat(join(s.rig.state, String(LOCK_FILE)))))
    assert_true(settle_self_update(s.daemon_at(String(NEW)).ctx) == Settled.CONFIRMED)
    _ = s^


# Proves a start that does not write under a daemon that runs: while another holds the state directory's lock, the hand-over is
# left as it is and nothing is exec'd. Catches a start that writes under a daemon that runs.
def test_a_daemon_holding_the_state_directory_leaves_the_hand_over_alone() raises:
    var s = _handed_over("ho-busy", 0)
    var exec = _FakeExec(s.rig.state)
    var held = try_hold(s.rig.state)
    assert_true(Bool(held), msg="the lock")
    var before = snapshot(s.rig.state)
    assert_true(hand_over(s.rig.state, String(OLD), exec.copy()) == Handed.busy())
    assert_equal(len(exec.calls.lines()), 0)
    assert_true(snapshot(s.rig.state) == before)
    held.take().release()
    _ = s^


# Proves a start that is not stopped by a hand-over it cannot read or lock: a lock file that is a link (refused, never followed)
# and a record that does not parse are each an error of `hand_over`, and `at_daemon_start` goes on as with nothing to hand over;
# neither writes. Catches a start stopped by a hand-over it cannot read or lock.
def test_a_hand_over_that_cannot_be_locked_or_read_is_left_to_the_start() raises:
    var s = _handed_over("ho-no-lock", 0)
    var exec = _FakeExec(s.rig.state)
    symlink(s.rig.dir.path, join(s.rig.state, String(LOCK_FILE)))
    var before = snapshot(s.rig.state)
    var locked = False
    try:
        _ = hand_over(s.rig.state, String(OLD), exec.copy())
    except error:
        locked = error.kind == HandOverError.LOCK and error.lock.kind == StartError.IO
        assert_true(locked, msg=String(error))
    assert_true(locked, msg="the lock is a link")
    var log = Notes()
    assert_true(at_daemon_start(s.rig.state, String(OLD), exec.copy(), AlertSink.into(log)) == Handed.not_pending())
    assert_equal(len(exec.calls.lines()), 0)
    assert_true(snapshot(s.rig.state) == before)
    _ = s^

    var g = _handed_over("ho-garbage", 0)
    var exec_g = _FakeExec(g.rig.state)
    _put(join(g.hk_state(), String(RECORD_FILE)), "garbage")
    var unread = False
    try:
        _ = hand_over(g.rig.state, String(OLD), exec_g.copy())
    except error:
        unread = error.kind == HandOverError.SELF_UPDATE and error.self_update.kind == SelfUpdateError.RECORD
        assert_true(unread, msg=String(error))
    assert_true(unread, msg="the record is garbage")
    var log_g = Notes()
    assert_true(at_daemon_start(g.rig.state, String(OLD), exec_g.copy(), AlertSink.into(log_g)) == Handed.not_pending())
    assert_equal(len(exec_g.calls.lines()), 0)
    assert_equal(read_text(join(g.hk_state(), String(RECORD_FILE))), "garbage")
    _ = g^


# Proves the host's exec does not report success it did not have: a binary that is not there comes back as the error `execve`
# gave, `NotFound`. Catches the host's exec reporting success it did not have.
def test_the_process_exec_returns_the_error_of_a_binary_it_cannot_run() raises:
    var scratch = Scratch.new("ho")
    var args = List[String]()
    args.append("daemon")
    var exec = ProcessExec(args^)
    var error = exec.exec(scratch.join("missing"))
    assert_equal(error.kind, IoError.NOT_FOUND, msg=String(error))
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
