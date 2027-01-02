# =============================================================================
# test_stream_lane.mojo -- the stream lane: an upgraded stream run to its end by a thread of the lane, a `101` that was not written, and a lane that is full.
# =============================================================================
#
# The stream lane takes the connections the connection lane served up to a `101` and runs each to its end on a thread of its own. Here the stream is the fleet's
# in-memory `DuplexConn` (the lane is generic over its stream), over the api package's console rig. `DuplexConn` is not shared between threads, so no test touches
# an end the lane holds while the lane runs: the client's whole input is queued before the work is submitted, the lane ends the stream itself (the end of the client's
# input, or the console's drain, which is the stop's own path), and the test reads the other ends only once the connection has been let go, which it sees as the count
# of the `Graceful` that counted it open returning to zero. Every wait is a count of tries of a short sleep; no test reads a clock.
#
# Not tested here: the wait on a real socket between two steps (`IDLE_WAIT_MS`) and the sweep that runs every `SWEEP_EVERY_SECS` of the coordinator's clock; the first
# is a poll on the descriptor of a TLS connection, proved by the whole-program tests of the integration, the second is the api package's `sweep_console`, proved in
# test_run_upgrade.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true
from std.time import sleep

from hostkeeper_coordinator_console.testing import MAC
from hostkeeper_coordinator_console.testing_stream import Client, masked
from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory

from hostkeeper_coordinator_api.accept import Accepted
from hostkeeper_coordinator_api.graceful import Graceful, Open
from hostkeeper_coordinator_api.login_testing import sign_in
from hostkeeper_coordinator_api.route import route
from hostkeeper_coordinator_api.testing import FakeEnrolling
from hostkeeper_coordinator_api.testing_attach import attach_ssh
from hostkeeper_coordinator_api.testing_upgrade import (
    TOKEN,
    World,
    bearer_offer,
    opening,
    stream_of,
    with_cookie,
)
from hostkeeper_coordinator_api.types import Upgrade
from hostkeeper_coordinator_api.websocket_routes import TERMINAL_PATH

from hostkeeper_coordinator.shared_api import SharedApi
from hostkeeper_coordinator.stream_lane import StreamLane, StreamWork, queue_capacity

comptime _Shared = SharedApi[Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Work = StreamWork[DuplexConn, Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock]
comptime _Lane = StreamLane[DuplexConn, Fake, FakeEnrolling, FakeKeys, SpentInMemory, SettableClock]

comptime _TRIES = 24000
comptime _TRY_SECS = 0.005
comptime _QUEUE_LOOKS = 64


def _close_frame() -> List[UInt8]:
    var code = List[UInt8]()
    code.append(0x03)
    code.append(0xE8)
    return masked(0x8, Span(code))


def _text(text: String) -> List[UInt8]:
    return masked(0x1, text.as_bytes())


def _work(
    var stream: DuplexConn,
    upgrade: Upgrade,
    var ahead: List[UInt8],
    written: Bool,
    graceful: Graceful,
    shared: _Shared,
) -> _Work:
    """The work for an upgraded stream that is counted open on `graceful`."""
    return _Work(stream^, upgrade, ahead^, written, Optional[Open](graceful.open()), Optional[Accepted](), Int32(-1), shared.copy())


def _let_go(graceful: Graceful) -> Bool:
    """Whether every connection counted on `graceful` was let go, looking up to `_TRIES` times."""
    for _ in range(_TRIES):
        if graceful.count() == 0:
            return True
        sleep(_TRY_SECS)
    return False


def _lines(fake: Fake, action: String) -> List[String]:
    """The reasons of the audit lines of `action`."""
    var out = List[String]()
    var all = fake.audit()
    for i in range(len(all)):
        if all[i].action == action:
            out.append(all[i].detail.reason.value().copy() if all[i].detail.reason else String())
    return out^


# ---- the lane ---------------------------------------------------------------------------------------------------------------


def test_the_queue_holds_the_smallest_power_of_two_that_fits_the_streams() raises:
    """Proves: the capacity is the smallest power of two that is at least the number asked for, and at least one."""
    assert_equal(queue_capacity(0), 2)
    assert_equal(queue_capacity(1), 2)
    assert_equal(queue_capacity(2), 2)
    assert_equal(queue_capacity(3), 4)
    assert_equal(queue_capacity(64), 64)
    assert_equal(queue_capacity(65), 128)
    assert_equal(queue_capacity(1024), 1024)


def test_a_lane_has_as_many_threads_as_it_was_made_with_and_none_fewer_than_one() raises:
    """Proves: `thread_count` is the number of streams the lane was made for, and a lane of none is refused, naming the lane's rule."""
    var lane = _Lane(3)
    assert_equal(lane.thread_count(), 3)
    with assert_raises(contains="threads must be at least 1"):
        _ = _Lane(0)


# ---- a stream whose `101` was not written -----------------------------------------------------------------------------------


def test_a_stream_whose_101_was_not_written_ends_its_attach_and_runs_nothing() raises:
    """Proves: a work whose `101` could not be written ends what its route attached (no upgrade is left pending, one `console_close` line names `not_upgraded`), its
    connection is let go, and the client reads the end of the stream: nothing was written to it."""
    var w = World("sl-not-written")
    var id = w.open("operator")
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    var shared = _Shared(w.rig.take_api())
    assert_equal(shared.upgrades_pending(), 1)
    var server = DuplexConn(1 << 10)
    var client = server.peer()
    var graceful = Graceful()
    var lane = _Lane(1)
    var refused = lane.submit(_work(server^, answer.upgrade.value(), List[UInt8](), False, graceful, shared))
    assert_false(Bool(refused))
    assert_true(_let_go(graceful), "the lane let go of the connection")
    assert_equal(shared.upgrades_pending(), 0)
    var lines = _lines(w.rig.fake, "console_close")
    assert_equal(len(lines), 1)
    assert_true(lines[0].find("not_upgraded").__bool__(), lines[0])
    var got = List[UInt8]()
    assert_equal(client.try_read(got, 16), 0)


def test_a_ticket_that_names_nothing_runs_nothing_and_lets_the_connection_go() raises:
    """Proves: a console upgrade and a terminal upgrade whose tickets name nothing end without a line of the audit, and their connections are let go."""
    var w = World("sl-no-ticket")
    var shared = _Shared(w.rig.take_api())
    var graceful = Graceful()
    var lane = _Lane(1)
    var first = lane.submit(_work(DuplexConn(16), Upgrade(Upgrade.CONSOLE, 99), List[UInt8](), True, graceful, shared))
    assert_false(Bool(first))
    assert_true(_let_go(graceful), "the console's connection was let go")
    var second = lane.submit(_work(DuplexConn(16), Upgrade(Upgrade.TERMINAL, 99), List[UInt8](), True, graceful, shared))
    assert_false(Bool(second))
    assert_true(_let_go(graceful), "the terminal's connection was let go")
    assert_equal(len(_lines(w.rig.fake, "console_close")), 0)


# ---- a stream that is run ---------------------------------------------------------------------------------------------------


def test_a_console_stream_is_relayed_by_the_lane_and_ends_with_the_client() raises:
    """Proves: the text the client sent ahead reaches the device the console dialled, the client's close ends the stream, the client reads a close frame, no upgrade is
    left pending, one `console_close` line is written, and the connection is let go."""
    var w = World("sl-console")
    var mac = w.rig.api.console.dial.expect_connection()
    var id = w.open("operator", String(MAC))
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    var shared = _Shared(w.rig.take_api())
    var server = DuplexConn(1 << 16)
    var client = Client(server.peer())
    var ahead = _text("RFB 003.008\n")
    ahead.extend(_close_frame())
    var graceful = Graceful()
    var lane = _Lane(1)
    var refused = lane.submit(_work(server^, answer.upgrade.value(), ahead^, True, graceful, shared))
    assert_false(Bool(refused))
    assert_true(_let_go(graceful), "the stream ended and its connection was let go")
    var got = List[UInt8]()
    _ = mac.try_read(got, 4096)
    assert_equal(String(unsafe_from_utf8=Span(got)), "RFB 003.008\n")
    assert_equal(shared.upgrades_pending(), 0)
    assert_equal(len(_lines(w.rig.fake, "console_close")), 1)
    var frames = client.frames()
    assert_equal(Int(frames[len(frames) - 1].opcode), 8)


def test_a_terminal_stream_is_run_by_the_lane_to_its_end() raises:
    """Proves: a terminal that is handed a close frame ahead tells the client it closed and sends a close frame, and the connection is let go."""
    var w = World("sl-terminal")
    var world = attach_ssh(w.rig, "sl-terminal-ssh")
    var bob = sign_in(w.rig, "bob", "correct horse battery")
    var answer = route(w.rig.api, with_cookie(opening(String(TERMINAL_PATH), "", "host=node-08"), bob))
    assert_equal(answer.status, 101)
    var shared = _Shared(w.rig.take_api())
    var server = DuplexConn(1 << 16)
    var client = Client(server.peer())
    var graceful = Graceful()
    var lane = _Lane(1)
    var refused = lane.submit(_work(server^, answer.upgrade.value(), _close_frame(), True, graceful, shared))
    assert_false(Bool(refused))
    assert_true(_let_go(graceful), "the terminal ended and its connection was let go")
    var frames = client.frames()
    assert_true(len(frames) >= 2)
    assert_equal(String(unsafe_from_utf8=Span(frames[0].payload)), '{"type":"closed","cause":"bad_request"}')
    assert_equal(Int(frames[len(frames) - 1].opcode), 8)
    assert_equal(shared.upgrades_pending(), 0)
    _ = world^


# ---- a full lane ------------------------------------------------------------------------------------------------------------


def test_a_full_lane_hands_the_work_back_and_the_queued_work_runs_when_a_thread_is_free() raises:
    """Proves: with one thread busy on a console stream and its queue filled, the next work is handed back (and ends its upgrade and lets its connection go when refused);
    the lane keeps its one thread; when the stop asks the console's streams to end, the running stream ends and the queued work runs, and every connection is let go."""
    var w = World("sl-full")
    var mac = w.rig.api.console.dial.expect_connection()
    var id = w.open("operator", String(MAC))
    var answer = route(w.rig.api, stream_of(id, bearer_offer(String(TOKEN))))
    assert_equal(answer.status, 101)
    var shared = _Shared(w.rig.take_api())
    var graceful = Graceful()
    var lane = _Lane(1)
    assert_equal(lane.thread_count(), 1)
    # The client of the running stream is kept for the whole test: a client that is gone would end the stream at once and free the thread.
    var busy = DuplexConn(1 << 16)
    var busy_client = busy.peer()
    var running = lane.submit(_work(busy^, answer.upgrade.value(), List[UInt8](), True, graceful, shared))
    assert_false(Bool(running))
    var started = False
    for _ in range(_TRIES):
        if shared.upgrades_pending() == 0:
            started = True
            break
        sleep(_TRY_SECS)
    assert_true(started, "the thread took the stream's upgrade")
    assert_equal(graceful.count(), 1, "the running stream holds its connection")
    # Works whose tickets name nothing fill the queue behind the running stream; the lane takes them until its queue is full, and hands the
    # next back. How many it queues is the queue's capacity (komira's `FixedLane`), not this test's: a bound of looks keeps the loop finite.
    var queued = 0
    var handed_back = False
    for i in range(_QUEUE_LOOKS):
        var offered = lane.submit(_work(DuplexConn(16), Upgrade(Upgrade.CONSOLE, UInt64(90 + i)), List[UInt8](), True, graceful, shared))
        if offered:
            handed_back = True
            var back = offered.take()
            var before = graceful.count()
            back.refuse()
            assert_equal(graceful.count(), before - 1, "a work handed back lets its connection go when refused")
            break
        queued += 1
    assert_true(handed_back, "the lane handed a work back once its queue was full")
    assert_true(queued >= 1, "the lane queued a work behind the running stream")
    assert_equal(lane.thread_count(), 1)
    var drained = False
    for _ in range(_TRIES):
        if shared.console_drain():
            drained = True
            break
        sleep(_TRY_SECS)
    assert_true(drained, "the console's streams ended")
    assert_true(_let_go(graceful), "both connections were let go")
    assert_equal(lane.thread_count(), 1)
    assert_equal(len(_lines(w.rig.fake, "console_close")), 1)
    _ = mac^
    _ = busy_client^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
