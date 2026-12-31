# =============================================================================
# order_job.mojo -- the job the loop hands to a worker, as data.
# =============================================================================
#
# The port of the closures of `Heartbeater::dispatch` and `Heartbeater::abort`
# (crates/hostkeeper-link/src/heartbeater.rs) and of the `Job` and `ThreadDispatch`
# of ports.rs. Rust gives the `Dispatch` port a boxed closure that runs the order
# on the executor and sends the verdict down a channel (an update), or logs it (an
# abort). Mojo has no closure a worker can own, so the job is `OrderJob`, plain
# data, and `run_job` is what both a thread dispatch (step H20) and a test's
# manual dispatch call to run it.
#
# The channel is `ResultSlot`: a handle (its copies are one slot) the worker puts
# the verdict in and the loop reads without waiting (`take`). A job that is dropped
# without running is an order that ended with no verdict: Rust learns it from the
# channel's `Disconnected`, which Mojo has no drop to send, so the dispatcher calls
# `OrderJob.abandon()` for a job it cannot run, and `take` then answers `ABANDONED`.
# The production thread dispatch is not part of this step.
# =============================================================================

from hostkeeper_config import Version
from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_link.order import Order, OrderResult, answered
from hostkeeper_link.ports import Log, OrderSink


struct SlotRead(Copyable, Movable):
    """What `ResultSlot.take` found."""

    comptime EMPTY: Int = 0
    """The worker has not ended (or the verdict was taken already)."""
    comptime DONE: Int = 1
    """The worker put its verdict in."""
    comptime ABANDONED: Int = 2
    """The job was dropped without running, or the worker died: the order ended with no verdict."""

    var kind: Int
    var result: Optional[OrderResult]
    """The verdict, for `DONE`."""

    def __init__(out self, kind: Int, var result: Optional[OrderResult] = None):
        self.kind = kind
        self.result = result^


struct _Slot(Movable):
    var lock: SpinMutex
    var state: Int
    """0 pending, 1 done, 2 abandoned, 3 taken."""
    var result: Optional[OrderResult]

    def __init__(out self):
        self.lock = SpinMutex()
        self.state = 0
        self.result = None


struct ResultSlot(Copyable, Movable):
    """Where a worker puts the verdict of its order, and where the loop looks for it. A handle: its copies are one slot."""

    var _slot: ArcPointer[_Slot]

    def __init__(out self):
        self._slot = ArcPointer[_Slot](_Slot())

    def put(self, var result: OrderResult):
        """The worker's verdict. Nothing changes once the slot is abandoned or has a verdict."""
        self._slot[].lock.lock()
        if self._slot[].state == 0:
            self._slot[].result = Optional[OrderResult](result^)
            self._slot[].state = 1
        self._slot[].lock.unlock()

    def abandon(self):
        """The order ended with no verdict: its job was dropped, or its worker died. Nothing changes once a verdict is in."""
        self._slot[].lock.lock()
        if self._slot[].state == 0:
            self._slot[].state = 2
        self._slot[].lock.unlock()

    def take(self) -> SlotRead:
        """What the worker has done, without waiting: its verdict (once; later reads are `EMPTY`), that it ended with none, or
        nothing yet."""
        self._slot[].lock.lock()
        var read = SlotRead(SlotRead.EMPTY)
        if self._slot[].state == 1:
            read = SlotRead(SlotRead.DONE, self._slot[].result.copy())
            self._slot[].result = None
            self._slot[].state = 3
        elif self._slot[].state == 2:
            read = SlotRead(SlotRead.ABANDONED)
        self._slot[].lock.unlock()
        return read^


struct OrderJob(Copyable, Movable):
    """One job for a worker: run `order` on the executor with `target`."""

    var order: Order
    var target: Version
    """The version the verdict names (the loop's choice, `OrderSink.execute`)."""
    var named: String
    """`order {id} try {try} of {service}`, how the log names the order."""
    var abort: Bool
    """True for an `abort`: its answer is logged as `{named} answered {answered(result)}`, not sent as a verdict."""
    var slot: ResultSlot
    """Where the verdict of an update goes; an abort's job leaves it untouched."""

    def __init__(
        out self, var order: Order, var target: Version, var named: String, abort: Bool, var slot: ResultSlot
    ):
        self.order = order^
        self.target = target^
        self.named = named^
        self.abort = abort
        self.slot = slot^

    def abandon(self):
        """The job is dropped without running: the order ended with no verdict."""
        self.slot.abandon()


def run_job[O: OrderSink, G: Log](mut orders: O, log: G, job: OrderJob):
    """Runs `job` on `orders`: an update's verdict goes into the job's slot, an abort's answer is logged."""
    var result = orders.execute(job.order, job.target)
    if job.abort:
        log.line(job.named + " answered " + answered(result))
    else:
        job.slot.put(result^)
