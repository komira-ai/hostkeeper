# =============================================================================
# channel.mojo -- a bounded queue of messages with a sending end and a receiving end, for the bridge of a console stream.
# =============================================================================
#
# What the Rust does with `tokio::sync::mpsc` channels of a fixed capacity: the bridge and its callers hold the two ends of a
# queue that holds at most `capacity` messages (1, in the coordinator). No task is woken: a caller that would wait looks again
# at its next step. The two ends share the queue through an `ArcPointer`, and an end that the Rust drops is `close`d here: the
# receiver's close ends the queue for the sender (a send is refused), the sender's close ends it for the receiver once the
# messages left in it are read.
# =============================================================================

from std.memory import ArcPointer

comptime SEND_OK = 0
"""`Sender.try_send`: the message was queued."""
comptime SEND_FULL = 1
"""`Sender.try_send`: the queue holds its most; the message was not taken."""
comptime SEND_CLOSED = 2
"""`Sender.try_send`: the receiver is closed; the message was not taken."""

comptime RECV_OK = 0
"""`Receiver.try_recv`: a message was taken."""
comptime RECV_EMPTY = 1
"""`Receiver.try_recv`: no message is queued, and the sender may send more."""
comptime RECV_DISCONNECTED = 2
"""`Receiver.try_recv`: no message is queued, and the sender is closed."""


struct _Queue(Movable):
    var messages: List[List[UInt8]]
    var capacity: Int
    var sender_closed: Bool
    var receiver_closed: Bool

    def __init__(out self, capacity: Int):
        self.messages = List[List[UInt8]]()
        self.capacity = capacity
        self.sender_closed = False
        self.receiver_closed = False


struct Sender(Copyable, Movable):
    """The sending end of a queue."""

    var _queue: ArcPointer[_Queue]

    def __init__(out self, queue: ArcPointer[_Queue]):
        self._queue = queue

    def try_send(self, var message: List[UInt8]) -> Int:
        """Queues `message` when there is room (`SEND_OK`); `SEND_FULL` when the queue holds its most, `SEND_CLOSED` when the
        receiver is closed or this end was. Neither of the last two takes the message."""
        if self._queue[].receiver_closed or self._queue[].sender_closed:
            return SEND_CLOSED
        if len(self._queue[].messages) >= self._queue[].capacity:
            return SEND_FULL
        self._queue[].messages.append(message^)
        return SEND_OK

    def has_room(self) -> Bool:
        """Whether the queue would take a message now."""
        return len(self._queue[].messages) < self._queue[].capacity

    def is_closed(self) -> Bool:
        """Whether the receiver is closed: nothing sent now would ever be read."""
        return self._queue[].receiver_closed

    def close(self):
        """Ends the sending side: the receiver reads what is queued and then finds the queue disconnected."""
        self._queue[].sender_closed = True


struct Receiver(Copyable, Movable):
    """The receiving end of a queue."""

    var _queue: ArcPointer[_Queue]

    def __init__(out self, queue: ArcPointer[_Queue]):
        self._queue = queue

    def try_recv(self, mut message: List[UInt8]) -> Int:
        """Takes the oldest queued message into `message` (`RECV_OK`); `RECV_EMPTY` when none is queued and the sender may send
        more, `RECV_DISCONNECTED` when none is and the sender is closed."""
        if len(self._queue[].messages) > 0:
            message = self._queue[].messages.pop(0)
            return RECV_OK
        if self._queue[].sender_closed:
            return RECV_DISCONNECTED
        return RECV_EMPTY

    def is_drained(self) -> Bool:
        """Whether no message is queued and the sender is closed: nothing will ever come."""
        return len(self._queue[].messages) == 0 and self._queue[].sender_closed

    def queued(self) -> Int:
        """How many messages wait."""
        return len(self._queue[].messages)

    def close(self):
        """Ends the receiving side: what is queued is dropped and every send is refused."""
        self._queue[].receiver_closed = True
        self._queue[].messages = List[List[UInt8]]()


def channel(capacity: Int) -> Tuple[Sender, Receiver]:
    """A new queue holding at most `capacity` messages (at least 1), and its two ends."""
    var queue = ArcPointer[_Queue](_Queue(max(capacity, 1)))
    return (Sender(queue), Receiver(queue))
