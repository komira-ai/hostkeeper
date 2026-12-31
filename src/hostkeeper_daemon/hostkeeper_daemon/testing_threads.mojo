# =============================================================================
# testing_threads.mojo -- the threads a test runs beside the daemon: an order, an abort, an odd job.
# =============================================================================
#
# The port of the `thread::spawn(|| daemon.order(&order))` and `thread::spawn(|| daemon.abort(&service))` of the Rust tests
# (through `testing::spawn`), with the thread of komira's `async_rt.runtime.named_thread.NamedThread`.
#
# A thread here is DETACHED (its handle is dropped at once): the outcome is a `Slot` its body sets, and the `Spawned` the test
# holds is the party of that slot (`testing_signal`). A body that raises is caught and stored, so a `Missed` text names it
# (`the order raised ...`) where Rust says `panicked`; a thread that cannot start does the same (its slot is failed). Every test
# joins what it spawns (`Spawned.result`) before it ends, so no end of the daemon waits on a thread of the test.
#
# Deviations from the API text: `AbortResult` is defined here (the result type of `spawn_abort`; the API named it only in a
# comment). `Job` is `Deinitable` as `ThreadBody` is.
# =============================================================================

from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_config.names import ServiceName
from hostkeeper_proto.agent import Order

from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.reply import Refused, Reply
from hostkeeper_daemon.testing_signal import Slot, Spawned
from hostkeeper_daemon.verbs_abort import Aborted

comptime _ORDER_THREAD = "hk-test-order"
"""The thread name of `spawn_order` (13 bytes: a name longer than 15 is refused)."""
comptime _ABORT_THREAD = "hk-test-abort"
"""The thread name of `spawn_abort`."""
comptime _JOB_THREAD = "hk-test-job"
"""The thread name of `spawn_job`."""


struct AbortResult(Copyable, Movable, Writable):
    """What `Daemon.abort` returned: how the abort ended, or why it was refused."""

    var aborted_: Optional[Aborted]
    """The abort, when it was made."""
    var refused: Optional[Refused]
    """The refusal, when it was not."""

    def __init__(out self, var aborted: Optional[Aborted], var refused: Optional[Refused]):
        self.aborted_ = aborted^
        self.refused = refused^

    def aborted(self) raises Refused -> Aborted:
        """The abort, or the refusal as the error."""
        if self.refused:
            raise self.refused.value().copy()
        return self.aborted_.value().copy()

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` of `Result<Aborted, Refused>`: `Err(Refused { ... })` or `Ok(Aborted { unit: ..., .. })` (the record
        is not printed: it has no text of its own here)."""
        if self.refused:
            writer.write("Err(", self.refused.value(), ")")
            return
        ref done = self.aborted_.value()
        writer.write("Ok(Aborted { unit: ")
        if done.unit:
            writer.write("Some(", done.unit.value(), ")")
        else:
            writer.write("None")
        writer.write(", .. })")


struct OrderRun[P: DaemonPorts](ThreadBody, Movable):
    """The body of `spawn_order`: one `Daemon.order`."""

    var daemon: Daemon[Self.P]
    var order: Order
    var slot: Slot[Reply]

    def __init__(out self, var daemon: Daemon[Self.P], var order: Order, slot: Slot[Reply]):
        self.daemon = daemon^
        self.order = order^
        self.slot = slot.copy()

    def run(mut self) raises:
        self.slot.set(self.daemon.order(self.order))


struct AbortRun[P: DaemonPorts](ThreadBody, Movable):
    """The body of `spawn_abort`: one `Daemon.abort`."""

    var daemon: Daemon[Self.P]
    var service: ServiceName
    var slot: Slot[AbortResult]

    def __init__(out self, var daemon: Daemon[Self.P], var service: ServiceName, slot: Slot[AbortResult]):
        self.daemon = daemon^
        self.service = service^
        self.slot = slot.copy()

    def run(mut self) raises:
        try:
            var done = self.daemon.abort(self.service)
            self.slot.set(AbortResult(Optional[Aborted](done^), Optional[Refused]()))
        except refused:
            self.slot.set(AbortResult(Optional[Aborted](), Optional[Refused](refused^)))


trait Job(Deinitable, Movable):
    """A test thread's body that is not a daemon call."""

    def run(mut self) raises:
        """The work; what it raises ends the thread as `{name} raised {error}`."""
        ...

    def describe(self) -> String:
        """The job's result text, once `run` returned: what a `Missed` says it returned."""
        ...


struct _JobRun[B: Job](ThreadBody, Movable):
    var body: Self.B
    var slot: Slot[String]

    def __init__(out self, var body: Self.B, slot: Slot[String]):
        self.body = body^
        self.slot = slot.copy()

    def run(mut self) raises:
        try:
            self.body.run()
            self.slot.set(self.body.describe())
        except e:
            self.slot.fail(String(e))


def start_detached[B: ThreadBody & Movable, T: Copyable & Deinitable & Movable](
    thread_name: String, var body: B, slot: Slot[T]
):
    """Runs `body` on a detached thread named `thread_name`; a thread that cannot start (a name of more than 15 bytes is refused)
    fails `slot` with `could not start: {error}`, so the test that waits on it reads the failure."""
    try:
        var thread = NamedThread[B](thread_name, body^)
        _ = thread^
    except e:
        slot.fail("could not start: " + String(e))


def spawn_order[P: DaemonPorts](daemon: Daemon[P], order: Order) -> Spawned[Reply]:
    """Runs `daemon.order(order)` on a thread of its own; the `Spawned` is over (`the order returned <reply>`) once it answered."""
    var slot = Slot[Reply]()
    start_detached(String(_ORDER_THREAD), OrderRun[P](daemon.copy(), order.copy(), slot), slot)
    return Spawned[Reply](slot, "the order")


def spawn_abort[P: DaemonPorts](daemon: Daemon[P], service: ServiceName) -> Spawned[AbortResult]:
    """Runs `daemon.abort(service)` on a thread of its own; the `Spawned` is over (`the abort returned Ok(..)` or `Err(..)`) once it answered."""
    var slot = Slot[AbortResult]()
    start_detached(String(_ABORT_THREAD), AbortRun[P](daemon.copy(), service.copy(), slot), slot)
    return Spawned[AbortResult](slot, "the abort")


def spawn_job[B: Job](var body: B, name: String) -> Spawned[String]:
    """Runs `body` on a thread of its own; the `Spawned` is over as `{name} returned {describe}` or `{name} raised {error}`."""
    var slot = Slot[String]()
    start_detached(String(_JOB_THREAD), _JobRun[B](body^, slot), slot)
    return Spawned[String](slot, name)
