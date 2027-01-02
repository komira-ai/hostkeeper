"""What the stream's tests share: a client that speaks WebSocket by hand over the test's end of a `DuplexConn`, and a stream
attached to a session of the `Fixture`, stepped until it has nothing more to do."""

from hostkeeper_console.session import SessionId
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.stream_port import DuplexConn

from hostkeeper_coordinator_console.attach import console_attach
from hostkeeper_coordinator_console.sessions import now_ns, open_session
from hostkeeper_coordinator_console.stream import StreamRun
from hostkeeper_coordinator_console.testing import Fixture, caller

comptime PEER: StaticString = "192.0.2.50:41000"
"""The peer address the streams of the tests are attached with."""
comptime _MASK: StaticString = "abcd"


def masked(opcode: UInt8, payload: Span[UInt8, _]) -> List[UInt8]:
    """A client's frame (final, masked with a fixed key), for any payload of less than 65536 bytes."""
    var out = List[UInt8]()
    out.append(0x80 | opcode)
    var length = len(payload)
    if length < 126:
        out.append(0x80 | UInt8(length))
    else:
        out.append(0x80 | 126)
        out.append(UInt8(length >> 8))
        out.append(UInt8(length & 0xFF))
    var key = _MASK.as_bytes()
    for i in range(4):
        out.append(key[i])
    for i in range(length):
        out.append(payload[i] ^ key[i % 4])
    return out^


def bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


struct Frame(Copyable, Movable):
    """A frame the server sent: its opcode and payload."""

    var opcode: UInt8
    var payload: List[UInt8]

    def __init__(out self, opcode: UInt8, var payload: List[UInt8]):
        self.opcode = opcode
        self.payload = payload^

    def close_code(self) -> Int:
        """The code of a close frame."""
        return Int(self.payload[0]) * 256 + Int(self.payload[1])

    def close_reason(self) -> String:
        """The reason of a close frame."""
        var text = List[UInt8]()
        for i in range(2, len(self.payload)):
            text.append(self.payload[i])
        return String(unsafe_from_utf8=Span(text))


struct Client(Movable):
    """The test's end of a stream's connection: frames written to it, and the server's frames read from it."""

    var conn: DuplexConn
    var seen: List[UInt8]
    """Bytes read from the connection and not yet parsed."""
    var ended: Bool
    """The server ended its stream of bytes."""

    def __init__(out self, var conn: DuplexConn):
        self.conn = conn^
        self.seen = List[UInt8]()
        self.ended = False

    def send(mut self, frame: List[UInt8]) raises:
        """Sends `frame`, all of it."""
        var rest = frame.copy()
        while len(rest) > 0:
            var count = self.conn.try_write(Span(rest))
            var tail = List[UInt8]()
            for i in range(count, len(rest)):
                tail.append(rest[i])
            rest = tail^
            if count == 0:
                break

    def binary(mut self, payload: List[UInt8]) raises:
        self.send(masked(0x2, Span(payload)))

    def text(mut self, text: String) raises:
        self.send(masked(0x1, text.as_bytes()))

    def frames(mut self) raises -> List[Frame]:
        """The frames the server has sent so far that are whole."""
        var got = List[UInt8]()
        while True:
            var count = self.conn.try_read(got, 4096)
            if count == 0:
                self.ended = True
                break
            if count < 0:
                break
        for i in range(len(got)):
            self.seen.append(got[i])
        var out = List[Frame]()
        while len(self.seen) >= 2:
            var opcode = self.seen[0] & 0x0F
            var length = Int(self.seen[1] & 0x7F)
            var at = 2
            if length == 126:
                if len(self.seen) < 4:
                    break
                length = Int(self.seen[2]) * 256 + Int(self.seen[3])
                at = 4
            if len(self.seen) < at + length:
                break
            var payload = List[UInt8]()
            for i in range(at, at + length):
                payload.append(self.seen[i])
            var rest = List[UInt8]()
            for i in range(at + length, len(self.seen)):
                rest.append(self.seen[i])
            self.seen = rest^
            out.append(Frame(opcode, payload^))
        return out^


struct Attachment(Movable):
    """A stream attached to a session of a `Fixture`, and the client of it."""

    var stream: StreamRun[DuplexConn]
    var client: Client

    def __init__(out self, var stream: StreamRun[DuplexConn], var client: Client):
        self.stream = stream^
        self.client = client^


def open_id(mut f: Fixture, who: String, host: String) raises -> SessionId:
    """Opens the session of `who` at `host` (a serial console when it is the Linux host) and answers its id."""
    return open_session(f.console, f.rig.c, f.enrolled, f.random, caller(who), host, "watching", False).id.copy()


def attach_id(
    mut f: Fixture,
    id: SessionId,
    who: String,
    credential: Credential = Credential.token(),
    first: List[UInt8] = List[UInt8](),
    capacity: Int = 1 << 16,
) raises -> Attachment:
    """Attaches a stream to the session `id` of `who`, with a client connection of `capacity` bytes each way."""
    var attached = console_attach(f.console, f.rig.c, id, who, credential, Optional[String](String(PEER)))
    var server = DuplexConn(capacity)
    var client = Client(server.peer())
    return Attachment(StreamRun[DuplexConn](attached^, server^, first.copy()), client^)


def attach(
    mut f: Fixture, who: String, host: String, credential: Credential = Credential.token(), first: List[UInt8] = List[UInt8]()
) raises -> Attachment:
    """Opens the session of `who` at `host` and attaches a stream to it with a client connection."""
    var id = open_id(f, who, host)
    return attach_id(f, id, who, credential, first)


def run(mut f: Fixture, mut a: Attachment, rounds: Int = 200) -> Bool:
    """Steps the stream up to `rounds` times, until it is over; answers whether it is."""
    for _ in range(rounds):
        if a.stream.step(f.console, f.rig.c, f.enrolled):
            return True
    return False
