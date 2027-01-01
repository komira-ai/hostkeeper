# =============================================================================
# test_loop_deferral.mojo -- the deferral at the loop's level: its retry time in
# unix seconds on disk, the order it holds back, and what a restart, a clock set
# back, a state directory that takes no writes and a verdict given back by the
# records do to it.
# =============================================================================
#
# The port of the loop-level tests of crates/hostkeeper-link/tests/heartbeat/
# deferral.rs (the file-level ones are test_deferral_file). The file is held
# as the compact text the loop writes (the Rust tests read it as a value); the
# schema of kbf's agent is not ported. The tests that take write rights from a
# directory (mode 0500) give them back before they end.
# =============================================================================

from runtime_paths import test_tmpdir
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, join, lstat, mkdir, mkfifo, read_text, remove_tree, write_private

from hostkeeper_link.beat import ServiceFacts
from hostkeeper_link.deferral import DEFERRAL_FILE, MAX_RETRY_SECS, TEMP_FILE
from hostkeeper_link.fakes_dispatch import FakePorts, Rig, START_MONO, START_UNIX, World
from hostkeeper_link.fakes_ports import (
    FakeSink,
    SinkRule,
    forced,
    reason,
    recorded,
    reply_of,
    reply_with,
    reply_without_order,
    service,
    update,
    verdict_of,
    version,
)
from hostkeeper_link.heartbeater import Heartbeater
from hostkeeper_link.names import Reason
from hostkeeper_link.order import Acknowledged, Order, OrderResult, Outcome, Reply
from hostkeeper_link.ports import BeatOutcome
from hostkeeper_link.words import Feature


def _eisdir() -> String:
    """What the loop says of a deferral file that is a directory it cannot remove: unlinking a directory is EISDIR on Linux and
    EPERM on a Mac."""
    comptime if CompilationTarget.is_macos():
        return "error: the deferral of x is not written: Operation not permitted (os error 1)"
    else:
        return "error: the deferral of x is not written: Is a directory (os error 21)"


comptime _EACCES = "error: the deferral of x is not written: Permission denied (os error 13)"


def _beat(mut heartbeater: Heartbeater[FakePorts]):
    _ = heartbeater.beat_once()


def _strings(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return out^


def _deferred(order: Order) raises -> OrderResult:
    """The verdict of `order`: deferred for 600 seconds (`drain_bound`)."""
    var result = verdict_of(order, Outcome.deferred(600))
    result.reason = Optional[Reason](reason("drain_bound"))
    return result^


def _deferring_once() -> World:
    """An executor that defers try 1 of every update, and lets every later try succeed."""
    return World.with_orders(FakeSink.answering(SinkRule(Outcome.deferred(600)).to_try(1).because("drain_bound")))


def _ask(rig: Rig, order_try: UInt64, to: String) raises:
    """An update of `x` to `to`, try `order_try` of order `o-1`, from a coordinator that advertises `deferred-v1`."""
    rig.world.link.answer(reply_with(update("o-1", order_try, "x", to), Feature.DEFERRED_V1))


def _defer(rig: Rig) raises -> Heartbeater[FakePorts]:
    """Runs try 1 of the update of `x` to 2.0, which defers, and the beat that takes its verdict."""
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    _ask(rig, 1, "2.0")
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    return heartbeater^


def _file_of(rig: Rig) -> String:
    return join(rig.service_dir("x"), DEFERRAL_FILE)


def _on_disk(target: String, reason: String, retry_after_unix: UInt64) -> String:
    """The file the loop writes."""
    return '{"target":"' + target + '","reason":"' + reason + '","retry_after_unix":' + String(retry_after_unix) + "}"


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


def _write(path: String, text: String) raises:
    write_private(path, text.as_bytes())


def _log(rig: Rig) -> List[String]:
    return rig.world.log.lines()


def _beat_services(rig: Rig, at: Int) -> List[ServiceFacts]:
    return rig.world.link.beats()[at].services.copy()


# Proves a retry time is kept in unix seconds on disk (as text and numbers of the file's schema, not the monotonic clock), an
# order is not run again before its retry time and runs at it, and its success ends the deferral. Catches a retry time kept on
# the monotonic clock (meaningless after a reboot) or as a string, and an order run again before its retry time or held back
# after it.
def test_a_deferred_order_is_not_retried_before_its_retry_time_and_the_time_is_in_unix_seconds_on_disk() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_time", _deferring_once())
    var heartbeater = _defer(rig)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + 600))
    assert_true(START_UNIX != START_MONO)

    # One second before the retry time, a new try of the same update is not run.
    rig.world.clock.advance(599)
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_true(
        _log(rig) == _strings("order o-1 try 2 of x is not run: deferred until unix second " + String(START_UNIX + 600))
    )
    _beat(heartbeater)
    var report = _beat_services(rig, 3)[0].deferred.value().copy()
    assert_equal(report.retry_after_secs, 1)

    # At the retry time it runs, and its success ends the deferral.
    rig.world.clock.advance(1)
    _ask(rig, 3, "2.0")
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    assert_false(_exists(_file_of(rig)))
    assert_equal(len(rig.world.orders.orders()), 2)


# Proves a retry time survives a restart: a new loop over the same state directory still holds the target back, and another
# target is not held back. Catches a retry time kept only in memory.
def test_retry_time_survives_a_restart() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_restart", _deferring_once())
    _ = _defer(rig)
    var heartbeater = rig.heartbeater()
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    rig.world.link.answer(reply_with(update("o-2", 2, "x", "2.1"), Feature.DEFERRED_V1))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)


# Proves a deferral holds back only an update, and only while the reply advertises `deferred-v1`. Catches a deferral that holds
# a target back for a coordinator that did not advertise `deferred-v1` (kbf's agent never declines then), or a forced order held
# back by one.
def test_a_deferral_holds_back_only_an_update_and_only_with_deferred_v1() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_scope", _deferring_once())
    var heartbeater = _defer(rig)
    rig.world.link.answer(reply_with(update("o-1", 2, "x", "2.0")))
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)

    var other = Rig.with_world(test_tmpdir(), "deferral_forced", _deferring_once())
    var second = _defer(other)
    other.world.link.answer(reply_with(forced("o-9", 1, "x", "2.0"), Feature.DEFERRED_V1, Feature.FORCED_V1))
    _beat(second)
    assert_equal(other.world.dispatch.pending(), 1)


# Proves a verdict on another target, or a forced one, does not end the deferral of a target: the deferred target is still held
# back until its retry time. Catches such a verdict ending the deferral.
def test_a_verdict_on_another_target_or_a_forced_one_keeps_the_deferral() raises:
    var sink = FakeSink.answering(SinkRule(Outcome.failed()).only_forced(True))
    sink.add(SinkRule(Outcome.failed()).for_version("2.1"))
    sink.add(SinkRule(Outcome.deferred(600)).because("drain_bound"))
    var rig = Rig.with_world(test_tmpdir(), "deferral_other_target", World.with_orders(sink^))
    var heartbeater = _defer(rig)
    rig.world.link.answer(reply_with(update("o-2", 1, "x", "2.1"), Feature.DEFERRED_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_with(forced("o-3", 1, "x", "2.0"), Feature.DEFERRED_V1, Feature.FORCED_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(len(rig.world.orders.orders()), 3)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + 600))


# Proves a far retry time (a file that says the end of time) is capped once and written, moves only nearer, and expires after
# the cap, across a restart; and that a clock set back holds the target for one cap from the new time, not for the jump. Catches
# a far retry time read again as far at every read (it would never expire), a cap that is not kept across a restart, and a clock
# set back that holds the target for the whole jump.
def test_a_far_retry_time_is_capped_once_and_expires_after_the_cap() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_far", _deferring_once())
    rig.install([recorded("x", "1.0")])
    _write(_file_of(rig), '{"target":"2.0","reason":"drain_bound","retry_after_unix":18446744073709551615}')
    var heartbeater = rig.heartbeater()
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + MAX_RETRY_SECS))

    # After a restart half-way, the file still says the capped time, not one cap from now.
    rig.world.clock.advance(MAX_RETRY_SECS // 2)
    _ = heartbeater^
    var second = rig.heartbeater()
    _ask(rig, 3, "2.0")
    _beat(second)
    assert_equal(rig.world.dispatch.pending(), 0)
    rig.world.clock.advance(MAX_RETRY_SECS // 2)
    _ask(rig, 4, "2.0")
    _beat(second)
    assert_equal(rig.world.dispatch.pending(), 1)

    # A clock set back holds the target for one cap from the new time, not for the jump.
    var back_rig = Rig.with_world(test_tmpdir(), "deferral_clock_back", _deferring_once())
    var third = _defer(back_rig)
    var back = START_UNIX - 100000
    back_rig.world.clock.set_unix(back)
    _ask(back_rig, 2, "2.0")
    _beat(third)
    assert_equal(back_rig.world.dispatch.pending(), 0)
    back_rig.world.clock.set_unix(back + MAX_RETRY_SECS)
    _ask(back_rig, 3, "2.0")
    _beat(third)
    assert_equal(back_rig.world.dispatch.pending(), 1)


# Proves a deferral file the loop cannot use is logged, removed and ignored: it reports no deferral, runs the order, says what
# it did, and removes the file at the next heartbeat; a FIFO in its place does not stop the heartbeat and goes; a file it cannot
# remove (a directory) is said once however many heartbeats try again. Catches a loop that trusts an unusable deferral file,
# waits on a FIFO, stops on it, or keeps it, or says a file it cannot remove at every heartbeat.
def test_an_unusable_deferral_file_is_logged_removed_and_ignored() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_unusable")
    rig.install([recorded("x", "1.0")])
    var path = _file_of(rig)
    _write(path, '{"target":".bad","reason":"x","retry_after_unix":1}')
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_without_order(Feature.DEFERRED_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_false(_beat_services(rig, 1)[0].deferred)
    _beat(heartbeater)
    assert_false(_exists(path))
    assert_true(
        _log(rig)
        == _strings(
            "error: the deferral of x is not used and is removed: "
            + path
            + " holds a target or a reason outside its grammar"
        )
    )

    # A FIFO in its place: the heartbeat goes on, the order runs, the FIFO goes.
    var fifo_rig = Rig.new(test_tmpdir(), "deferral_fifo")
    fifo_rig.install([recorded("x", "1.0")])
    var fifo_path = _file_of(fifo_rig)
    mkfifo(fifo_path, 0o600)
    var second = fifo_rig.heartbeater()
    _ask(fifo_rig, 1, "2.0")
    assert_true(second.beat_once() == BeatOutcome.sent())
    assert_equal(fifo_rig.world.dispatch.pending(), 1)
    _beat(second)
    assert_false(_exists(fifo_path))

    # A directory in its place cannot be removed: said once, however many heartbeats try again.
    var dir_rig = Rig.new(test_tmpdir(), "deferral_directory")
    dir_rig.install([recorded("x", "1.0")])
    var dir_path = _file_of(dir_rig)
    mkdir(dir_path)
    var third = dir_rig.heartbeater()
    _ask(dir_rig, 1, "2.0")
    _beat(third)
    assert_equal(dir_rig.world.dispatch.pending(), 1)
    _beat(third)
    _beat(third)
    assert_true(
        _log(dir_rig)
        == _strings("error: the deferral of x is not used and is removed: " + dir_path + " is not a regular file", _eisdir())
    )


# Proves a deferral whose write failed holds its target back from memory, the failure is said once over three heartbeats, and
# the file is written, in a directory made for it, at the first heartbeat after the state directory takes writes again: with
# no step-record directory of `x` and a state directory that takes no new one. Catches a deferral whose write failed letting its
# target run at once (the loop would forget the retry time), and a failed write not tried again, not said, or said at every
# heartbeat.
def test_a_deferral_that_cannot_be_written_holds_the_target_back_and_is_written_later() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_unwritable", _deferring_once())
    rig.world.records.set([recorded("x", "1.0")])
    var state = rig.state()
    chmod(state, 0o500)
    var heartbeater = rig.heartbeater()
    _ask(rig, 1, "2.0")
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    var shown = _beat_services(rig, 1)[0].last_update.value().copy()
    assert_true(shown.outcome == Outcome.deferred(600))
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    var expected = _strings(
        _EACCES, "order o-1 try 2 of x is not run: deferred until unix second " + String(START_UNIX + 600)
    )
    assert_true(_log(rig) == expected)
    chmod(state, 0o700)
    _beat(heartbeater)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + 600))
    assert_equal(len(_log(rig)), 2)


# Proves a removal that failed is not forgotten: the target runs, the failure is said once, and the file goes once the directory
# takes it. Catches a removal that failed being forgotten (the deferral would come back from the file after a restart), holding
# the target back, or said at every heartbeat.
def test_a_deferral_whose_removal_fails_is_removed_later() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_unremovable", _deferring_once())
    var heartbeater = _defer(rig)
    var dir = rig.service_dir("x")
    chmod(dir, 0o500)
    rig.world.link.answer(reply_with(update("o-1", 2, "x", "2.0")))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    _ask(rig, 3, "2.0")
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 1)
    assert_true(_exists(_file_of(rig)))
    chmod(dir, 0o700)
    _beat(heartbeater)
    assert_false(_exists(_file_of(rig)))
    assert_true(_log(rig) == _strings(_EACCES))


# Proves a daemon that died after the executor recorded a deferral and before the loop wrote its retry time is made good: the
# new loop resends the verdict and holds the target back from now, and a later restart keeps the time on disk. Catches a
# deferred verdict whose deferral was never written leaving the target to run at once after a restart.
def test_a_deferred_verdict_whose_deferral_was_never_written_holds_the_target_after_a_restart() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_crash")
    var order = update("o-1", 1, "x", "2.0")
    var waiting = recorded("x", "1.0")
    waiting.last_result = Optional[OrderResult](_deferred(order))
    rig.install([waiting^])
    var heartbeater = rig.heartbeater()
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + 600))
    assert_true(_beat_services(rig, 0)[0].last_update.value().order == order.reference())

    # Another restart, later: the deferral on disk is the one kept, not started again from now.
    _ = heartbeater^
    rig.world.clock.advance(300)
    var second = rig.heartbeater()
    _ask(rig, 3, "2.0")
    _beat(second)
    assert_equal(rig.world.dispatch.pending(), 0)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + 600))


# Proves a deferral whose verdict gives no reason is kept under the reason `deferred`. Catches a deferral with no reason being
# dropped, or written with a reason outside the grammar kbf's agent reads.
def test_a_deferral_with_no_reason_is_kept_under_the_reason_deferred() raises:
    var world = World.with_orders(FakeSink.answering(SinkRule(Outcome.deferred(60))))
    var rig = Rig.with_world(test_tmpdir(), "deferral_no_reason", world^)
    var heartbeater = _defer(rig)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "deferred", START_UNIX + 60))
    rig.world.link.answer(reply_without_order(Feature.DEFERRED_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_beat_services(rig, 3)[0].deferred.value().reason == reason("deferred"))


# Proves a retry time on record that has passed is not started again by a restart: at the retry time and after it, the
# recovered deferred verdict leaves the record as it is and the target runs. Catches a wait that would renew at every restart.
def test_a_restart_at_or_after_the_retry_time_on_record_does_not_start_the_wait_again() raises:
    var rig = Rig.new(test_tmpdir(), "deferral_ended")
    var order = update("o-1", 1, "x", "2.0")
    var waiting = recorded("x", "1.0")
    waiting.last_result = Optional[OrderResult](_deferred(order))
    rig.install([waiting^])
    var on_record = _on_disk("2.0", "drain_bound", START_UNIX + 600)
    _write(_file_of(rig), on_record)
    var times: List[UInt64] = [START_UNIX + 600, START_UNIX + 5000]
    for i in range(2):
        rig.world.clock.set_unix(times[i])
        var heartbeater = rig.heartbeater()
        _ask(rig, UInt64(i + 2), "2.0")
        _beat(heartbeater)
        assert_equal(rig.world.dispatch.pending(), 1)
        assert_true(rig.world.dispatch.run_next())
        _ = heartbeater^
        assert_equal(read_text(_file_of(rig)), on_record)


def _recovered(name: String, forced_verdict: Bool) raises:
    var rig = Rig.with_world(test_tmpdir(), name, _deferring_once())
    _ = _defer(rig)
    assert_true(_exists(_file_of(rig)))
    var order = update("o-1", 1, "x", "2.0")
    var result = verdict_of(order, Outcome.succeeded())
    result.forced = forced_verdict
    var back = recorded("x", "1.0")
    back.last_result = Optional[OrderResult](result^)
    rig.install([back^])
    var heartbeater = rig.heartbeater()
    rig.world.link.answer(reply_without_order(Feature.DEFERRED_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    var beats = rig.world.link.beats()
    var last = beats[len(beats) - 1].services[0].copy()
    assert_equal(Bool(last.deferred), forced_verdict)


# Proves a hooked verdict of the deferral's target given back by the records after a restart ends the deferral as it does when
# the order runs in the loop, and a forced one keeps it. Catches a deferral left standing beside the verdict that ended it (the
# settled update of the daemon itself, whose binary before the restart wrote the deferral).
def test_a_verdict_given_back_after_a_restart_ends_the_deferral_of_its_target() raises:
    _recovered("deferral_recover_hooked", False)
    _recovered("deferral_recover_forced", True)


# Proves a deferred verdict is kept until acknowledged by a coordinator that does not read deferrals: to a coordinator that
# advertises `verdict-acks-v1` and not `deferred-v1`, try 1's verdict, shaped as a failure, is sent first, and try 2's once
# try 1's is acknowledged. Catches a deferred verdict dropped while such a coordinator still waits to acknowledge it.
def test_a_deferred_verdict_is_kept_until_acknowledged_by_a_coordinator_that_does_not_read_deferrals() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_shaped_acked", _deferring_once())
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var first = update("o-1", 1, "x", "2.0")
    var second = update("o-1", 2, "x", "2.0")
    rig.world.link.answer(reply_with(first, Feature.VERDICT_ACKS_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_with(second, Feature.VERDICT_ACKS_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    var acknowledging = Reply()
    acknowledging.acknowledged.append(Acknowledged(service("x"), first.reference()))
    acknowledging.features = [Feature.VERDICT_ACKS_V1]
    rig.world.link.answer(acknowledging^)
    _beat(heartbeater)
    _beat(heartbeater)
    for at in range(1, 3):
        var sent = _beat_services(rig, at)[0].last_update.value().copy()
        assert_true(sent.order == first.reference())
        assert_true(sent.outcome == Outcome.failed())
    assert_true(_beat_services(rig, 3)[0].last_update.value() == verdict_of(second, Outcome.succeeded()))


# Proves a deferred verdict queued while the coordinator did not read deferrals does not stay ahead of the verdicts after it
# once the coordinator does: try 1 defers and try 2 succeeds while the replies advertise `verdict-acks-v1` alone; once a reply
# advertises `deferred-v1` too, the next heartbeat carries try 2's verdict. Catches such a verdict kept ahead, sent as no verdict
# and never acknowledged.
def test_a_deferred_verdict_queued_before_the_coordinator_reads_deferrals_does_not_hide_the_next() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_queued_before", _deferring_once())
    rig.install([recorded("x", "1.0")])
    var heartbeater = rig.heartbeater()
    var second = update("o-1", 2, "x", "2.0")
    rig.world.link.answer(reply_with(update("o-1", 1, "x", "2.0"), Feature.VERDICT_ACKS_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_with(second, Feature.VERDICT_ACKS_V1))
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    rig.world.link.answer(reply_without_order(Feature.DEFERRED_V1, Feature.VERDICT_ACKS_V1))
    _beat(heartbeater)
    _beat(heartbeater)
    assert_true(_beat_services(rig, 3)[0].last_update.value() == verdict_of(second, Outcome.succeeded()))


# Proves a failed write is said once over two heartbeats, said again when it fails another way, and said again after a write
# that succeeded when the same failure comes back. Catches a failed write said at every heartbeat, or never again once it was
# said.
def test_a_failed_write_is_said_again_when_it_fails_another_way_or_after_a_write_that_succeeded() raises:
    var rig = Rig.with_world(test_tmpdir(), "deferral_said_again", _deferring_once())
    rig.install([recorded("x", "1.0")])
    var dir = rig.service_dir("x")
    var temp = join(dir, TEMP_FILE)
    mkdir(temp)
    var heartbeater = rig.heartbeater()
    _ask(rig, 1, "2.0")
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    _beat(heartbeater)
    remove_tree(temp)
    chmod(dir, 0o500)
    _beat(heartbeater)
    _beat(heartbeater)
    chmod(dir, 0o700)
    _beat(heartbeater)
    assert_equal(read_text(_file_of(rig)), _on_disk("2.0", "drain_bound", START_UNIX + 600))

    # Try 2 at the retry time succeeds, which ends the deferral; its removal fails as before.
    chmod(dir, 0o500)
    rig.world.clock.advance(600)
    _ask(rig, 2, "2.0")
    _beat(heartbeater)
    assert_true(rig.world.dispatch.run_next())
    _beat(heartbeater)
    _beat(heartbeater)
    chmod(dir, 0o700)
    _beat(heartbeater)
    assert_false(_exists(_file_of(rig)))
    assert_true(_log(rig) == _strings(_eisdir(), _EACCES, _EACCES))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
