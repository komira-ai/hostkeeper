# =============================================================================
# test_writers.mojo -- the writers' lock, which the one that holds it may take again.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/writers_tests.rs
# (`the_holder_takes_the_lock_again_and_frees_it_at_the_last_drop`, `another_thread_waits_until_the_holder_lets_go`).
#
# Differences from the Rust: the holder is named by the caller (`who`), where the Rust reads the thread's id, so the first
# test shows "another thread" with another `who` on the same thread, and the second runs a real second thread (`fork_join`)
# that names itself. `unlock` stands for the drop of a guard. As in the Rust test, the waiting thread is known to wait by the
# lock's own count of waiters (a progress event), polled with a bound; no assertion reads a time.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import sleep

from fork_join import ForkJoinBody, fork_join
from sync import SpinMutex

from hostkeeper_coordinator_store.writers import Writers

comptime _ME: UInt64 = 1
comptime _OTHER: UInt64 = 2
comptime _TRIES = 5000
comptime _NAP = 0.001


# Proves: the holder takes the lock again at once, and it is free only when every take of it is let go; a try is refused until
# then, the holder's own included, and another holder's try is refused while it is held; letting go what is not held is told.
# Catches: a lock that deadlocks its own holder (a decision that holds the stores' writers' locks, then makes a store's change
# on the same thread), or frees it at the inner unlock.
def test_the_holder_takes_the_lock_again_and_frees_it_at_the_last_unlock() raises:
    var writers = Writers()
    writers.lock(_ME)
    writers.lock(_ME)
    assert_false(writers.try_lock(_ME))  # the holder's own try is refused
    writers.lock(_ME)
    assert_false(writers.try_lock(_OTHER))  # held: another's try is refused
    assert_true(writers.unlock(_ME))
    assert_true(writers.unlock(_ME))
    assert_false(writers.try_lock(_OTHER))  # still held by the outer take
    assert_false(writers.unlock(_OTHER))  # it holds nothing to let go
    assert_true(writers.unlock(_ME))
    assert_true(writers.try_lock(_OTHER))  # free after the last unlock
    assert_false(writers.try_lock(_OTHER))
    assert_true(writers.unlock(_OTHER))
    assert_false(writers.unlock(_OTHER))
    assert_equal(writers.waiting(), 0)


struct _Progress(Movable):
    """What the waiting thread and the holder tell one another."""

    var mutex: SpinMutex
    var took: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.took = 0

    def mark(mut self):
        self.mutex.lock()
        self.took += 1
        self.mutex.unlock()

    def count(mut self) -> Int:
        self.mutex.lock()
        var n = self.took
        self.mutex.unlock()
        return n


struct _Two(ForkJoinBody):
    """Thread 0 asks for the lock another holds; thread 1 lets go of it once thread 0 waits."""

    var writers: Writers
    var progress: ArcPointer[_Progress]

    def __init__(out self, var writers: Writers, var progress: ArcPointer[_Progress]):
        self.writers = writers^
        self.progress = progress^

    def run(self, tid: Int) raises:
        if tid == 0:
            self.writers.lock(_OTHER)
            self.progress[].mark()
            if not self.writers.unlock(_OTHER):
                raise Error("the waiter did not hold the lock it took")
        else:
            var waits = False
            for _ in range(_TRIES):
                if self.writers.waiting() > 0:
                    waits = True
                    break
                sleep(_NAP)
            if not waits:
                raise Error("the other thread never waited")
            if self.progress[].count() != 0:
                raise Error("it took the lock while it was held")
            if not self.writers.unlock(_ME):
                raise Error("the holder did not hold the lock")


# Proves: a thread that asks while another holds the lock waits (it is counted as waiting, and has not taken it), and takes it
# once the holder lets go; nothing waits at the end.
# Catches: a lock that lets two threads in at once, or never wakes the waiter.
def test_another_thread_waits_until_the_holder_lets_go() raises:
    var writers = Writers()
    var progress = ArcPointer[_Progress](_Progress())
    writers.lock(_ME)
    var body = _Two(writers.copy(), progress.copy())
    fork_join(body, 2)
    assert_equal(progress[].count(), 1)
    assert_equal(writers.waiting(), 0)
    assert_true(writers.try_lock(_ME))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
