# =============================================================================
# ssh_testing_sshd.mojo -- a scripted sshd for the tests of the terminal: the server side of the SSH komira's client speaks.
# =============================================================================
#
# The port of the `Sshd` of crates/hostkeeper-coordinator/src/ssh_host_tests.rs, which is a `russh` server on a loopback socket. komira
# has no importable SSH server (its client's tests hold one inside a test file), so this one is written here from komira's `crypto`
# primitives, after the server of komira's `ssh_client/tests/test_scripted_server.mojo`: it computes the exchange hash and the keys
# itself (RFC 8731, RFC 4253 section 7.2) from its own X25519 secret and host key, reads the client's packets (in clear, then under
# AES-256-GCM) and writes its own. No cryptographic primitive is written here.
#
# It is a step function over one end of an in-memory pair (`DuplexConn`): `Sshd.step` reads what has arrived, does what the protocol asks
# next and writes its answers, without waiting. The host the tunnel dials is the other end of the pair.
#
# It takes a certificate only when the test's CA signed it, it is a user certificate, it is valid at the time it judges by and its
# principal is `hk-host-<host id>` (komira checks the certificate's own signature when it reads it); it answers a pty and a shell, and
# then echoes what it is typed, tells a window change (`winch <cols>x<rows>`), ends the shell on `exit`, writes to standard error on
# `err`, and writes 40,000 bytes on `big`. `Behavior` makes it refuse each step, greet before the shell's reply, flood, or stop reading.
#
# Differences from the Rust server: it does not check the signature of the login over the session id (komira's own tests pin what the
# client signs); a host that "reads no input" is a flag the test sets and clears (`deaf`), not a watched value; its host key is the
# Ed25519 key of seed 9 (or the seed the test gives), and its window for input is 4 KiB while deaf.
# =============================================================================

from crypto import AesGcm256, ed25519_pubkey_from_seed, ed25519_sign, sha256, x25519, x25519_base_mult
from encoding import base64_encode
from ssh_keys import CERTIFICATE_TYPE, CertificateKind, fingerprint, parse_certificate

from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_coordinator_ssh.ssh_cert import openssh_name

comptime HOST_SEED: UInt8 = 9
"""The seed of the host's key (all its bytes): always the same, so a test can pin it."""

comptime SERVER_SECRET: UInt8 = 0x33
comptime SERVER_CHANNEL: UInt32 = 7
comptime CIPHER_STEM: StaticString = "aes256-gcm"
comptime DEAF_WINDOW: UInt32 = 4096
comptime _BIG: Int = 40_000


struct Behavior(Copyable, Movable):
    """How the host behaves."""

    var trusts_ca: Bool
    """Whether the host trusts the CA that signed the terminal's certificate."""
    var refuse_pty: Bool
    """Whether the pty request is refused."""
    var refuse_shell: Bool
    """Whether the shell request is refused."""
    var close_on_shell: Bool
    """Whether the channel is closed in answer to the shell request."""
    var greets: Bool
    """Whether the shell prints `welcome` before it answers the request."""
    var speaks_after: Bool
    """Whether the shell prints `later` after it answered the request, unasked."""
    var refuse_channel: Bool
    """Whether the channel is refused when it is opened."""
    var floods: Bool
    """Whether the shell sends 128 KiB of output before it answers the request, and never answers."""
    var holds_input: Bool
    """Whether the host's window for input is 4 KiB and it reads no input until `Sshd.deaf` is cleared."""

    def __init__(out self):
        """A host that does everything the terminal asks."""
        self.trusts_ca = True
        self.refuse_pty = False
        self.refuse_shell = False
        self.close_on_shell = False
        self.greets = True
        self.speaks_after = False
        self.refuse_channel = False
        self.floods = False
        self.holds_input = False


struct Seen(Copyable, Movable):
    """What the host's sshd saw: a certificate login (user, serial, key id, whether it was accepted) or the pty request (terminal type,
    columns, rows)."""

    var is_login: Bool
    var user: String
    var serial: UInt64
    var key_id: String
    var accepted: Bool
    var term: String
    var columns: UInt32
    var rows: UInt32

    def __init__(out self):
        self.is_login = False
        self.user = String()
        self.serial = 0
        self.key_id = String()
        self.accepted = False
        self.term = String()
        self.columns = 0
        self.rows = 0

    @staticmethod
    def login(user: String, serial: UInt64, key_id: String, accepted: Bool) -> Seen:
        var seen = Seen()
        seen.is_login = True
        seen.user = user.copy()
        seen.serial = serial
        seen.key_id = key_id.copy()
        seen.accepted = accepted
        return seen^

    @staticmethod
    def pty(term: String, columns: UInt32, rows: UInt32) -> Seen:
        var seen = Seen()
        seen.term = term.copy()
        seen.columns = columns
        seen.rows = rows
        return seen^


def put_u32(mut out: List[UInt8], n: UInt32):
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))


def put_bytes(mut out: List[UInt8], bytes: Span[UInt8, _]):
    for b in bytes:
        out.append(b)


def put_string(mut out: List[UInt8], bytes: Span[UInt8, _]):
    put_u32(out, UInt32(len(bytes)))
    put_bytes(out, bytes)


def put_text(mut out: List[UInt8], text: String):
    put_string(out, text.as_bytes())


def read_u32(bytes: Span[UInt8, _], at: Int) -> UInt32:
    return (
        (UInt32(bytes[at]) << 24) | (UInt32(bytes[at + 1]) << 16) | (UInt32(bytes[at + 2]) << 8) | UInt32(bytes[at + 3])
    )


def _message(kind: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(kind)
    return out^


def _channel_message(kind: UInt8) -> List[UInt8]:
    """A channel message to the client's channel, which is 0."""
    var out = _message(kind)
    put_u32(out, 0)
    return out^


def _array_list[n: Int](a: Array[UInt8, n]) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(n):
        out.append(a[i])
    return out^


def _plain_packet(payload: Span[UInt8, _]) -> List[UInt8]:
    """A packet in clear with the fewest padding bytes, at least 4, to a multiple of 8."""
    var padding = 8 - ((5 + len(payload)) % 8)
    if padding < 4:
        padding += 8
    var out = List[UInt8]()
    put_u32(out, UInt32(1 + len(payload) + padding))
    out.append(UInt8(padding))
    put_bytes(out, payload)
    for _ in range(padding):
        out.append(0)
    return out^


def _kexinit() -> List[UInt8]:
    """OpenSSH's choices with the client's among them; MACs it ignores."""
    var out = _message(20)
    for i in range(16):
        out.append(UInt8(0xC0 + i))
    var cipher = String("aes128-ctr,", openssh_name(CIPHER_STEM))
    var names: List[String] = [
        "curve25519-sha256", "ssh-ed25519", cipher, cipher, "hmac-sha2-256", "hmac-sha2-256", "none", "none", "", "",
    ]
    for ref name in names:
        put_text(out, name)
    out.append(0)
    put_u32(out, 0)
    return out^


struct _Direction(Movable):
    """AES-256-GCM one way, as RFC 5647 section 7.1 has it."""

    var aes: AesGcm256
    var fixed: Array[UInt8, 4]
    var counter: UInt64

    def __init__(out self, key: Array[UInt8, 32], iv: Array[UInt8, 32]):
        self.aes = AesGcm256(key)
        self.fixed = Array[UInt8, 4](fill=UInt8(0))
        for i in range(4):
            self.fixed[i] = iv[i]
        self.counter = 0
        for i in range(4, 12):
            self.counter = (self.counter << 8) | UInt64(iv[i])

    def nonce(mut self) -> Array[UInt8, 12]:
        var n = Array[UInt8, 12](fill=UInt8(0))
        for i in range(4):
            n[i] = self.fixed[i]
        for i in range(8):
            n[4 + i] = UInt8((self.counter >> UInt64(56 - 8 * i)) & 0xFF)
        self.counter += 1
        return n^


def _hash_key(shared_mpint: List[UInt8], h: List[UInt8], letter: String) -> Array[UInt8, 32]:
    var data = List[UInt8]()
    put_bytes(data, Span(shared_mpint))
    put_bytes(data, Span(h))
    put_bytes(data, letter.as_bytes())
    put_bytes(data, Span(h))
    return sha256(Span(data))


def host_blob(seed: UInt8 = HOST_SEED) -> List[UInt8]:
    """The blob of the public key of the host, whose seed has every byte `seed`."""
    var host_seed = Array[UInt8, 32](fill=seed)
    var out = List[UInt8]()
    try:
        put_text(out, "ssh-ed25519")
        put_string(out, Span(_array_list(ed25519_pubkey_from_seed(Span(host_seed)))))
    except:
        pass
    return out^


def host_fingerprint(seed: UInt8 = HOST_SEED) -> String:
    """The `SHA256:` fingerprint of the host's key, as a pin holds it."""
    return fingerprint(Span(host_blob(seed)))


struct Sshd(Movable):
    """The scripted sshd of one connection, stepped over the host's end of an in-memory pair."""

    comptime IDENT: Int = 0
    comptime KEXINIT: Int = 1
    comptime ECDH: Int = 2
    comptime NEWKEYS: Int = 3
    comptime SERVICE: Int = 4
    comptime AUTH: Int = 5
    comptime CHANNEL: Int = 6
    comptime PTY: Int = 7
    comptime SHELL_REQUEST: Int = 8
    comptime SHELL: Int = 9
    comptime DEAD: Int = 10

    var behavior: Behavior
    var host_id: String
    var ca_blob: List[UInt8]
    """The blob of the public key of the CA the host trusts."""
    var now: UInt64
    """The time the host judges a certificate's validity by."""
    var seen: List[Seen]
    var deaf: Bool
    """While set (and the behavior holds input), the host reads nothing after the shell is open."""
    var phase: Int
    var pending: List[UInt8]
    var out: List[UInt8]
    var out_at: Int
    var client_id: List[UInt8]
    var client_kexinit: List[UInt8]
    var kexinit: List[UInt8]
    var host_seed: Array[UInt8, 32]
    var host_key: List[UInt8]
    var session_id: List[UInt8]
    var incoming: _Direction
    var outgoing: _Direction
    var reading_keyed: Bool
    var writing_keyed: Bool
    var client_window: Int
    """How many bytes of output the client's window holds for the host."""

    def __init__(out self, var behavior: Behavior, var host_id: String, var ca_blob: List[UInt8], now: UInt64):
        self.behavior = behavior^
        self.host_id = host_id^
        self.ca_blob = ca_blob^
        self.now = now
        self.seen = List[Seen]()
        self.deaf = self.behavior.holds_input
        self.phase = Self.IDENT
        self.pending = List[UInt8]()
        self.out = List[UInt8]()
        self.out_at = 0
        self.client_id = List[UInt8]()
        self.client_kexinit = List[UInt8]()
        self.kexinit = _kexinit()
        self.host_seed = Array[UInt8, 32](fill=HOST_SEED)
        self.host_key = host_blob()
        self.session_id = List[UInt8]()
        var zero_key = Array[UInt8, 32](fill=UInt8(0))
        self.incoming = _Direction(zero_key, zero_key)
        self.outgoing = _Direction(zero_key, zero_key)
        self.reading_keyed = False
        self.writing_keyed = False
        self.client_window = 2097152
        var hello = List[UInt8](String("SSH-2.0-scripted\r\n").as_bytes())
        put_bytes(hello, Span(_plain_packet(Span(self.kexinit))))
        self.out = hello^

    # ---- the wire ----

    def _send(mut self, payload: Span[UInt8, _]) raises:
        """`payload` as the server's next packet."""
        if not self.writing_keyed:
            put_bytes(self.out, Span(_plain_packet(payload)))
            return
        var padding = 16 - ((1 + len(payload)) % 16)
        if padding < 4:
            padding += 16
        var length = List[UInt8]()
        put_u32(length, UInt32(1 + len(payload) + padding))
        var body = List[UInt8]()
        body.append(UInt8(padding))
        put_bytes(body, payload)
        for _ in range(padding + 16):
            body.append(0)
        self.outgoing.aes.seal_in_place(self.outgoing.nonce(), Span[UInt8](length), Span[UInt8](body))
        put_bytes(self.out, Span(length))
        put_bytes(self.out, Span(body))

    def _drop(mut self, n: Int):
        var rest = List[UInt8]()
        for i in range(n, len(self.pending)):
            rest.append(self.pending[i])
        self.pending = rest^

    def _line(mut self) -> Optional[List[UInt8]]:
        """The next line the client wrote (without its CR LF), if a whole one has arrived."""
        for i in range(len(self.pending)):
            if self.pending[i] == 0x0A:
                var line = List[UInt8]()
                for j in range(i - 1):
                    line.append(self.pending[j])
                self._drop(i + 1)
                return Optional[List[UInt8]](line^)
        return Optional[List[UInt8]]()

    def _packet(mut self) raises -> Optional[List[UInt8]]:
        """The payload of the client's next packet, if a whole one has arrived."""
        if len(self.pending) < 4:
            return Optional[List[UInt8]]()
        var length = Int(read_u32(Span(self.pending), 0))
        var body = List[UInt8]()
        if self.reading_keyed:
            if len(self.pending) < 4 + length + 16:
                return Optional[List[UInt8]]()
            var aad = List[UInt8]()
            for i in range(4):
                aad.append(self.pending[i])
            for i in range(4, 4 + length + 16):
                body.append(self.pending[i])
            self.incoming.aes.open_in_place(self.incoming.nonce(), Span[UInt8](aad), Span[UInt8](body))
            self._drop(4 + length + 16)
        else:
            if len(self.pending) < 4 + length:
                return Optional[List[UInt8]]()
            for i in range(4, 4 + length):
                body.append(self.pending[i])
            self._drop(4 + length)
        var padding = Int(body[0])
        var payload = List[UInt8]()
        for i in range(1, length - padding):
            payload.append(body[i])
        return Optional[List[UInt8]](payload^)

    # ---- the protocol ----

    def _ecdh_reply(mut self, init: List[UInt8]) raises:
        var client_value = List[UInt8]()
        for i in range(5, 37):
            client_value.append(init[i])
        var server_secret = Array[UInt8, 32](fill=SERVER_SECRET)
        var server_value = _array_list(x25519_base_mult(Span(server_secret)))
        var shared = x25519(Span(server_secret), Span(client_value))
        var shared_mpint = List[UInt8]()
        var start = 0
        while shared[start] == 0:
            start += 1
        var lead = (shared[start] & 0x80) != 0
        put_u32(shared_mpint, UInt32(32 - start + (1 if lead else 0)))
        if lead:
            shared_mpint.append(0)
        for i in range(start, 32):
            shared_mpint.append(shared[i])
        var hashed = List[UInt8]()
        put_string(hashed, Span(self.client_id))
        put_text(hashed, "SSH-2.0-scripted")
        put_string(hashed, Span(self.client_kexinit))
        put_string(hashed, Span(self.kexinit))
        put_string(hashed, Span(self.host_key))
        put_string(hashed, Span(client_value))
        put_string(hashed, Span(server_value))
        put_bytes(hashed, Span(shared_mpint))
        var h = _array_list(sha256(Span(hashed)))
        self.session_id = h.copy()
        var signature = _array_list(ed25519_sign(Span(self.host_seed), Span(h)))
        var signature_blob = List[UInt8]()
        put_text(signature_blob, "ssh-ed25519")
        put_string(signature_blob, Span(signature))
        var reply = _message(31)
        put_string(reply, Span(self.host_key))
        put_string(reply, Span(server_value))
        put_string(reply, Span(signature_blob))
        self.incoming = _Direction(_hash_key(shared_mpint, h, "C"), _hash_key(shared_mpint, h, "A"))
        self.outgoing = _Direction(_hash_key(shared_mpint, h, "D"), _hash_key(shared_mpint, h, "B"))
        self._send(Span(reply))
        self._send(Span(_message(21)))
        self.writing_keyed = True

    def _auth(mut self, payload: List[UInt8]) raises:
        """The login: whether the certificate is one the host takes; the answer and what the host saw."""
        var at = 1
        var user_length = Int(read_u32(Span(payload), at))
        var user = String(unsafe_from_utf8=Span(payload)[at + 4 : at + 4 + user_length])
        at += 4 + user_length
        for _ in range(2):
            at += 4 + Int(read_u32(Span(payload), at))
        at += 1
        at += 4 + Int(read_u32(Span(payload), at))
        var blob_length = Int(read_u32(Span(payload), at))
        var blob = List[UInt8]()
        for i in range(at + 4, at + 4 + blob_length):
            blob.append(payload[i])
        var accepted = False
        var serial = UInt64(0)
        var key_id = String()
        try:
            var line = String(CERTIFICATE_TYPE, " ", base64_encode(Span(blob)))
            var certificate = parse_certificate(line)
            var spec = certificate.spec()
            serial = spec.serial
            key_id = spec.key_id.copy()
            var principal_ok = False
            for i in range(len(spec.principals)):
                if spec.principals[i] == "hk-host-" + self.host_id:
                    principal_ok = True
            accepted = (
                self.behavior.trusts_ca
                and certificate.signature_key().blob() == self.ca_blob
                and spec.kind == CertificateKind.USER
                and principal_ok
                and self.now >= spec.valid_after
                and self.now < spec.valid_before
            )
        except:
            accepted = False
        self.seen.append(Seen.login(user, serial, key_id, accepted))
        if accepted:
            self._send(Span(_message(52)))
            self.phase = Self.CHANNEL
        else:
            var failure = _message(51)
            put_text(failure, "publickey")
            failure.append(0)
            self._send(Span(failure))

    def _data(mut self, bytes: Span[UInt8, _]) raises:
        """Output of the shell: data to the client, in packets of at most 16 KiB."""
        var at = 0
        while at < len(bytes):
            var n = min(16 * 1024, len(bytes) - at)
            var message = _channel_message(94)
            put_string(message, bytes[at : at + n])
            self._send(Span(message))
            at += n

    def _exit(mut self) raises:
        var status = _channel_message(98)
        put_text(status, "exit-status")
        status.append(0)
        put_u32(status, 0)
        self._send(Span(status))

    def _open_channel(mut self) raises:
        if self.behavior.refuse_channel:
            var failure = _channel_message(92)
            put_u32(failure, 1)
            put_text(failure, "")
            put_text(failure, "")
            self._send(Span(failure))
            self.phase = Self.DEAD
            return
        var confirmation = _channel_message(91)
        put_u32(confirmation, SERVER_CHANNEL)
        put_u32(confirmation, DEAF_WINDOW if self.behavior.holds_input else UInt32(2097152))
        put_u32(confirmation, 32768)
        self._send(Span(confirmation))
        self.phase = Self.PTY

    def _pty(mut self, payload: List[UInt8]) raises:
        # 1 kind, 4 channel, a string (the request), a boolean, then the terminal type and the size.
        var at = 5
        var request = Int(read_u32(Span(payload), at))
        at += 4 + request + 1
        var term_length = Int(read_u32(Span(payload), at))
        var term = String(unsafe_from_utf8=Span(payload)[at + 4 : at + 4 + term_length])
        at += 4 + term_length
        self.seen.append(Seen.pty(term, read_u32(Span(payload), at), read_u32(Span(payload), at + 4)))
        if self.behavior.refuse_pty:
            self._send(Span(_channel_message(100)))
            self.phase = Self.DEAD
            return
        self._send(Span(_channel_message(99)))
        self.phase = Self.SHELL_REQUEST

    def _shell(mut self) raises:
        if self.behavior.refuse_shell:
            self._send(Span(_channel_message(100)))
            self.phase = Self.DEAD
            return
        if self.behavior.close_on_shell:
            self._send(Span(_channel_message(97)))
            self.phase = Self.DEAD
            return
        if self.behavior.floods:
            var block = List[UInt8](length=16 * 1024, fill=UInt8(ord("x")))
            for _ in range(8):
                self._data(Span(block))
            self.phase = Self.DEAD
            return
        if self.behavior.greets:
            # Output before the reply, as a shell that prints its banner at once does, and a word the client has no use for.
            self._data(String("welcome\r\n").as_bytes())
            self._exit()
        self._send(Span(_channel_message(99)))
        if self.behavior.speaks_after:
            self._data(String("later\r\n").as_bytes())
        self.phase = Self.SHELL

    def _input(mut self, payload: List[UInt8]) raises:
        """The shell's answer to what the client sent."""
        var kind = payload[0]
        if kind == 94:
            var length = Int(read_u32(Span(payload), 5))
            var typed = List[UInt8]()
            for i in range(9, 9 + length):
                typed.append(payload[i])
            var text = String(unsafe_from_utf8=Span(typed))
            if text == "exit\r":
                self._exit()
                self._send(Span(_channel_message(96)))
                self._send(Span(_channel_message(97)))
            elif text == "err\r":
                var message = _channel_message(95)
                put_u32(message, 1)
                put_text(message, "stderr\r\n")
                self._send(Span(message))
            elif text == "big\r":
                var block = List[UInt8](length=_BIG, fill=UInt8(ord("x")))
                self._data(Span(block))
            else:
                self._data(Span(typed))
            # The window is given back as the host reads, so the client goes on.
            var adjust = _channel_message(93)
            put_u32(adjust, UInt32(length))
            self._send(Span(adjust))
        elif kind == 98:
            var request = Int(read_u32(Span(payload), 5))
            var name = String(unsafe_from_utf8=Span(payload)[9 : 9 + request])
            if name == "window-change":
                var at = 9 + request + 1
                var columns = read_u32(Span(payload), at)
                var rows = read_u32(Span(payload), at + 4)
                self._data(String("winch ", columns, "x", rows, "\r\n").as_bytes())
        elif kind == 97:
            self._send(Span(_channel_message(97)))
            self.phase = Self.DEAD

    def _handle(mut self, payload: List[UInt8]) raises:
        if self.phase == Self.KEXINIT:
            self.client_kexinit = payload.copy()
            self.phase = Self.ECDH
        elif self.phase == Self.ECDH:
            self._ecdh_reply(payload)
            self.phase = Self.NEWKEYS
        elif self.phase == Self.NEWKEYS:
            self.reading_keyed = True
            self.phase = Self.SERVICE
        elif self.phase == Self.SERVICE:
            var accept = _message(6)
            put_text(accept, "ssh-userauth")
            self._send(Span(accept))
            self.phase = Self.AUTH
        elif self.phase == Self.AUTH:
            self._auth(payload)
        elif self.phase == Self.CHANNEL:
            self._open_channel()
        elif self.phase == Self.PTY:
            self._pty(payload)
        elif self.phase == Self.SHELL_REQUEST:
            self._shell()
        elif self.phase == Self.SHELL:
            self._input(payload)

    def _round(mut self, mut conn: DuplexConn) raises:
        """Reads what the client sent, answers as far as the protocol goes, and writes what is to be written as far as the
        connection takes it (the connection of a test is a megabyte: a round of writes is at most 64 writes)."""
        if not (self.phase == Self.SHELL and self.deaf):
            _ = conn.try_read(self.pending, 4096)
            if self.phase == Self.IDENT:
                var line = self._line()
                if line:
                    self.client_id = line.take()
                    self.phase = Self.KEXINIT
            while self.phase != Self.IDENT and self.phase != Self.DEAD and not (self.phase == Self.SHELL and self.deaf):
                var packet = self._packet()
                if not packet:
                    break
                self._handle(packet.take())
        for _ in range(64):
            if self.out_at < len(self.out):
                self.out_at += conn.try_write(Span(self.out)[self.out_at :])
        if self.out_at >= len(self.out):
            self.out = List[UInt8]()
            self.out_at = 0

    def step(mut self, mut conn: DuplexConn) -> Bool:
        """One round; whether the host is still up (a host that failed in a round, or was refused what it did, is down)."""
        try:
            self._round(conn)
        except:
            self.phase = Self.DEAD
        return self.phase != Self.DEAD or self.out_at < len(self.out)
