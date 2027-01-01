# =============================================================================
# ssh_terminal.mojo -- the UI's Remote SSH after the upgrade: the terminal of one WebSocket, from the first message to the last.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_terminal.rs (docs/design/ssh-through-coordinator.md, section 13).
#
# Messages (JSON in text messages, bytes in binary ones):
#
# | direction              | type         | content                                                                                   |
# |------------------------|--------------|-------------------------------------------------------------------------------------------|
# | browser to coordinator | text, first  | `{"csrf": "<token>", "cols": 1..500, "rows": 1..200}`, within the listener's patience      |
# | browser to coordinator | binary       | keystrokes, at most 16 KiB each                                                           |
# | browser to coordinator | text         | `{"type": "resize", "cols": n, "rows": n}`                                                |
# | coordinator to browser | text         | `{"type": "status", "step": "signing" / "connecting" / "opened", "login_user": "<name>"}` |
# | coordinator to browser | binary       | the host's output, at most 16 KiB each                                                    |
# | coordinator to browser | text, last   | `{"type": "closed", "cause": "<token>"}`                                                  |
#
# The steps, in the order of `hk ssh`: the first message must carry the session's CSRF token and a size in range (else `bad_request`);
# the operators file must permit the host and the host must be enrolled (the refusal's token: `not_permitted`, `unknown_host`, ...) and
# have a pinned host key set (`no_pin`); then a key of the terminal's own is made from the coordinator's random source, its certificate
# signed and audited as by `Ssh.SignUserCert` (reason `coordinator UI terminal`), the tunnel opened as by `Ssh.Tunnel` under the
# credential of the login session (`Credential.session`), and the SSH client (`ssh_client.mojo`) logs in as the login user over the
# tunnel and asks for a pty and a shell. Whatever fails ends the socket with the cause and nothing after it: a refusal's token,
# `host_key_mismatch` (the host's key is not in the pinned set, so the certificate was never shown), `auth_refused`, `shell_refused`, or
# the tunnel's own cause (`idle`, `max_session`, `revoked`, `not_permitted`, `token_revoked` when the session ended,
# `coordinator_stopping`, `host_closed`, ...). A shell that ends is `exit`. The browser closing the socket ends the SSH session and the
# tunnel, and has no message.
#
# The key lives in this terminal alone: it is made when the terminal opens, passed to the SSH client and dropped when the terminal
# ends. It is in no log, file or message.
#
# How a terminal is driven (design decision 1: no threads, no async runtime): `Terminal.step` is one round, never waiting. It reads what
# the browser sent (`PollStream.try_read`), decodes it with komira's `websocket`, does whatever the phase asks, and writes what it has
# to say. The caller gives it the coordinator's state it acts on (the signing, the tunnels, the enrolled hosts and the sessions) and
# the time in the coordinator's monotonic seconds, and steps the tunnels (`run` of `Tunnels`) between its own steps. Every queue has
# a bound: the bytes read from the browser and not yet a message (`MAX_INBUF`), the messages held while a keystroke waits for the
# host (`MAX_WAITING`), the output the SSH client holds (its window) and the bytes waiting to be written to the browser. The last is
# bounded because the client's output is taken only when that queue is empty (so it holds at most what one `output` gave), and the
# browser is not read while more than `MAX_UNSENT` bytes wait (so a browser that pings and never reads is sent at most one pong past
# them). A step's reads are bounded too: one read passes over at most `MAX_CONTROL` pings and pongs, and a step reads at most
# `_READ_ROUNDS` messages.
#
# Differences from the Rust code:
# - No tasks: the reader task and its channel of 8 messages are the decoding of the receive buffer in `step`; a ping is answered when
#   its message is decoded, which a terminal stuck on a keystroke with 64 messages waiting does not do until the host reads.
# - The first message's patience is a number of seconds compared with the time `step` is given, not a timeout.
# - A write to the browser that fails ends the terminal (nothing is told) at the next step of the relay. A write that fails before
#   the shell is open (a status message) is noticed there too, as in the Rust, which finds out at the first output.
# - A browser that does not read is not read either once `MAX_UNSENT` bytes wait for it, where the Rust's reader task goes on
#   reading until its answer of a ping waits on the socket.
# - The SSH client's early output (before it answers the shell request) is capped at 64 KiB in all, where the Rust caps each of the
#   two replies (the pty's and the shell's) at 64 KiB.
# - The first message is read from a JSON object only (serde reads a struct from a sequence of its fields as well). As serde does for
#   a struct, a message that holds one of its fields twice is refused (a duplicate of a name the struct does not have is ignored).
# - A session that the terminal touches and a session the poll asks about are the two ports `TerminalSessions` and `CredentialCheck`.
# - `ssh_host_keys`, `ssh_sign_user_cert` and `ssh_tunnel_open_as` are called in the step (the Rust calls the first two on a blocking
#   thread): the lane that steps a terminal is the one that may wait on the store (step H14).
# =============================================================================

from crypto import constant_time_eq_n
from json import JSON_NUMBER, JSON_OBJECT, JSON_STRING, JsonValue, parse_json_value, parse_uint64_text
from ssh_client import ClientRandom, ShellLogin, SshClient, SshClientError
from ssh_keys import Certificate, parse_certificate
from websocket import (
    WS_DECODE_FRAME,
    WS_DECODE_NEED_MORE,
    WS_OP_BINARY,
    WS_OP_CLOSE,
    WS_OP_PING,
    WS_OP_PONG,
    WS_OP_TEXT,
    decode_message,
    encode_close_code,
    encode_frame,
    encode_pong,
    encode_text,
)

from hostkeeper_coordinator_enrollment.random import RandomSource
from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.credential import Credential
from hostkeeper_coordinator_fleet.stream_port import POLL_WOULD_BLOCK, PollStream
from hostkeeper_coordinator_groups.seams import EnrolledHosts
from hostkeeper_proto.ssh import HostKeysRequest, HostKeysResponse, SignUserCertRequest, TunnelFrame

from hostkeeper_coordinator_ssh.ssh_access import ssh_host_keys, ssh_tunnel_open_as
from hostkeeper_coordinator_ssh.ssh_client import (
    CLIENT_ID,
    MAX_EARLY,
    Bridge,
    OpenError,
    TerminalKey,
    key_from_seed,
    open_error_of,
)
from hostkeeper_coordinator_ssh.ssh_ledger import Ledger, json_string
from hostkeeper_coordinator_ssh.ssh_sign import Signing, SshRefused, refusal_token, ssh_sign_user_cert
from hostkeeper_coordinator_ssh.ssh_tunnel import MAX_FRAME, Tunnels, open_frame

comptime REASON: StaticString = "coordinator UI terminal"
"""The reason the terminal's certificate is signed for."""

comptime MAX_COLUMNS: UInt32 = 500
"""The most columns a terminal has."""

comptime MAX_ROWS: UInt32 = 200
"""The most rows a terminal has."""

comptime MAX_WAITING: Int = 64
"""The most messages of the browser that wait while a keystroke is being written to a host that does not take it: past them the
browser is not read until the write is done."""

comptime MAX_TEXT: Int = 1024
"""The most bytes of a text message read: a first message or a resize is far smaller."""

comptime MAX_INBUF: Int = 2 * MAX_FRAME + 64
"""The most bytes read from the browser that are not yet a message: one message of the largest size and the start of the next."""

comptime _READ_ROUNDS: Int = 256
"""The most messages a step reads from the browser while the shell opens, and in the relay."""

comptime MAX_UNSENT: Int = 2 * MAX_FRAME
"""The most bytes waiting to be written to the browser for the browser to be read: past them the browser is not read (so it is sent
no pong) until it has taken enough of them."""

comptime MAX_CONTROL: Int = 64
"""The most pings and pongs one read of the browser passes over before it returns with nothing."""


# =============================================================================
# What the terminal is started with, and the port of the sessions.
# =============================================================================


trait TerminalSessions:
    """The sessions a terminal runs under, as it asks about them."""

    def touch(mut self, session: String) -> Bool:
        """Pushes out the idle deadline of the session with this key (its digest); whether it lives."""
        ...


struct TerminalStart(Copyable, Movable):
    """What a terminal is started with."""

    var operator: String
    """The operator the session's user is."""
    var session: String
    """The session the terminal runs under: its key, the credential of the tunnel."""
    var csrf: String
    """What the session said about itself when the socket was upgraded: its CSRF token."""
    var host: String
    """The host the browser asked for, as it wrote it."""
    var patience_secs: UInt64
    """How long the first message may take."""

    def __init__(out self, operator: String, session: String, csrf: String, host: String, patience_secs: UInt64):
        self.operator = operator.copy()
        self.session = session.copy()
        self.csrf = csrf.copy()
        self.host = host.copy()
        self.patience_secs = patience_secs


# =============================================================================
# The messages.
# =============================================================================


def size_ok(columns: UInt32, rows: UInt32) -> Bool:
    """Whether `columns` and `rows` are a size a terminal may have."""
    return columns >= 1 and columns <= MAX_COLUMNS and rows >= 1 and rows <= MAX_ROWS


struct Size(Copyable, Equatable, Movable, Writable):
    """A terminal's size."""

    var columns: UInt32
    var rows: UInt32

    def __init__(out self, columns: UInt32, rows: UInt32):
        self.columns = columns
        self.rows = rows

    def __eq__(self, other: Self) -> Bool:
        return self.columns == other.columns and self.rows == other.rows

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.columns, "x", self.rows)


struct Hello(Copyable, Movable):
    """The first message."""

    var csrf: String
    var size: Size

    def __init__(out self, csrf: String, size: Size):
        self.csrf = csrf.copy()
        self.size = size.copy()


def _member(obj: JsonValue, key: String) -> Optional[JsonValue]:
    for i in range(len(obj.obj_keys)):
        if obj.obj_keys[i] == key:
            return Optional[JsonValue](obj.children[i].copy())
    return Optional[JsonValue]()


def _repeats(obj: JsonValue, names: List[String]) -> Bool:
    """Whether the object holds one of `names` as two members, which serde refuses for a struct's field."""
    for n in range(len(names)):
        var seen = 0
        for i in range(len(obj.obj_keys)):
            if obj.obj_keys[i] == names[n]:
                seen += 1
        if seen > 1:
            return True
    return False


def _u32_member(obj: JsonValue, key: String) -> Optional[UInt32]:
    """The member `key` as a `u32`: a whole number from 0 to 4294967295 and nothing else."""
    var found = _member(obj, key)
    if not found:
        return Optional[UInt32]()
    var value = found.take()
    if value.kind != JSON_NUMBER or not value.is_integral_number() or value.text.startswith("-"):
        return Optional[UInt32]()
    try:
        var n = parse_uint64_text(value.text)
        if n > UInt64(4294967295):
            return Optional[UInt32]()
        return Optional[UInt32](UInt32(n))
    except:
        return Optional[UInt32]()


def _string_member(obj: JsonValue, key: String) -> Optional[String]:
    var found = _member(obj, key)
    if not found:
        return Optional[String]()
    var value = found.take()
    if value.kind != JSON_STRING:
        return Optional[String]()
    return Optional[String](value.text.copy())


def _object(text: String) -> Optional[JsonValue]:
    try:
        var value = parse_json_value(text)
        if value.kind != JSON_OBJECT:
            return Optional[JsonValue]()
        return Optional[JsonValue](value^)
    except:
        return Optional[JsonValue]()


def hello_of(text: String) -> Optional[Hello]:
    """The first message `text` is: `{"csrf": string, "cols": u32, "rows": u32}`, or none."""
    var object = _object(text)
    if not object:
        return Optional[Hello]()
    if _repeats(object.value(), ["csrf", "cols", "rows"]):
        return Optional[Hello]()
    var csrf = _string_member(object.value(), "csrf")
    var columns = _u32_member(object.value(), "cols")
    var rows = _u32_member(object.value(), "rows")
    if not csrf or not columns or not rows:
        return Optional[Hello]()
    return Optional[Hello](Hello(csrf.value(), Size(columns.value(), rows.value())))


def resize_of(text: String) -> Optional[Size]:
    """The size a resize message asks for, if `text` is one and the size is in range."""
    var object = _object(text)
    if not object:
        return Optional[Size]()
    if _repeats(object.value(), ["type", "cols", "rows"]):
        return Optional[Size]()
    var kind = _string_member(object.value(), "type")
    var columns = _u32_member(object.value(), "cols")
    var rows = _u32_member(object.value(), "rows")
    if not kind or not columns or not rows:
        return Optional[Size]()
    if kind.value() != "resize" or not size_ok(columns.value(), rows.value()):
        return Optional[Size]()
    return Optional[Size](Size(columns.value(), rows.value()))


def status_text(step: String, login_user: Optional[String]) -> String:
    """A status message, its members in the order serde_json writes them."""
    var text = String('{"type":"status","step":') + json_string(step)
    if login_user:
        text += String(',"login_user":') + json_string(login_user.value())
    return text + "}"


def closed_text(cause: String) -> String:
    """The last message."""
    return String('{"type":"closed","cause":') + json_string(cause) + "}"


# =============================================================================
# What the browser sent.
# =============================================================================


struct Input(Copyable, Movable):
    """What the browser sent, as the terminal reads it."""

    comptime TEXT: Int = 0
    comptime BINARY: Int = 1
    comptime GONE: Int = 2
    """The browser closed, or the connection ended."""
    comptime BAD: Int = 3
    """The browser broke the protocol or sent more than a message may hold."""
    comptime NONE: Int = 4
    """Nothing has arrived."""

    var kind: Int
    var text: String
    var bytes: List[UInt8]

    def __init__(out self, kind: Int, var text: String = String(), var bytes: List[UInt8] = List[UInt8]()):
        self.kind = kind
        self.text = text^
        self.bytes = bytes^


struct Ended(Copyable, Movable, Writable):
    """A step of the opening that ended the terminal: the cause to tell."""

    var cause: String

    def __init__(out self, cause: String):
        self.cause = cause.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.cause)


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


# =============================================================================
# The steps before the tunnel: the pinned keys and the signing.
# =============================================================================


def pinned_keys[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](
    ssh: Optional[Signing[L, R]], tunnels: Optional[Tunnels], caller: Caller, host: String, hosts: E
) raises Ended -> List[String]:
    """The host keys the operator pinned for `host`: `no_pin` when none are, a refusal's token when `caller` may not read them."""
    var keys: HostKeysResponse
    try:
        keys = ssh_host_keys(ssh, tunnels, caller, HostKeysRequest(host.copy()), hosts)
    except refused:
        raise Ended(refusal_token(refused.number))
    if keys.state == "no_pin":
        raise Ended("no_pin")
    return keys.fingerprints.copy()


struct Signed(Movable):
    """The certificate of the terminal's key, the key, and the account the certificate logs in as."""

    var key: TerminalKey
    var certificate: Certificate
    var login_user: String

    def __init__(out self, var key: TerminalKey, var certificate: Certificate, var login_user: String):
        self.key = key^
        self.certificate = certificate^
        self.login_user = login_user^


def terminal_key[L: Ledger, R: RandomSource](mut ssh: Optional[Signing[L, R]]) raises Ended -> TerminalKey:
    """The terminal's key: 32 bytes of the coordinator's random source make an Ed25519 key."""
    if not ssh:
        raise Ended("not_configured")
    var seed = List[UInt8](length=32, fill=0)
    if not ssh.value().random.fill(seed):
        raise Ended("error")
    var array = Array[UInt8, 32](fill=UInt8(0))
    for i in range(32):
        array[i] = seed[i]
    return key_from_seed(array)


def sign[
    L: Ledger, R: RandomSource, E: EnrolledHosts
](mut ssh: Optional[Signing[L, R]], caller: Caller, host: String, hosts: E) raises Ended -> Signed:
    """Makes the terminal's key and has its certificate signed for `host`: the certificate, with the ledger's serial, and the login
    user."""
    var key = terminal_key(ssh)
    # A key that cannot be written is no key: the signing refuses it (`bad_key`).
    var request = SignUserCertRequest(key.public_line(), String(REASON), host.copy())
    var signed: String
    var login_user: String
    try:
        var answer = ssh_sign_user_cert(ssh, caller, request, hosts)
        signed = answer.certificate.copy()
        login_user = answer.login_user.copy()
    except refused:
        raise Ended(refusal_token(refused.number))
    try:
        return Signed(key^, parse_certificate(signed), login_user^)
    except:
        raise Ended("error")


# =============================================================================
# The terminal.
# =============================================================================


struct Terminal[B: PollStream & Deinitable](Movable):
    """The terminal of one upgraded connection."""

    comptime HELLO: Int = 0
    """Waiting for the first message."""
    comptime OPENING: Int = 1
    """The tunnel is open and the SSH client is logging in."""
    comptime RELAY: Int = 2
    """The shell is open."""
    comptime FINISH: Int = 3
    """Ended: the browser is told, the tunnel is let go of."""
    comptime DONE: Int = 4

    comptime END_EXIT: Int = 0
    comptime END_GONE: Int = 1
    comptime END_BROWSER: Int = 2
    comptime END_BAD: Int = 3
    comptime NO_END: Int = -1
    """What `_typing` answers when the relay goes on: the browser has nothing more this round, or the round's reads are used up."""

    var browser: Self.B
    var start: TerminalStart
    var phase: Int
    var began: UInt64
    var inbuf: List[UInt8]
    var stream_ended: Bool
    var outq: List[UInt8]
    var out_at: Int
    var write_failed: Bool
    var browser_closed: Bool
    var cause: Optional[String]
    var client: Optional[SshClient]
    var bridge: Optional[Bridge]
    var login_user: String
    var early: List[UInt8]
    var pending_in: List[UInt8]
    var pending_at: Int
    var waiting: List[Input]

    def __init__(out self, var browser: Self.B, var start: TerminalStart, now: UInt64):
        """A terminal for `browser`, a connection that speaks WebSocket from its first byte, started at `now` (monotonic seconds)."""
        self.browser = browser^
        self.start = start^
        self.phase = Self.HELLO
        self.began = now
        self.inbuf = List[UInt8]()
        self.stream_ended = False
        self.outq = List[UInt8]()
        self.out_at = 0
        self.write_failed = False
        self.browser_closed = False
        self.cause = Optional[String]()
        self.client = Optional[SshClient]()
        self.bridge = Optional[Bridge]()
        self.login_user = String()
        self.early = List[UInt8]()
        self.pending_in = List[UInt8]()
        self.pending_at = 0
        self.waiting = List[Input]()

    def is_done(self) -> Bool:
        """Whether the terminal has ended and let go of the browser and the tunnel."""
        return self.phase == Self.DONE

    def told(self) -> Optional[String]:
        """The cause the browser was (or will be) told, once the terminal ended; none when the browser left and there is nobody to tell."""
        return self.cause.copy()

    # ---- the browser's side ----

    def _flush(mut self):
        """Writes as much of what is queued as the browser takes; a browser that cannot be written to is gone."""
        while self.out_at < len(self.outq) and not self.write_failed:
            try:
                var put = self.browser.try_write(Span(self.outq)[self.out_at :])
                if put == 0:
                    break
                self.out_at += put
            except:
                self.write_failed = True
        if self.write_failed or self.out_at >= len(self.outq):
            self.outq = List[UInt8]()
            self.out_at = 0

    def _queue(mut self, frame: List[UInt8]):
        if self.write_failed:
            return
        for i in range(len(frame)):
            self.outq.append(frame[i])

    def _text(mut self, text: String):
        self._queue(encode_text(Span(text.as_bytes())))

    def _output(mut self, bytes: List[UInt8]):
        """The host's output as binary messages of at most `MAX_FRAME` bytes."""
        var at = 0
        while at < len(bytes):
            var n = min(MAX_FRAME, len(bytes) - at)
            self._queue(encode_frame(WS_OP_BINARY, Span(bytes)[at : at + n]))
            at += n

    def _poll_input(mut self) -> Input:
        """The next message of the browser that is not a ping or a pong (pings are answered), if a whole one has arrived. Nothing while
        more than `MAX_UNSENT` bytes wait to be written to the browser, or once `MAX_CONTROL` pings and pongs were passed over."""
        var control = 0
        while True:
            if len(self.outq) - self.out_at > MAX_UNSENT or control >= MAX_CONTROL:
                return Input(Input.NONE)
            var decoded = decode_message(Span(self.inbuf), MAX_FRAME)
            if decoded.state == WS_DECODE_FRAME:
                var rest = List[UInt8](capacity=len(self.inbuf) - decoded.consumed)
                for i in range(decoded.consumed, len(self.inbuf)):
                    rest.append(self.inbuf[i])
                self.inbuf = rest^
                var kind = decoded.message.kind
                if kind == WS_OP_TEXT:
                    if decoded.message.text.byte_length() <= MAX_TEXT:
                        return Input(Input.TEXT, decoded.message.text.copy())
                    return Input(Input.BAD)
                if kind == WS_OP_BINARY:
                    return Input(Input.BINARY, String(), decoded.message.payload.copy())
                if kind == WS_OP_PING:
                    # A browser that is gone has nothing to be answered.
                    self._queue(encode_pong(Span(decoded.message.payload)))
                    control += 1
                    continue
                if kind == WS_OP_CLOSE:
                    return Input(Input.GONE)
                # A pong is passed over.
                control += 1
                continue
            if decoded.state != WS_DECODE_NEED_MORE:
                return Input(Input.BAD)
            if self.stream_ended:
                return Input(Input.GONE)
            try:
                var got = self.browser.try_read(self.inbuf, MAX_INBUF)
                if got == POLL_WOULD_BLOCK:
                    return Input(Input.NONE)
                if got == 0:
                    self.stream_ended = True
            except:
                self.stream_ended = True

    # ---- the end ----

    def _finish(mut self, cause: Optional[String]):
        """Ends the terminal with `cause` to tell (none: the browser is gone): the last message and the close frame are queued, and the
        SSH client says goodbye to the host."""
        if self.phase >= Self.FINISH:
            return
        self.phase = Self.FINISH
        self.cause = cause.copy()
        if cause:
            self._text(closed_text(cause.value()))
        self._queue(encode_close_code(1000))
        if self.client:
            try:
                self.client.value().close()
            except:
                pass

    def _connection_cause(self) -> String:
        """What a connection that broke is told as: the tunnel's own cause, when it said one."""
        if self.bridge and self.bridge.value().cause:
            return self.bridge.value().cause.value()
        return String("error")

    def _open_failed(mut self, error: OpenError):
        if error == OpenError.HOST_KEY:
            self._finish(Optional[String]("host_key_mismatch"))
        elif error == OpenError.AUTH:
            self._finish(Optional[String]("auth_refused"))
        elif error == OpenError.SHELL:
            self._finish(Optional[String]("shell_refused"))
        else:
            self._finish(Optional[String](self._connection_cause()))

    # ---- the steps ----

    def step[
        L: Ledger, R: RandomSource, E: EnrolledHosts, S: TerminalSessions
    ](
        mut self,
        mut ssh: Optional[Signing[L, R]],
        mut tunnels: Optional[Tunnels],
        hosts: E,
        mut sessions: S,
        now: UInt64,
    ) -> Bool:
        """One round of the terminal at `now` (monotonic seconds): what it can do without waiting. Whether it is still running."""
        if self.phase == Self.DONE:
            return False
        self._flush()
        if self.phase == Self.HELLO:
            self._hello(ssh, tunnels, hosts, sessions, now)
        elif self.phase == Self.OPENING:
            self._opening(tunnels)
        elif self.phase == Self.RELAY:
            self._relay(sessions, tunnels)
        if self.phase == Self.FINISH:
            self._finishing(tunnels)
        self._flush()
        if self.phase == Self.FINISH and not self.browser_closed and self.out_at >= len(self.outq):
            self.browser.close()
            self.browser_closed = True
        return self.phase != Self.DONE

    def _hello[
        L: Ledger, R: RandomSource, E: EnrolledHosts, S: TerminalSessions
    ](
        mut self,
        mut ssh: Optional[Signing[L, R]],
        mut tunnels: Optional[Tunnels],
        hosts: E,
        mut sessions: S,
        now: UInt64,
    ):
        var input = self._poll_input()
        if input.kind == Input.NONE:
            if now >= self.began + self.start.patience_secs:
                self._finish(Optional[String]("bad_request"))
            return
        if input.kind != Input.TEXT:
            self._finish(Optional[String]("bad_request"))
            return
        var hello = hello_of(input.text)
        if not hello:
            self._finish(Optional[String]("bad_request"))
            return
        if not constant_time_eq_n(self.start.csrf.as_bytes(), hello.value().csrf.as_bytes()) or not size_ok(
            hello.value().size.columns, hello.value().size.rows
        ):
            self._finish(Optional[String]("bad_request"))
            return
        self._begin(ssh, tunnels, hosts, sessions, now, hello.value().size)

    def _begin[
        L: Ledger, R: RandomSource, E: EnrolledHosts, S: TerminalSessions
    ](
        mut self,
        mut ssh: Optional[Signing[L, R]],
        mut tunnels: Optional[Tunnels],
        hosts: E,
        mut sessions: S,
        now: UInt64,
        size: Size,
    ):
        """What follows a good first message: the session is touched, the pinned keys read, the certificate signed and the tunnel
        opened; the first failure ends the terminal with its cause."""
        # A session that ended while the socket opened gets no terminal; one that lives is in use.
        if not sessions.touch(self.start.session):
            self._finish(Optional[String]("token_revoked"))
            return
        var caller: Caller
        try:
            caller = Caller.of_operator(Operator.named(TokenName.parse(self.start.operator)))
        except:
            self._finish(Optional[String]("forbidden"))
            return
        var pinned: List[String]
        try:
            pinned = pinned_keys(ssh, tunnels, caller, self.start.host, hosts)
        except ended:
            self._finish(Optional[String](ended.cause))
            return
        # A browser that is gone is noticed when the shell is waited for.
        self._text(status_text("signing", Optional[String]()))
        var signed: Signed
        try:
            signed = sign(ssh, caller, self.start.host, hosts)
        except ended:
            self._finish(Optional[String](ended.cause))
            return
        self._text(status_text("connecting", Optional[String]()))
        var id: UInt64
        try:
            id = ssh_tunnel_open_as(
                ssh,
                tunnels,
                caller,
                Credential.session(self.start.session),
                Optional[TunnelFrame](open_frame(self.start.host, signed.certificate.spec().serial)),
                hosts,
                now,
            )
        except refused:
            self._finish(Optional[String](refusal_token(refused.number)))
            return
        self.bridge = Optional[Bridge](Bridge(id))
        self.login_user = signed.login_user.copy()
        try:
            self.client = Optional[SshClient](
                SshClient(
                    String(CLIENT_ID),
                    pinned^,
                    ShellLogin(signed.login_user, signed.key.seed(), signed.certificate),
                    size.columns,
                    size.rows,
                    ClientRandom.draw(),
                )
            )
        except:
            self._finish(Optional[String]("error"))
            return
        self.phase = Self.OPENING

    def _opening(mut self, mut tunnels: Optional[Tunnels]):
        """The login: the client and the tunnel trade bytes until the shell is open, the host refuses, or the browser leaves."""
        var broke = Optional[OpenError]()
        try:
            self.bridge.value().pump_down(self.client.value(), tunnels.value())
            self.early.extend(self.client.value().output())
        except e:
            broke = Optional[OpenError](open_error_of(e.refusal))
        if broke:
            self._open_failed(broke.value())
            return
        if len(self.early) > MAX_EARLY:
            self._open_failed(OpenError.CONNECTION)
            return
        if self.client.value().is_open():
            self._text(status_text("opened", Optional[String](self.login_user.copy())))
            var early = List[UInt8]()
            swap(early, self.early)
            self._output(early)
            self.phase = Self.RELAY
            return
        if self.client.value().shell_ended() or self.bridge.value().down_ended:
            self._open_failed(OpenError.CONNECTION)
            return
        self.bridge.value().pump_up(self.client.value(), tunnels.value())
        # Nothing is listening for what the browser types before the shell is open.
        for _ in range(_READ_ROUNDS):
            var input = self._poll_input()
            if input.kind == Input.BAD:
                self._finish(Optional[String]("bad_request"))
                return
            if input.kind == Input.GONE:
                self._finish(Optional[String]())
                return
            if input.kind == Input.NONE:
                return

    def _typing[S: TerminalSessions](mut self, mut sessions: S) -> Int:
        """Carries what the browser sent to the shell: a keystroke is written as far as the host's window takes it and the browser is
        read meanwhile (up to `MAX_WAITING` messages, kept in order for after the write), so a browser that leaves or breaks the protocol
        ends the relay at once. The way the relay ended, if the browser ended it, else `NO_END`."""
        for _ in range(_READ_ROUNDS):
            if self.pending_at < len(self.pending_in):
                var took = len(self.pending_in) - self.pending_at
                try:
                    took = self.client.value().send(Span(self.pending_in)[self.pending_at :])
                except:
                    # A connection that is gone is told by the shell's output, which ends.
                    pass
                self.pending_at += took
                if self.pending_at < len(self.pending_in):
                    if len(self.waiting) >= MAX_WAITING:
                        return Self.NO_END
                    var more = self._poll_input()
                    if more.kind == Input.TEXT or more.kind == Input.BINARY:
                        self.waiting.append(more^)
                        continue
                    if more.kind == Input.BAD:
                        return Self.END_BAD
                    if more.kind == Input.GONE:
                        return Self.END_BROWSER
                    return Self.NO_END
                self.pending_in = List[UInt8]()
                self.pending_at = 0
                continue
            var input: Input
            if len(self.waiting) > 0:
                input = self.waiting.pop(0)
            else:
                input = self._poll_input()
            if input.kind == Input.NONE:
                return Self.NO_END
            if input.kind == Input.BINARY:
                # What is typed is a use of the session: it does not idle out under a terminal that is in use.
                _ = sessions.touch(self.start.session)
                self.pending_in = input.bytes.copy()
                self.pending_at = 0
            elif input.kind == Input.TEXT:
                var size = resize_of(input.text)
                if not size:
                    return Self.END_BAD
                try:
                    self.client.value().resize(size.value().columns, size.value().rows)
                except:
                    # A connection that is gone is told by the shell's output, which ends.
                    pass
            elif input.kind == Input.BAD:
                return Self.END_BAD
            else:
                return Self.END_BROWSER
        return Self.NO_END

    def _relay[S: TerminalSessions](mut self, mut sessions: S, mut tunnels: Optional[Tunnels]):
        """The open shell: keystrokes go in, output comes out, until either end ends."""
        if self.write_failed:
            self._relayed(Self.END_BROWSER)
            return
        var broke = False
        try:
            self.bridge.value().pump_down(self.client.value(), tunnels.value())
        except:
            broke = True
        var end = self._typing(sessions)
        if end != Self.NO_END:
            self._relayed(end)
            return
        # What the host said is taken when the browser has taken what was queued before it, so the SSH window is what holds a host back
        # from a browser that reads slowly; the end is looked at once everything the client held was taken.
        if self.out_at >= len(self.outq):
            try:
                var said = self.client.value().output()
                self._output(said)
            except:
                broke = True
            if self.client.value().shell_ended():
                self._relayed(Self.END_EXIT)
                return
            if broke or self.bridge.value().down_ended:
                self._relayed(Self.END_GONE)
                return
        self.bridge.value().pump_up(self.client.value(), tunnels.value())

    def _relayed(mut self, end: Int):
        """The relay ended: the cause to tell."""
        if end == Self.END_EXIT:
            self._finish(Optional[String]("exit"))
        elif end == Self.END_GONE:
            self._finish(Optional[String](self._connection_cause()))
        elif end == Self.END_BROWSER:
            self._finish(Optional[String]())
        else:
            self._finish(Optional[String]("bad_request"))

    def _finishing(mut self, mut tunnels: Optional[Tunnels]):
        """After the end: the tunnel is sent what the client still had to say and then the end of the client's stream (which ends the
        tunnel `eof`), and what the tunnel still answers is taken until it is forgotten. Then the terminal is done."""
        var gone = True
        if self.bridge:
            ref bridge = self.bridge.value()
            if tunnels:
                ref book = tunnels.value()
                if not bridge.up_ended:
                    if self.client:
                        bridge.pump_up(self.client.value(), book)
                    if bridge.drained():
                        _ = bridge.end_up(book)
                while True:
                    if not book.take(bridge.id):
                        break
                gone = book.find(bridge.id) < 0
        if gone and self.browser_closed:
            self.client = Optional[SshClient]()
            self.phase = Self.DONE

