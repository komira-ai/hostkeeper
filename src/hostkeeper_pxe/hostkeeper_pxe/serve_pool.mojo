# =============================================================================
# serve_pool.mojo -- the stop of a run, and the fixed lane of worker threads its jobs run on.
# =============================================================================
#
# Where Rust spawns a task for each datagram, each transfer and each connection, `serve` here runs them on a lane of
# `Pool.WORKERS` threads made at the start and never grown (docs/design/mojo-hostkeeper.md, section 3.2: fixed lanes sized at
# the start). A job is given to an idle worker; with every worker busy a job is refused (`Pool.submit` is False) and the caller
# drops it: a datagram is lost as on a full socket queue (its client sends it again), a connection is closed. The work of a job
# is bounded by construction: a DHCP answer by the coordinator's call timeouts, a TFTP transfer by `MAX_RETRANSMITS` timeouts,
# an HTTP request by `REQUEST_MS` and each write by its stall bound (a connection serves one request after another).
#
# `Stop` is the run's stop: a flag, and a pipe whose read end is readable once it is set, so every wait of the run (`poll` on a
# socket and this descriptor) ends at the stop.
# =============================================================================

from atomic_alias import AtomicI64
from clock import MonotonicClock
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.pipe import Pipe, make_pipe
from std.memory import ArcPointer
from sync import Condvar, SpinMutex

from async_rt.runtime.named_thread import NamedThread, ThreadBody


struct _StopCell(Movable):
    var flag: AtomicI64
    var pipe: Pipe

    def __init__(out self, var pipe: Pipe):
        self.flag = AtomicI64(Int64(0))
        self.pipe = pipe^


struct Stop(Copyable, Movable):
    """The stop of a run: every copy of the handle is the one stop."""

    var _cell: ArcPointer[_StopCell]

    def __init__(out self) raises:
        """A stop that is not requested. Raises when the pipe cannot be made."""
        self._cell = ArcPointer[_StopCell](_StopCell(make_pipe()))

    def request(self):
        """Requests the stop, for every copy of the handle; a second request changes nothing."""
        if self._cell[].flag.fetch_add(Int64(1)) != Int64(0):
            return
        var one = List[UInt8]()
        one.append(1)
        try:
            _ = write_all_fd(self._cell[].pipe.write_end.raw(), Span(one), String("the run's stop"))
        except:
            pass

    def requested(self) -> Bool:
        """Whether the stop is requested."""
        return self._cell[].flag.load() != Int64(0)

    def fd(self) -> Int32:
        """The descriptor that is readable once the stop is requested."""
        return self._cell[].pipe.read_end.raw()


trait Work(Movable, Deinitable):
    """A job of the lane: `run` is called once, on a worker thread."""

    def run(mut self, stop: Stop):
        ...


struct _Slot[W: Work](Movable):
    var lock: SpinMutex
    var wake: Condvar
    var job: Optional[Self.W]
    var busy: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.wake = Condvar()
        self.job = None
        self.busy = False


struct _Worker[W: Work](ThreadBody):
    var slot: ArcPointer[_Slot[Self.W]]
    var stop: Stop

    def __init__(out self, slot: ArcPointer[_Slot[Self.W]], stop: Stop):
        self.slot = slot.copy()
        self.stop = stop.copy()

    def run(mut self) raises:
        var clock = MonotonicClock()
        while True:
            # A bounded wait, so that a worker that missed its wake-up (the stop requested between its checks) still ends.
            _ = self.slot[].wake.wait_until(clock, clock.now_ns() + 200_000_000)
            self.slot[].lock.lock()
            var taken = Optional[Self.W]()
            if self.slot[].job:
                taken = Optional[Self.W](self.slot[].job.take())
            self.slot[].lock.unlock()
            if taken:
                var work = taken.take()
                work.run(self.stop)
                self.slot[].lock.lock()
                self.slot[].busy = False
                self.slot[].lock.unlock()
            if self.stop.requested():
                return


struct Pool[W: Work](Copyable, Movable):
    """The slots of the worker lane, shared by every copy of the handle: a job is given to the slot of an idle worker."""

    comptime WORKERS: Int = 16
    """The threads of the lane."""

    var _slots: List[ArcPointer[_Slot[Self.W]]]

    def __init__(out self):
        """The slots of a lane, with no thread yet."""
        self._slots = List[ArcPointer[_Slot[Self.W]]]()
        for _ in range(Self.WORKERS):
            self._slots.append(ArcPointer[_Slot[Self.W]](_Slot[Self.W]()))

    def submit(self, var job: Self.W) -> Bool:
        """Gives `job` to an idle worker; False, the job dropped, when every worker is busy."""
        for i in range(len(self._slots)):
            self._slots[i][].lock.lock()
            if not self._slots[i][].busy:
                self._slots[i][].busy = True
                self._slots[i][].job = Optional[Self.W](job^)
                self._slots[i][].lock.unlock()
                self._slots[i][].wake.notify()
                return True
            self._slots[i][].lock.unlock()
        return False

    def wake_all(self):
        """Wakes every worker, so each sees a stop that was requested."""
        for i in range(len(self._slots)):
            self._slots[i][].wake.notify()


struct Lane[W: Work](Movable):
    """The worker threads of a run, made at the start and joined at its end."""

    var _threads: List[NamedThread[_Worker[Self.W]]]

    def __init__(out self, pool: Pool[Self.W], stop: Stop) raises:
        """One thread for each slot of `pool`, running. Raises when a thread cannot be started."""
        self._threads = List[NamedThread[_Worker[Self.W]]]()
        for i in range(len(pool._slots)):
            self._threads.append(
                NamedThread[_Worker[Self.W]](String("pxe-work-", i), _Worker[Self.W](pool._slots[i], stop))
            )

    def finish(mut self, pool: Pool[Self.W]):
        """Wakes every worker, after the stop was requested, and waits for each to end."""
        pool.wake_all()
        for i in range(len(self._threads)):
            try:
                _ = self._threads[i].join()
            except:
                pass
