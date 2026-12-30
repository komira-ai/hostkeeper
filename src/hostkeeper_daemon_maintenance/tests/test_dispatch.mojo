# =============================================================================
# test_dispatch.mojo -- the two dispatchers of the maintenance look: `ThreadDispatch`, which runs a job on a detached thread
# named `hk-maint-look`, and the tests' `ManualDispatch`, which keeps each job on a parked thread until the test releases it.
# =============================================================================
#
# New in the Mojo port (the Rust `ThreadDispatch` of crates/hostkeeper-link is tested by that crate): the dispatchers are
# types here, and the abandon of a job a thread could not start is a call the dispatcher makes on the copy it kept. Nothing
# sleeps: a test waits for a thread by polling `yield_now` until a flag the job set.
#
#  * a_thread_dispatch_runs_the_job_once -- the job runs, once, on its thread. Catches a job that never runs or runs twice.
#  * a_thread_that_cannot_start_abandons_the_job -- a name over 15 bytes cannot start a thread: the job is abandoned once and
#    never run. Catches a job dropped without the look being told, which would leave the look marked as running for good.
#  * a_thread_dispatch_survives_a_job_that_raises -- a job that raises ends its thread and nothing else: the job ran, and was
#    not abandoned. Catches an error that escapes the thread, or a raised job that is abandoned as well.
#  * a_manual_dispatch_runs_and_drops_jobs_in_order -- jobs are released oldest first, `run_next` runs one and waits until it
#    ended, `drop_next` abandons one without running it, both say False when none is pending, and `pending` counts the
#    jobs not yet released. Catches a queue that runs the newest first, a drop that runs the job, and a release that does not
#    wait for the job's end.
#  * a_manual_dispatch_that_cannot_start_a_thread_abandons_the_job -- the same name rule for the manual dispatcher: the job is
#    abandoned at `start` and nothing is queued. Catches a job queued that has no thread.
#  * a_manual_dispatch_keeps_the_text_a_job_raised -- a released job that raises ends, `run_next` still says True, and the text
#    is in `errors`. Catches a raised job that hangs `run_next` for good or whose reason is lost.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.dispatch import LOOK_THREAD, ThreadDispatch
from hostkeeper_daemon_maintenance.testing_collectors import FailingJob, ManualDispatch, Probe, ProbeJob

comptime _TOO_LONG: String = "0123456789abcdef"
"""A thread name of 16 bytes, one over what a thread may carry."""


def test_a_thread_dispatch_runs_the_job_once() raises:
    var probe = Probe()
    ThreadDispatch().start(ProbeJob(probe))
    probe.wait_ran(1)
    assert_equal(probe.ran(), 1)
    assert_equal(probe.abandoned(), 0)
    assert_equal(LOOK_THREAD, "hk-maint-look")
    assert_equal(ThreadDispatch().name, LOOK_THREAD)


def test_a_thread_that_cannot_start_abandons_the_job() raises:
    var probe = Probe()
    ThreadDispatch.named(_TOO_LONG).start(ProbeJob(probe))
    assert_equal(probe.abandoned(), 1)
    assert_equal(probe.ran(), 0)


def test_a_thread_dispatch_survives_a_job_that_raises() raises:
    var probe = Probe()
    ThreadDispatch().start(FailingJob(probe))
    probe.wait_ran(1)
    assert_equal(probe.ran(), 1)
    assert_equal(probe.abandoned(), 0)


def test_a_manual_dispatch_runs_and_drops_jobs_in_order() raises:
    var dispatch = ManualDispatch()
    var first = Probe()
    var second = Probe()
    var third = Probe()
    dispatch.start(ProbeJob(first))
    dispatch.start(ProbeJob(second))
    dispatch.start(ProbeJob(third))
    assert_equal(dispatch.pending(), 3)
    assert_true(dispatch.run_next())
    assert_equal(first.ran(), 1)
    assert_equal(second.ran(), 0)
    assert_equal(third.ran(), 0)
    assert_equal(dispatch.pending(), 2)
    assert_true(dispatch.drop_next())
    assert_equal(second.abandoned(), 1)
    assert_equal(second.ran(), 0)
    assert_equal(third.abandoned(), 0)
    assert_equal(dispatch.pending(), 1)
    assert_true(dispatch.run_next())
    assert_equal(third.ran(), 1)
    assert_equal(first.abandoned(), 0)
    assert_equal(dispatch.pending(), 0)
    assert_false(dispatch.run_next())
    assert_false(dispatch.drop_next())
    assert_equal(len(dispatch.errors()), 0)


def test_a_manual_dispatch_that_cannot_start_a_thread_abandons_the_job() raises:
    var dispatch = ManualDispatch.named(_TOO_LONG)
    var probe = Probe()
    dispatch.start(ProbeJob(probe))
    assert_equal(probe.abandoned(), 1)
    assert_equal(probe.ran(), 0)
    assert_equal(dispatch.pending(), 0)
    assert_false(dispatch.run_next())


def test_a_manual_dispatch_keeps_the_text_a_job_raised() raises:
    var dispatch = ManualDispatch()
    var probe = Probe()
    dispatch.start(FailingJob(probe))
    assert_true(dispatch.run_next())
    assert_equal(probe.ran(), 1)
    var errors = dispatch.errors()
    assert_equal(len(errors), 1)
    assert_equal(errors[0], "the job failed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
