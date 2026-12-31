# =============================================================================
# pool.mojo -- the pool of writing sessions.
# =============================================================================
#
# The port of `Pool`, `Taken` and `Lease` of crates/hostkeeper-coordinator/src/store/postgres/pool.rs
# (`--database-pool`): the writers of a store and which of them are free, so a write runs on a free session and waits
# only while every session is busy. A write takes the writer that has been free longest, so the writers take turns and a
# session that the server ended is found by the next writes, not left unused. The last writer is kept for heartbeats'
# decisions: a decision holds it to its end (`lease_deciding`), and a write that is not the decision's takes one of the
# others, so it never waits for the writer a decision holds. The size is fixed when the pool is made: no pool grows.
#
# Differences from the Rust code:
# - No thread per session. A job runs inline on the thread that calls the pool, while that call holds the writer: no
#   other call touches the writer until the job ends, as no other job ran on a Rust writer's thread meanwhile. A Rust
#   closure is a `WriterJob`, a struct that holds its answer in its fields; `call` answers whether the job ran (false once
#   the pool is stopped, as `None` when a writer's thread is gone).
# - `Lease` is a writer held by its caller: `Lease`'s `run` runs a job on it, as often as the caller likes, until the lease is
#   dropped. Rust hands the lease one job that runs on the writer's thread while the caller talks to it by channels;
#   inline, a caller that wants a transaction open across calls holds the lease and keeps the `Tx` (`writer.mojo`).
# - `post_each(Writer::revive)`, the only job Rust posts to every writer, is `post_revive`. A writer held by a call or a
#   lease runs the revival when it is given back, as a Rust writer runs the jobs queued behind the one it is busy with.
#   `call_each` runs one job on each writer in turn, waiting for each to be free (a job is a struct, so it carries what it
#   collects).
# - A wait for a writer is komira's `Condvar`, a signal, so a waiter looks again at the end of each slice of 20 ms: no
#   result depends on the time.
# - The pool is a handle: a copy is another handle to the same pool, as an `Arc<Pool>`.
# =============================================================================

from std.memory import ArcPointer

from clock import MonotonicClock
from sync import Condvar, SpinMutex

from hostkeeper_coordinator_store.writer import Writer

# The longest a waiter sleeps before it looks at the pool again.
comptime _SLICE_NS: UInt64 = 20_000_000


trait WriterJob:
    """A job that runs on a writer while its caller holds it. It keeps its answer, and what failed, in its fields."""

    def run(mut self, mut writer: Writer):
        ...


struct _PoolCell(Movable):
    """The writers and which of them are free, with the lock that guards the lists."""

    var mutex: SpinMutex
    var signal: Condvar
    var writers: List[Writer]
    var free: List[Int]
    """The writers that are free, the one free longest first."""
    var deciding_index: Int
    """The decisions' writer: the last, or -1 when the pool has none."""
    var deciding_free: Bool
    var pending_revive: List[Bool]
    """The writers that are busy and run the revival when they are given back."""
    var stopped: Bool
    var waited: Int

    def __init__(out self, var writers: List[Writer]):
        var count = len(writers)
        self.mutex = SpinMutex()
        self.signal = Condvar()
        self.writers = writers^
        self.free = List[Int]()
        self.pending_revive = List[Bool]()
        for index in range(count):
            self.pending_revive.append(False)
            if index + 1 < count:
                self.free.append(index)
        self.deciding_index = count - 1
        self.deciding_free = count > 0
        self.stopped = False
        self.waited = 0


def _wait(cell: ArcPointer[_PoolCell]):
    """Waits for a writer to be given back, a slice at most."""
    var clock = MonotonicClock()
    _ = cell[].signal.wait_until(clock, clock.now_ns() + _SLICE_NS)


def _try_take_index(cell: ArcPointer[_PoolCell], index: Int) -> Bool:
    """Takes the writer `index` when it is free. The lock is held by the caller."""
    if index == cell[].deciding_index:
        if cell[].deciding_free:
            cell[].deciding_free = False
            return True
        return False
    for position in range(len(cell[].free)):
        if cell[].free[position] == index:
            _ = cell[].free.pop(position)
            return True
    return False


def _give_back(cell: ArcPointer[_PoolCell], index: Int):
    """Gives the writer `index` back, after it runs the revival asked for while it was busy."""
    while True:
        cell[].mutex.lock()
        if cell[].pending_revive[index]:
            cell[].pending_revive[index] = False
            var stopped = cell[].stopped
            cell[].mutex.unlock()
            if not stopped:
                cell[].writers[index].revive()
            continue
        if index == cell[].deciding_index:
            cell[].deciding_free = True
        else:
            cell[].free.append(index)
        cell[].mutex.unlock()
        break
    cell[].signal.notify()


struct Lease(Movable):
    """A writer taken from the pool for an edit, given back when the lease is dropped: its caller runs jobs on it while
    it holds the lease."""

    var _cell: ArcPointer[_PoolCell]
    var _index: Int
    var _deciding: Bool

    def __init__(out self, var cell: ArcPointer[_PoolCell], index: Int, deciding: Bool):
        self._cell = cell^
        self._index = index
        self._deciding = deciding

    def deciding(self) -> Bool:
        """Whether it is the decisions' writer."""
        return self._deciding

    def run[J: WriterJob](self, mut job: J):
        """Runs `job` on the leased writer."""
        job.run(self._cell[].writers[self._index])

    def __deinit__(deinit self):
        _give_back(self._cell, self._index)


struct Pool(Copyable, Movable):
    """The writers and which of them are free. The last writer is kept for heartbeats' decisions."""

    var _cell: ArcPointer[_PoolCell]

    def __init__(out self, var writers: List[Writer]):
        """A pool of `writers`, the last kept for heartbeats' decisions (Rust `Pool::spawn`)."""
        self._cell = ArcPointer[_PoolCell](_PoolCell(writers^))

    def size(self) -> Int:
        """How many writers the pool has."""
        return len(self._cell[].writers)

    def _take(self) -> Int:
        """The writer that has been free longest, taken, waiting while none is; -1 when the pool is stopped."""
        var counted = False
        while True:
            self._cell[].mutex.lock()
            if self._cell[].stopped:
                self._cell[].mutex.unlock()
                return -1
            if len(self._cell[].free) > 0:
                var index = self._cell[].free.pop(0)
                self._cell[].mutex.unlock()
                return index
            if not counted:
                self._cell[].waited += 1
                counted = True
            self._cell[].mutex.unlock()
            _wait(self._cell)

    def _wait_take(self, index: Int, ignore_stop: Bool) -> Bool:
        """Takes the writer `index`, waiting while it is busy; false when the pool is stopped (unless `ignore_stop`)."""
        while True:
            self._cell[].mutex.lock()
            if self._cell[].stopped and not ignore_stop:
                self._cell[].mutex.unlock()
                return False
            var taken = _try_take_index(self._cell, index)
            self._cell[].mutex.unlock()
            if taken:
                return True
            _wait(self._cell)

    def call[J: WriterJob](self, mut job: J) -> Bool:
        """Runs `job` on the writer that has been free longest, waiting while none is, and answers whether it ran: false
        when the pool is stopped."""
        var index = self._take()
        if index < 0:
            return False
        job.run(self._cell[].writers[index])
        _give_back(self._cell, index)
        return True

    def lease(self) -> Optional[Lease]:
        """Takes the writer that has been free longest for an edit, waiting while none is: none when the pool is
        stopped. The writer is the lease's until it is dropped."""
        var index = self._take()
        if index < 0:
            return Optional[Lease]()
        return Optional[Lease](Lease(self._cell.copy(), index, False))

    def lease_deciding(self) -> Optional[Lease]:
        """`lease` of the decisions' writer, waiting while another decision holds it."""
        var counted = False
        while True:
            self._cell[].mutex.lock()
            if self._cell[].stopped:
                self._cell[].mutex.unlock()
                return Optional[Lease]()
            if self._cell[].deciding_free:
                self._cell[].deciding_free = False
                var index = self._cell[].deciding_index
                self._cell[].mutex.unlock()
                return Optional[Lease](Lease(self._cell.copy(), index, True))
            if not counted:
                self._cell[].waited += 1
                counted = True
            self._cell[].mutex.unlock()
            _wait(self._cell)

    def post_revive(self) -> Bool:
        """Has every writer run its revival (`post_each(Writer::revive)`): at once on a writer that is free, and when it
        is given back on one that is busy. False when the pool is stopped."""
        self._cell[].mutex.lock()
        var stopped = self._cell[].stopped
        self._cell[].mutex.unlock()
        if stopped:
            return False
        for index in range(len(self._cell[].writers)):
            self._cell[].mutex.lock()
            var taken = _try_take_index(self._cell, index)
            if not taken:
                self._cell[].pending_revive[index] = True
            self._cell[].mutex.unlock()
            if taken:
                self._cell[].writers[index].revive()
                _give_back(self._cell, index)
        return True

    def call_each[J: WriterJob](self, mut job: J) -> Bool:
        """Runs `job` on every writer in turn, each once it is free, and answers whether it ran on all of them: false
        when the pool is stopped."""
        for index in range(len(self._cell[].writers)):
            if not self._wait_take(index, False):
                return False
            job.run(self._cell[].writers[index])
            _give_back(self._cell, index)
        return True

    def waited(self) -> Int:
        """How many calls have waited for a free writer: what a test sees a call wait by."""
        self._cell[].mutex.lock()
        var waited = self._cell[].waited
        self._cell[].mutex.unlock()
        return waited

    def stop(self):
        """Stops the pool once the jobs under way have run: every writer's session is dropped (its lock let go first,
        `Writer.close`), and no call runs a job again. A writer a lease holds is waited for, so a thread that holds a
        lease does not stop the pool."""
        self._cell[].mutex.lock()
        var already = self._cell[].stopped
        self._cell[].stopped = True
        self._cell[].mutex.unlock()
        self._cell[].signal.notify()
        if already:
            return
        for index in range(len(self._cell[].writers)):
            _ = self._wait_take(index, True)
            self._cell[].writers[index].close()
