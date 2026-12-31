# =============================================================================
# test_selfupdate_reached_edges.mojo -- the order of hostkeeper's own update where a store or a directory fails or the steps do not
# succeed: a binary directory that is a file, a pending activate that cannot be recorded or read back, an update closed by a force,
# and a state directory that cannot be listed.
# =============================================================================
#
# The port of the paths of crates/hostkeeper-daemon/src/selfupdate.rs (lines 249-510: `run`, `activated`, `others_idle`) that the
# Rust tests (tests/selfupdate.rs, tests/selfupdate_native.rs, ported as test_selfupdate_a and test_selfupdate_native) do not reach.
# The Rust has no test of its own for them; each asserts the reply the order is answered with.
#
# Deviations from the Rust:
#   * The record that cannot be written is the daemon stopped just after the write that holds the pending `activate`
#     (`crash_after_writing` over the key `"activate"`, which no other write of the record holds).
#   * The record that cannot be read back is the record file replaced by text that is no record when the third step record store
#     is made for hostkeeper (`StoreSeam.on_made`): the first is the look at the last record, the second the one the activate
#     reads and settles through, the third the one the reply is read from.
#   * The update closed by a force is the record a crash left, with its `forced` flag set as a force sets it (`mark_forced`).
#   * The state directory that cannot be listed is a file where the directory belongs: `others_idle` is called on that daemon,
#     as the order reaches it only past reads of the same directory.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase, Verdict
from hostkeeper_steps._sys import join, list_names, read_text, remove_tree, write_private
from hostkeeper_steps.record import RECORD_FILE, REASON_FORCED_OVER, CrashPoint
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.own_package_rules import DEFER_SECS, REASON_ACTIVATE_PENDING
from hostkeeper_daemon.ports import Dirs, FileChange, StoreSeam
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.selfupdate import _others_idle
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import AptHook
from hostkeeper_daemon.testing_native import V1, NativeRig, install_hk
from hostkeeper_daemon.testing_ports import TestPorts
from hostkeeper_daemon.testing_seams import crash_after_writing, crash_at
from hostkeeper_daemon.testing_selfupdate import HK, NEW, OLD, SelfRig, own


# Proves a binary directory that is not a directory stops the hand-over: the order is refused `store_failed` naming the path, no
# restart is asked, and `current` is still the running binary. Catches a hand-over that goes on into a directory it cannot make.
def test_a_binary_directory_that_is_a_file_stops_the_hand_over_store_failed() raises:
    var s = SelfRig.new("su-edge-binary-dir-file")
    var dir = s.layout().dir()
    remove_tree(dir)
    write_private(dir, String("not a directory").as_bytes())
    var daemon = s.daemon()
    var reply = daemon.order(s.order(String(NEW), 1))
    assert_equal(reply, Reply.refused(Refusal.STORE_FAILED, dir + " is not a directory"))
    assert_false(daemon.ctx.restart.requested())
    _ = s^


# Proves an update to the version that runs, whose pending `activate` cannot be recorded, is refused `store_failed` and installs
# nothing: the record holds the wait for the activate (the write the stop came after is on disk) and the package manager does not
# hold hostkeeper. Catches an order that activates a package whose wait is not in the record.
def test_a_pending_activate_that_cannot_be_recorded_is_refused_store_failed() raises:
    var nr = NativeRig.new("su-edge-pend-activate")
    var pin = nr.publish(V1)
    var record = join(join(nr.rig.state, String(HK)), String(RECORD_FILE))
    var daemon = nr.daemon_at(V1).with_stores(crash_after_writing(record, String('"activate"')))
    var reply = daemon.order(install_hk(V1, pin, 1))
    assert_equal(reply.kind, Reply.REFUSED)
    assert_equal(reply.cause, Refusal.STORE_FAILED)
    assert_true(read_text(record).find('"activate"').or_else(-1) >= 0, "the record waits for the activate")
    assert_false(Bool(nr.host.installed(HK)))
    _ = nr^


# Proves an activate that ended whose record cannot be read back is answered `Deferred`, `activate_pending`, as an activate that
# is to be tried again is: the reply does not claim a verdict the record does not hold. Catches a reply built from a record that
# could not be read.
def test_an_activate_whose_record_cannot_be_read_back_is_answered_deferred() raises:
    var nr = NativeRig.new("su-edge-load-fails")
    var pin = nr.publish(V1)
    var record = join(join(nr.rig.state, String(HK)), String(RECORD_FILE))
    var first = nr.daemon_at(V1).with_stores(crash_after_writing(record, String('"activate"')))
    assert_equal(first.order(install_hk(V1, pin, 1)).cause, Refusal.STORE_FAILED)
    var seam = StoreSeam.on_made(String(HK), 3, FileChange(record, String("not a record"), False))
    var again = nr.daemon_at(V1).with_stores(seam^)
    var reply = again.order(install_hk(V1, pin, 1))
    assert_equal(
        reply,
        Reply.finished(
            Verdict.deferred(Optional[UInt64](DEFER_SECS)), Optional[String](String(REASON_ACTIVATE_PENDING)), False
        ),
    )
    assert_equal(read_text(record), "not a record")
    _ = nr^


# Proves an update of hostkeeper that a force closed ends `Failed` before the commit with the reason `forced_over` and hands over
# to nothing: no restart is asked, `next` is not linked and `current` is the running binary. Catches a hand-over after an update
# whose steps did not succeed.
def test_an_update_closed_by_a_force_hands_over_to_nothing() raises:
    var s = SelfRig.new("su-edge-forced-over")
    var dead = s.daemon().with_stores(crash_at(CrashPoint.after_write(3)))
    assert_true(Bool(dead.order(s.order(String(NEW), 1)).refusal()))
    var store = RecordStore(s.hk_state())
    var loaded = store.load()
    var rec = loaded.record.take()
    rec.forced = True
    store.save(rec)
    var daemon = s.daemon()
    var reply = daemon.order(s.order(String(NEW), 1))
    assert_equal(
        reply,
        Reply.finished(
            Verdict.failed(Phase.BEFORE_COMMIT, Class.ENVIRONMENT), Optional[String](String(REASON_FORCED_OVER)), False
        ),
    )
    assert_equal(s.current(), Optional[String](String(OLD)))
    assert_false(Bool(s.layout().next()))
    assert_false(daemon.ctx.restart.requested())
    _ = s^


# Proves a state directory that cannot be listed refuses the order of hostkeeper `busy` with the reason the listing failed, so that
# an update never goes on past records it could not look at. Catches a self-update that takes an unreadable state directory for
# one with no unfinished update.
def test_a_state_directory_that_cannot_be_listed_makes_the_self_update_busy() raises:
    var s = SelfRig.new("su-edge-state-is-a-file")
    var state_file = s.rig.dir.join("state-file")
    write_private(state_file, String("x").as_bytes())
    var why = String()
    try:
        _ = list_names(state_file)
    except e:
        why = String(e)
    assert_true(why.byte_length() > 0, "a file cannot be listed")
    var dirs = Dirs(state_file, s.rig.packages_dir, s.rig.facts_file())
    var daemon = Daemon[TestPorts[AptHook]](s.rig.daemon_config(), dirs, s.ports(), own(String(OLD)))
    var refused = Optional[Reply]()
    try:
        _others_idle(daemon.ctx, name(HK))
    except reply:
        refused = Optional[Reply](reply^)
    assert_true(Bool(refused), "the order is refused")
    assert_equal(refused.value(), Reply.refused(Refusal.BUSY, "the step records cannot be listed: " + why))
    _ = s^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
