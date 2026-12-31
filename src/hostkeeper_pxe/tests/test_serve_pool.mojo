# =============================================================================
# test_serve_pool.mojo -- the stop of a run and the fixed lane of worker threads its jobs run on.
# =============================================================================
#
# Mojo-only: Rust spawns a task for each job, so the Rust crate has no pool. The tests wait on log lines and on the stop's
# descriptor, never on a time that is asserted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_setup import wait_readable

from hostkeeper_pxe.serve_log import Lines
from hostkeeper_pxe.serve_pool import Lane, Pool, Stop, Work


struct Mark(Work):
    """A job that logs its text."""

    var lines: Lines
    var text: String

    def __init__(out self, lines: Lines, text: String):
        self.lines = lines.copy()
        self.text = text.copy()

    def run(mut self, stop: Stop):
        self.lines.push(self.text)


struct Hold(Work):
    """A job that holds its worker until the stop."""

    var lines: Lines

    def __init__(out self, lines: Lines):
        self.lines = lines.copy()

    def run(mut self, stop: Stop):
        self.lines.push("held")
        while not stop.requested():
            try:
                _ = wait_readable(stop.fd(), -1, -1)
            except:
                pass


def test_a_stop_is_one_for_every_copy_and_is_readable_once_requested() raises:
    """Proves that a stop is requested for every copy of its handle, that a second request changes nothing, and that its
    descriptor is readable once it is requested and not before. Catches a stop a worker cannot see, and a wait that is not
    ended by it."""
    var stop = Stop()
    var copy = stop.copy()
    assert_true(stop.fd() >= 0, String("fd ", stop.fd()))
    assert_equal(stop.fd(), copy.fd())
    assert_false(copy.requested())
    assert_false(wait_readable(stop.fd(), -1, 0), "not readable before the request")
    stop.request()
    stop.request()
    assert_true(wait_readable(copy.fd(), -1, 1000), "readable after the request")
    assert_true(copy.requested(), "the descriptor lives until it was waited on")
    assert_true(stop.requested())


def test_a_job_runs_on_an_idle_worker_and_the_lane_ends_at_the_stop() raises:
    """Proves that a job given to the pool runs on a worker of its lane, and that after the stop the lane ends with every
    worker joined. Catches a job that is accepted and never run, and a lane whose thread outlives the run."""
    var stop = Stop()
    var pool = Pool[Mark]()
    var lane = Lane[Mark](pool, stop)
    var lines = Lines()
    assert_true(pool.submit(Mark(lines, "one")))
    assert_true(pool.submit(Mark(lines, "two")))
    assert_true(lines.wait_for("one") >= 0)
    assert_true(lines.wait_for("two") >= 0)
    stop.request()
    lane.finish(pool)
    assert_equal(lines.count(), 2)


def test_a_job_that_finds_every_worker_busy_is_refused() raises:
    """Proves that with all sixteen workers holding a job the next job is refused, so its datagram is dropped and its
    connection closed. Catches a pool that grows with its load,
    or one that queues a job without bound."""
    var stop = Stop()
    var pool = Pool[Hold]()
    var lane = Lane[Hold](pool, stop)
    var lines = Lines()
    for _ in range(Pool[Hold].WORKERS):
        assert_true(pool.submit(Hold(lines)))
    assert_false(pool.submit(Hold(lines)))
    stop.request()
    lane.finish(pool)
    assert_true(lines.count() <= Pool[Hold].WORKERS)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
