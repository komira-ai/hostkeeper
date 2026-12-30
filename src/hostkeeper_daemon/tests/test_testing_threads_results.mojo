# =============================================================================
# test_testing_threads_results.mojo -- the results of the threads a test runs: what an abort returned (as a value, as text) and a
# thread that cannot be started.
# =============================================================================
#
# The port of the `Debug` of `Result<Aborted, Refused>` the Rust tests print (`{:?}` of the join of `thread::spawn(|| daemon.abort
# (&service))`) and of the `expect("spawn")` of `testing::spawn`, which a Rust test sees as a panic of the test when the operating
# system refuses a thread.
#
# Deviations from the Rust: a thread that cannot start does not panic the test: its slot is failed with `could not start: {error}`,
# so the `Spawned` the test waits on is over at once with that text (`start_detached`). The refusal of the thread is made by a name
# of more than 15 bytes, which the thread library refuses.
#
# Not ported: none.
# =============================================================================

from async_rt.runtime.named_thread import ThreadBody
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Refused
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_signal import Slot, Spawned
from hostkeeper_daemon.testing_threads import AbortResult, spawn_abort, start_detached
from hostkeeper_daemon.verbs_abort import Aborted


struct _Quiet(ThreadBody, Movable):
    """A thread body that says it ran."""

    var slot: Slot[String]

    def __init__(out self, slot: Slot[String]):
        self.slot = slot.copy()

    def run(mut self) raises:
        self.slot.set("ran")


def _nothing_running() -> Refused:
    return Refused(Refusal.NOTHING_RUNNING, "no step of web is running")


# Proves a thread that starts runs its body and gives its result: a detached thread under a name within the limit sets its slot, and
# the `Spawned` over that slot gives the value. Catches a thread that is not started, or whose result is lost.
def test_a_thread_that_starts_runs_its_body_and_gives_its_result() raises:
    var slot = Slot[String]()
    start_detached(String("hk-test-quiet"), _Quiet(slot), slot)
    var spawned = Spawned[String](slot, "the job")
    assert_equal(spawned.result(), "ran")


# Proves a thread that cannot be started fails its slot instead of stopping the test: the name is past the 15 bytes a thread may
# have, and the `Spawned` is over as `the job raised could not start: ...`, its result raising the same text without the name.
# Catches a thread that cannot start taken for one that is still running, which a test would wait on for good.
def test_a_thread_that_cannot_be_started_fails_its_slot() raises:
    var slot = Slot[String]()
    start_detached(String("hk-test-a-name-that-is-too-long"), _Quiet(slot), slot)
    var spawned = Spawned[String](slot, "the job")
    var over = spawned.is_over()
    assert_true(Bool(over), "the job is over at once")
    assert_true(over.value().startswith("the job raised could not start: "), over.value())
    var raised = String()
    try:
        _ = spawned.result()
    except e:
        raised = String(e)
    assert_true(raised.startswith("could not start: "), raised)


# Proves what an abort returned is read as a value and as text: an abort that was made gives its record and its unit back and
# prints as `Ok(Aborted { unit: Some(<unit>), .. })` or, with no step running, `unit: None`; one that was refused raises its
# refusal and prints as `Err(<the refusal>)`; and an abort of a service that runs nothing is that refusal, run through a thread of
# its own. Catches an abort result that hides its unit, prints the wrong variant or does not raise what was refused.
def test_an_abort_result_is_its_abort_or_its_refusal() raises:
    var farm = StdHost.new("threads-abort-result")
    farm.add("web", "2.0.0")
    var daemon = farm.daemon()
    assert_equal(daemon.order(farm.update("web", "2.0.0", 1)), succeeded())
    var record = farm.record("web")

    var made = AbortResult(
        Optional[Aborted](Aborted(Optional[String]("updater-web-prepare-1"), record.copy())), Optional[Refused]()
    )
    assert_equal(made.aborted().unit, Optional[String]("updater-web-prepare-1"))
    assert_equal(String(made), "Ok(Aborted { unit: Some(updater-web-prepare-1), .. })")
    var idle = AbortResult(Optional[Aborted](Aborted(Optional[String](), record.copy())), Optional[Refused]())
    assert_equal(String(idle), "Ok(Aborted { unit: None, .. })")

    var refused = _nothing_running()
    var failed = AbortResult(Optional[Aborted](), Optional[Refused](refused.copy()))
    var caught = Optional[Refused]()
    try:
        _ = failed.aborted()
    except e:
        caught = Optional[Refused](e^)
    assert_true(Bool(caught), "the refusal is raised")
    assert_true(caught.value() == refused, String(caught.value()))
    assert_equal(String(failed), "Err(" + String(refused) + ")")

    var run = spawn_abort(daemon, name("web")).result()
    assert_equal(String(run), "Err(" + String(refused) + ")")
    _ = farm.state  # the host's directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
