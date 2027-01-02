# =============================================================================
# ssh_terminal_rig.mojo -- the world the tests of the UI's terminal are written over.
# =============================================================================
#
# The port of `Site`, `Browser` and `Sent` of crates/hostkeeper-coordinator/src/ssh_host_tests.rs and of the sessions the tests of the
# terminal use: the tunnels' rig (`ssh_tunnel_rig.mojo`: a signing over a memory ledger, an operators file, the hosts `node-07`,
# `node-08` and `nuc` enrolled, a memory book, tunnels that dial what the test scripts), a host that is the scripted sshd of
# `ssh_testing_sshd.mojo`, a table of sessions with an idle deadline and a clock of its own (`FakeSessions`), and a browser that speaks
# WebSocket over an in-memory pair (`Browser`). Nothing waits and nothing is timed: a test drives the whole world in rounds (`Site.pump`:
# the terminal, the tunnels and the host each take a step) until what it waits for has happened, within a budget of rounds.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.credential import Credential, CredentialCheck
from hostkeeper_coordinator_fleet.stream_port import DuplexConn, POLL_WOULD_BLOCK, PollError, PollStream

from hostkeeper_coordinator_ssh.ssh_book import TUNNEL_CLOSE
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_terminal import Terminal, TerminalSessions, TerminalStart, closed_text, status_text
from hostkeeper_coordinator_ssh.ssh_testing import blob_of
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, Tune
from hostkeeper_coordinator_ssh.ssh_testing_sshd import Behavior, Sshd
from hostkeeper_coordinator_ssh.ssh_tunnel_poll import poll_once
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST, TunnelRig, rig_limits

comptime BUDGET: Int = 6000
"""The most rounds a condition is waited for."""


# =============================================================================
# The sessions.
# =============================================================================


struct _Row(Copyable, Movable):
    var key: String
    var last_seen: UInt64
    var live: Bool

    def __init__(out self, key: String, last_seen: UInt64):
        self.key = key.copy()
        self.last_seen = last_seen
        self.live = True


struct FakeSessions(Copyable, CredentialCheck, Movable, TerminalSessions):
    """The sessions of a test: each has an idle deadline of 1800 seconds of the table's own clock, which the test moves."""

    comptime IDLE: UInt64 = 1800

    var _rows: ArcPointer[List[_Row]]
    var _clock: ArcPointer[UInt64]

    def __init__(out self):
        self._rows = ArcPointer[List[_Row]](List[_Row]())
        self._clock = ArcPointer[UInt64](1000)

    def create(self, name: String) -> String:
        """A new session; its key."""
        var key = String("session-", name, "-", len(self._rows[]))
        self._rows[].append(_Row(key, self._clock[]))
        return key^

    def advance(self, secs: UInt64):
        """Moves the table's clock on."""
        self._clock[] += secs

    def is_live(self, key: String) -> Bool:
        """Whether the session lives, without using it."""
        var live = False
        for i in range(len(self._rows[])):
            if self._rows[][i].key == key:
                live = self._rows[][i].live and self._clock[] < self._rows[][i].last_seen + Self.IDLE
        return live

    def end(self, key: String):
        """Signs the session out."""
        for i in range(len(self._rows[])):
            if self._rows[][i].key == key:
                self._rows[][i].live = False

    def touch(mut self, session: String) -> Bool:
        """Uses the session if it lives: its idle deadline moves on."""
        var live = self.is_live(session)
        for i in range(len(self._rows[])):
            if live and self._rows[][i].key == session:
                self._rows[][i].last_seen = self._clock[]
        return live

    def credential_holds(self, operator: String, credential: Credential) -> Bool:
        """Only the terminals' credential is a session: it holds while the session lives."""
        return self.is_live(credential.key)


# =============================================================================
# The browser.
# =============================================================================


def client_frame(opcode: UInt8, payload: Span[UInt8, _]) -> List[UInt8]:
    """A masked frame of a browser: FIN set, the shortest length form, the mask key 0x11 0x22 0x33 0x44."""
    var out = List[UInt8]()
    out.append(UInt8(0x80) | opcode)
    var n = len(payload)
    if n < 126:
        out.append(UInt8(0x80) | UInt8(n))
    else:
        # Up to 65535 bytes: a message of the terminal is at most 16 KiB and a little more.
        out.append(UInt8(0x80) | UInt8(126))
        out.append(UInt8((n >> 8) & 0xFF))
        out.append(UInt8(n & 0xFF))
    var mask = List[UInt8]()
    mask.append(0x11)
    mask.append(0x22)
    mask.append(0x33)
    mask.append(0x44)
    for b in mask:
        out.append(b)
    for i in range(n):
        out.append(payload[i] ^ mask[i % 4])
    return out^


def text_frame(text: String) -> List[UInt8]:
    return client_frame(1, text.as_bytes())


def binary_frame(bytes: Span[UInt8, _]) -> List[UInt8]:
    return client_frame(2, bytes)


def close_frame() -> List[UInt8]:
    """The close frame a browser sends (status 1000)."""
    var status = List[UInt8]()
    status.append(3)
    status.append(232)
    return client_frame(8, Span(status))


struct Sent(Copyable, Movable):
    """One frame the coordinator sent."""

    comptime TEXT: Int = 0
    comptime BINARY: Int = 1
    comptime PONG: Int = 2
    comptime CLOSE: Int = 3
    comptime END: Int = 4
    """The pipe ended."""
    comptime OTHER: Int = 5
    """A frame that is none of the above, or a masked one."""

    var kind: Int
    var text: String
    var bytes: List[UInt8]
    var status: Int

    def __init__(out self, kind: Int, var text: String = String(), var bytes: List[UInt8] = List[UInt8](), status: Int = 0):
        self.kind = kind
        self.text = text^
        self.bytes = bytes^
        self.status = status


struct Browser(Movable):
    """The browser's end of a terminal's WebSocket."""

    var conn: DuplexConn
    var buf: List[UInt8]
    var eof: Bool

    def __init__(out self, var conn: DuplexConn):
        self.conn = conn^
        self.buf = List[UInt8]()
        self.eof = False

    def raw(mut self, bytes: List[UInt8]) raises:
        """Sends the bytes of a frame as they are."""
        var at = 0
        while at < len(bytes):
            var put = self.conn.try_write(Span(bytes)[at:])
            assert_true(put > 0, "the pipe to the terminal is full")
            at += put

    def text(mut self, text: String) raises:
        self.raw(text_frame(text))

    def binary(mut self, bytes: Span[UInt8, _]) raises:
        self.raw(binary_frame(bytes))

    def _parse(mut self) -> Optional[Sent]:
        """The next whole frame of the coordinator in the buffer: unmasked, FIN set, of at most 65535 bytes."""
        var at = 2
        var length = 0
        if len(self.buf) >= 2:
            length = Int(self.buf[1] & 0x7F)
            if length == 126:
                at = 4
                length = (Int(self.buf[2]) << 8) | Int(self.buf[3]) if len(self.buf) >= 4 else 1 << 30
        if len(self.buf) < at or len(self.buf) < at + length:
            return Optional[Sent]()
        var payload = List[UInt8]()
        for i in range(at, at + length):
            payload.append(self.buf[i])
        var head = self.buf[0]
        var rest = List[UInt8]()
        for i in range(at + length, len(self.buf)):
            rest.append(self.buf[i])
        self.buf = rest^
        var frame = Sent(Sent.CLOSE, String(), List[UInt8](), (Int(payload[0]) << 8) | Int(payload[1]) if length >= 2 else 0)
        if head == 0x81:
            frame = Sent(Sent.TEXT, String(unsafe_from_utf8=Span(payload)))
        elif head == 0x82:
            frame = Sent(Sent.BINARY, String(), payload^)
        elif head == 0x8A:
            frame = Sent(Sent.PONG, String(), payload^)
        return Optional[Sent](frame^)

    def next(mut self) raises -> Optional[Sent]:
        """The next frame the coordinator sent, when one has arrived; `END` once the pipe ended and every frame was read."""
        var frame = self._parse()
        if not frame and not self.eof:
            var got = self.conn.try_read(self.buf, 1 << 16)
            self.eof = got == 0
            if got != POLL_WOULD_BLOCK:
                frame = self._parse()
        if not frame and self.eof:
            frame = Optional[Sent](Sent(Sent.END))
        return frame^


# =============================================================================
# A browser whose writes all fail.
# =============================================================================


struct BrokenWrites(Movable, PollStream):
    """A connection whose writes all fail and whose reads are the pipe's: a browser that went away while still sending."""

    var inner: DuplexConn

    def __init__(out self, var inner: DuplexConn):
        self.inner = inner^

    def try_read(mut self, mut dst: List[UInt8], max: Int) raises PollError -> Int:
        return self.inner.try_read(dst, max)

    def try_write(mut self, data: Span[UInt8, _]) raises PollError -> Int:
        raise PollError("broken pipe")

    def shutdown_write(mut self):
        self.inner.shutdown_write()

    def close(mut self):
        self.inner.close()


# =============================================================================
# The site.
# =============================================================================


comptime KIND_SSH: Int = 0
"""The dialled host is an sshd of the scripted behavior."""
comptime KIND_STALL: Int = 1
"""The dialled host is a socket that is accepted and read from by nobody."""
comptime KIND_HANG_UP: Int = 2
"""The dialled host is a socket that is accepted and closed at once."""


struct HostSide(Movable):
    """The host end of one dialled connection: its sshd, if it has one."""

    var conn: DuplexConn
    var sshd: Optional[Sshd]

    def __init__(out self, var conn: DuplexConn, var sshd: Optional[Sshd]):
        self.conn = conn^
        self.sshd = sshd^


struct Live(Movable):
    """A terminal and its browser."""

    var term: Terminal[DuplexConn]
    var browser: Browser

    def __init__(out self, var term: Terminal[DuplexConn], var browser: Browser):
        self.term = term^
        self.browser = browser^


struct BrokenLive(Movable):
    """A terminal whose browser takes no write, and the browser's end of the pipe (its writes are read by the terminal)."""

    var term: Terminal[BrokenWrites]
    var browser: Browser

    def __init__(out self, var term: Terminal[BrokenWrites], var pipe: DuplexConn):
        self.term = term^
        self.browser = Browser(pipe^)


struct Site(Movable):
    """A coordinator with a host to reach, a signed-in session of an operator, and what the host saw."""

    var rig: TunnelRig
    var dialer: Dialer
    var sessions: FakeSessions
    var hosts: List[HostSide]
    var kind: Int
    var behavior: Behavior
    var host_id: String
    var operator: String
    var session: String
    var csrf: String
    var ca_blob: List[UInt8]

    def __init__(
        out self,
        name: String,
        var behavior: Behavior = Behavior(),
        kind: Int = KIND_SSH,
        pinned: Optional[List[String]] = Optional[List[String]](),
        host_id: String = String(HOST),
        operator: String = "operator",
        var tune: Tune = Tune(),
    ) raises:
        """A site whose host behaves as `kind` and `behavior` say, with `pinned` host keys pinned (none: the host has no pin)."""
        self.dialer = Dialer.scripted()
        self.rig = TunnelRig(name, rig_limits(22), self.dialer.copy(), tune^)
        self.sessions = FakeSessions()
        self.hosts = List[HostSide]()
        self.kind = kind
        self.behavior = behavior^
        self.host_id = host_id.copy()
        self.operator = operator.copy()
        self.session = self.sessions.create(operator)
        self.csrf = String("csrf-of-", self.session)
        self.ca_blob = blob_of(self.rig.world.fleet[0])
        if pinned:
            self.rig.book.heard(host_id, "127.0.0.1", pinned.value())
            self.rig.book.pin("operator", host_id, pinned.value())

    def start(self, host: String) -> TerminalStart:
        """What a terminal of this site for `host` is started with."""
        return TerminalStart(self.operator, self.session, self.csrf, host, 10)

    def hello(self, columns: Int, rows: Int) -> String:
        """The first message of a browser for the session of this site: its CSRF token and a size."""
        return String('{"csrf":"', self.csrf, '","cols":', columns, ',"rows":', rows, "}")

    def _dial_target(mut self) raises:
        """Queues the connection the next dial gets, as the kind of the site says."""
        var conn = DuplexConn(1 << 20)
        var host_end = conn.peer()
        if self.kind == KIND_HANG_UP:
            host_end.close()
            self.dialer.push(conn^)
            return
        if self.kind == KIND_STALL:
            self.hosts.append(HostSide(host_end^, Optional[Sshd]()))
            self.dialer.push(conn^)
            return
        var sshd = Sshd(self.behavior.copy(), self.host_id, self.ca_blob.copy(), NOW)
        self.hosts.append(HostSide(host_end^, Optional[Sshd](sshd^)))
        self.dialer.push(conn^)

    def connect(mut self, host: String = String(HOST)) raises -> Live:
        """A browser connected to a terminal for `host`, which has not sent its first message."""
        return self.connect_with(self.start(host))

    def connect_with(mut self, var start: TerminalStart, capacity: Int = 1 << 20) raises -> Live:
        """A browser connected to a terminal that starts with `start`, over a pipe of `capacity` bytes each way."""
        self._dial_target()
        var pipe = DuplexConn(capacity)
        var terminal_end = pipe.peer()
        return Live(Terminal[DuplexConn](terminal_end^, start^, NOW), Browser(pipe^))

    def connect_broken(mut self, var start: TerminalStart) raises -> BrokenLive:
        """A terminal whose browser takes no write; the pipe its first message is written to is `browser`."""
        self._dial_target()
        var pipe = DuplexConn(1 << 20)
        var terminal_end = pipe.peer()
        return BrokenLive(Terminal[BrokenWrites](BrokenWrites(terminal_end^), start^, NOW), pipe^)

    def pump_broken(mut self, mut live: BrokenLive):
        """One round of the whole world around a terminal of a browser that takes no write."""
        _ = self.step_terminal(live.term)
        self.step_world()

    def closed_with(self, cause: String) -> Bool:
        """Whether the book's last line is a tunnel close and its cause is `cause`."""
        var lines = self.tunnel_lines()
        var last = lines[len(lines) - 1] if len(lines) > 0 else String()
        return ("|" + String(TUNNEL_CLOSE) + "|") in last and (String('"cause":"', cause, '"')) in last

    def assert_closed(mut self, mut live: Live, cause: String) raises:
        """The terminal is done and the tunnel is closed in the book with `cause`."""
        self.settle(live)
        assert_equal(self.rig.tunnels.value().count(), 0)
        var lines = self.tunnel_lines()
        assert_true(len(lines) > 0, "the book holds no line")
        assert_true(self.closed_with(cause), String("the last line is not a close with ", cause, ": ", lines[len(lines) - 1]))

    def seen_count(self, at: Int = 0) -> Int:
        """How many things the sshd of the `at`th connection saw."""
        return len(self.hosts[at].sshd.value().seen)

    # ---- the rounds ----

    def step_world(mut self):
        """The tunnels and every host take a step."""
        _ = self.rig.tunnels.value().run(NOW, 1000)
        for i in range(len(self.hosts)):
            if self.hosts[i].sshd:
                _ = self.hosts[i].sshd.value().step(self.hosts[i].conn)

    def step_terminal[B: PollStream & Deinitable](mut self, mut term: Terminal[B], now: UInt64 = NOW) -> Bool:
        return term.step(self.rig.world.ssh, self.rig.tunnels, self.rig.world.hosts, self.sessions, now)

    def pump(mut self, mut live: Live, now: UInt64 = NOW):
        """One round of the whole world."""
        _ = self.step_terminal(live.term, now)
        self.step_world()

    def poll(mut self):
        """One turn of the tunnels' poll."""
        poll_once(self.rig.tunnels.value(), self.rig.world.ssh.value(), self.sessions, self.rig.world.hosts)

    def settle(mut self, mut live: Live) raises:
        """Rounds until the terminal is done."""
        for _ in range(BUDGET):
            if live.term.is_done():
                break
            self.pump(live)
        assert_true(live.term.is_done(), "the terminal did not end within the budget")
        self.step_world()

    def quiet(mut self, mut live: Live, rounds: Int = 40):
        """A number of rounds, for what the test waits for to have happened (or not)."""
        for _ in range(rounds):
            self.pump(live)

    def next(mut self, mut live: Live) raises -> Sent:
        """The next frame the terminal sends."""
        var found = Optional[Sent]()
        for _ in range(BUDGET):
            found = live.browser.next()
            if found:
                break
            self.pump(live)
        assert_true(Bool(found), "the terminal sent nothing within the budget")
        return found.take()

    def status(mut self, mut live: Live, step: String) raises -> String:
        """The next frame must be the status message of `step`; its `login_user`, if it has one."""
        var frame = self.next(live)
        assert_equal(frame.kind, Sent.TEXT)
        if frame.text == status_text(step, Optional[String]()):
            return String()
        var prefix = String('{"type":"status","step":"', step, '","login_user":"')
        assert_true(frame.text.startswith(prefix), String("a status of ", step, " was expected, not ", frame.text))
        return String(frame.text[byte = prefix.byte_length() : frame.text.byte_length() - 2])

    def output_until(mut self, mut live: Live, needle: String) raises -> List[UInt8]:
        """Reads binary messages until the bytes read hold `needle`; all the bytes read."""
        var all = List[UInt8]()
        while not contains(all, needle):
            var frame = self.next(live)
            assert_equal(frame.kind, Sent.BINARY)
            assert_true(len(frame.bytes) <= 16 * 1024, "a message past 16 KiB")
            for b in frame.bytes:
                all.append(b)
        return all^

    def output_count(mut self, mut live: Live, count: Int) raises -> Int:
        """Reads binary messages until at least `count` bytes were read, each message of at most 16 KiB; how many messages it took."""
        var total = 0
        var messages = 0
        while total < count:
            var frame = self.next(live)
            assert_equal(frame.kind, Sent.BINARY)
            assert_true(len(frame.bytes) <= 16 * 1024, "a message past 16 KiB")
            total += len(frame.bytes)
            messages += 1
        return messages

    def closed(mut self, mut live: Live, cause: String) raises -> List[Sent]:
        """Reads until the last message, which must be `closed` with `cause`, and then the close frame and the end of the pipe, and
        nothing else; the messages before it."""
        var before = List[Sent]()
        while True:
            var frame = self.next(live)
            if frame.kind == Sent.TEXT and frame.text.startswith('{"type":"closed"'):
                assert_equal(frame.text, closed_text(cause))
                break
            assert_true(frame.kind != Sent.END, String("the pipe ended before the closed message of ", cause))
            before.append(frame^)
        var close = self.next(live)
        assert_equal(close.kind, Sent.CLOSE)
        assert_equal(close.status, 1000)
        assert_equal(self.next(live).kind, Sent.END)
        return before^

    def left(mut self, mut live: Live) raises:
        """The terminal ended with nothing told: a close frame and the end of the pipe."""
        var close = self.next(live)
        assert_equal(close.kind, Sent.CLOSE)
        assert_equal(close.status, 1000)
        assert_equal(self.next(live).kind, Sent.END)

    # ---- what the book and the ledger hold ----

    def tunnel_lines(self) -> List[String]:
        """The lines of the tunnels the book wrote, as `by|action|subject|detail` (the pin's line is not one)."""
        var out = List[String]()
        var lines = self.rig.book_lines()
        for i in range(len(lines)):
            if "|ssh_hostkey_pinned|" not in lines[i]:
                out.append(lines[i].copy())
        return out^

    def last_line(self) -> String:
        """The last line the book wrote, as `by|action|subject|detail`."""
        var lines = self.rig.book_lines()
        return lines[len(lines) - 1].copy()

    def certs(self) -> Int:
        """How many certificates the ledger holds."""
        return len(self.rig.world.ledger.certs())

    def untouched(self) -> Bool:
        """Whether the ledger holds no certificate, tunnel or refusal of the site: the lines it holds are the pin's."""
        var others = len(self.rig.world.ledger.certs())
        var rows = self.rig.world.ledger.audit()
        for i in range(len(rows)):
            if rows[i].line.action != "ssh_hostkey_pinned":
                others += 1
        return others == 0


def contains(hay: List[UInt8], needle: String) -> Bool:
    """Whether `hay` holds the bytes of `needle`."""
    var n = needle.as_bytes()
    if len(n) == 0:
        return True
    for i in range(len(hay) - len(n) + 1):
        var same = True
        for j in range(len(n)):
            if hay[i + j] != n[j]:
                same = False
                break
        if same:
            return True
    return False


def steps(sent: List[Sent]) -> List[String]:
    """The status steps among `sent`, in order."""
    var out = List[String]()
    for i in range(len(sent)):
        if sent[i].kind == Sent.TEXT and sent[i].text.startswith('{"type":"status","step":"'):
            var rest = String(sent[i].text[byte=25:])
            var stop = rest.find('"').or_else(0)
            out.append(String(rest[byte=0:stop]))
    return out^
