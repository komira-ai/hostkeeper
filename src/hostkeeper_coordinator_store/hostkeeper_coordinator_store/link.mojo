# =============================================================================
# link.mojo -- the state of the writing sessions, as every caller sees it.
# =============================================================================
#
# The port of `State`, `Settled` and `Link` of crates/hostkeeper-coordinator/src/store/postgres/writer.rs: how many
# writers the pool has, how many of them hold no session, how many have yet to run the revival last asked for, how many
# commits of unknown outcome wait for their writer's revival, whether a writer is gone for good, and what the revivals
# found, until taken.
#
# Differences from the Rust code:
# - The change a commit made (`Option<Owned>` in Rust, the store's own type) is a token the caller chose: an
#   `Optional[UInt64]` that names the change in a table the caller keeps. A `Settled` hands the token back.
# - `lose` and `revived` are public, since the writer is another module here; the pool's other users do not call them.
# - The state is behind an `ArcPointer` and a komira `SpinMutex`: a copy of a `Link` is another handle to the same state.
# =============================================================================

from std.builtin.swap import swap
from std.memory import ArcPointer

from sync import SpinMutex


struct State(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The sessions' state, as the Rust `State` is named."""

    var _index: Int

    def __init__(out self, index: Int):
        self._index = index

    comptime UP = State(0)
    """Every session holds the lock and takes writes."""
    comptime LOST = State(1)
    """A session is lost; nothing is written until it is revived."""
    comptime REVIVING = State(2)
    """The lost sessions are being opened, by their writers."""
    comptime STOPPED = State(3)
    """A writer is gone: nothing is written again."""

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name: `Up`, `Lost`, `Reviving` or `Stopped`."""
        if self == State.UP:
            writer.write("Up")
        elif self == State.LOST:
            writer.write("Lost")
        elif self == State.REVIVING:
            writer.write("Reviving")
        else:
            writer.write("Stopped")


def _same_change(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return not a and not b


struct Settled(Copyable, Equatable, Movable, Writable):
    """What a commit of unknown outcome turned out to be, once the session is back."""

    var id: String
    """The id of the transaction (its row of `tx_ledger`)."""
    var landed: Bool
    """Whether it landed."""
    var change: Optional[UInt64]
    """The token of the change it was, when its caller handed one over."""

    def __init__(out self, var id: String, landed: Bool, change: Optional[UInt64]):
        self.id = id^
        self.landed = landed
        self.change = change

    def __eq__(self, other: Self) -> Bool:
        return self.id == other.id and self.landed == other.landed and _same_change(self.change, other.change)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Settled { id: ", self.id, ", landed: ", self.landed, " }")


struct _Shared(Movable):
    """The fields of the link, guarded by the lock beside them."""

    var mutex: SpinMutex
    var writers: Int
    var lost: Int
    var reviving: Int
    var unsettled: Int
    var stopped: Bool
    var settled: List[Settled]

    def __init__(out self, writers: Int):
        self.mutex = SpinMutex()
        self.writers = writers
        self.lost = 0
        self.reviving = 0
        self.unsettled = 0
        self.stopped = False
        self.settled = List[Settled]()


struct Link(Copyable, Movable):
    """The state of the writing sessions, shared by the writers and their callers."""

    var _shared: ArcPointer[_Shared]

    def __init__(out self, writers: Int):
        """The link of a pool of `writers` writers, each with its session."""
        self._shared = ArcPointer[_Shared](_Shared(writers))

    def state(self) -> State:
        """The sessions' state now: up while no session is lost."""
        self._shared[].mutex.lock()
        var stopped = self._shared[].stopped
        var lost = self._shared[].lost
        var reviving = self._shared[].reviving
        self._shared[].mutex.unlock()
        if stopped:
            return State.STOPPED
        if lost == 0:
            return State.UP
        if reviving > 0:
            return State.REVIVING
        return State.LOST

    def lose(self, held: Bool, unknown: Bool):
        """Records that a writer's session is lost when `held` (it had one until now), with a commit of unknown outcome
        when `unknown`."""
        self._shared[].mutex.lock()
        if held:
            self._shared[].lost += 1
        if unknown:
            self._shared[].unsettled += 1
        self._shared[].mutex.unlock()

    def stop(self):
        """Records that a writer is gone: the store is lost for good."""
        self._shared[].mutex.lock()
        self._shared[].stopped = True
        self._shared[].mutex.unlock()

    def start_revival(self) -> Bool:
        """Marks a store with a lost session as being revived: true when it was lost and no revival is under way, so
        the caller hands the revival to every writer; false otherwise."""
        self._shared[].mutex.lock()
        var started = False
        if self._shared[].lost > 0 and self._shared[].reviving == 0 and not self._shared[].stopped:
            self._shared[].reviving = self._shared[].writers
            started = True
        self._shared[].mutex.unlock()
        return started

    def revived(self, back: Bool, var settled: Optional[Settled]):
        """Records that a writer ran the revival: with its session back when `back`, and the commit of unknown outcome
        it settled, if it had one."""
        self._shared[].mutex.lock()
        if self._shared[].reviving > 0:
            self._shared[].reviving -= 1
        if back and self._shared[].lost > 0:
            self._shared[].lost -= 1
        if settled:
            if self._shared[].unsettled > 0:
                self._shared[].unsettled -= 1
            self._shared[].settled.append(settled.take())
        self._shared[].mutex.unlock()

    def take_settled(self) -> List[Settled]:
        """The outcomes of the commits of unknown outcome known since the last take, in their order."""
        var out = List[Settled]()
        self._shared[].mutex.lock()
        swap(out, self._shared[].settled)
        self._shared[].mutex.unlock()
        return out^

    def unsettled(self) -> Bool:
        """Whether a commit's outcome is not yet known."""
        self._shared[].mutex.lock()
        var waiting = self._shared[].unsettled > 0
        self._shared[].mutex.unlock()
        return waiting
