# =============================================================================
# ssh_client.mojo -- the SSH client of the UI's terminal, over the in-process end of a tunnel.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_client.rs (docs/design/ssh-through-coordinator.md, section 13). Three parts.
# `Bridge` carries the frames of a tunnel (`ssh_tunnel.mojo`) to and from the SSH client: whatever the client writes goes out as `data`
# frames of at most `MAX_FRAME` bytes, whatever the tunnel answers is given to the client, and the cause of the tunnel's `close` frame,
# when one arrives, is kept for the terminal to tell. The SSH itself is komira's `ssh_client` (a client that does no I/O: the bridge
# carries its bytes): the host's key must be one the operator pinned (its `SHA256:` fingerprint is in the set, the form `ssh-keygen -l`
# prints and `ssh_cert.fingerprint` makes), checked by the client before any credential is sent; then the operator's certificate logs
# in as the login user, and a pty and a shell are requested. `TerminalKey` is the terminal's key: an Ed25519 key made from bytes the
# caller drew, held in memory and in no file, no log and no message.
#
# The client does not trust what the host sends past the host key: a refusal of the login or of the shell is an error with its own
# name (`OpenError`), and the terminal tells it as such.
#
# Differences from the Rust code:
# - No `russh`: komira's client speaks one key exchange, one cipher and `ssh-ed25519` host keys. A pin of another key type is never
#   matched, and a host whose key is of another type is refused `NO_HOST_KEY_TYPE`, which is the connection's (`OpenError.CONNECTION`).
#   A host certificate is not reduced to the key it holds (komira does not read one).
# - No tasks, no duplex pipe and no watch channel: `Bridge.pump_up` and `Bridge.pump_down` are called by the terminal's step. The
#   end of the client's stream, which the Rust makes by dropping the tunnel (the tunnel then sees its client's stream end, `eof`), is
#   `Bridge.end_up`, which offers the end of the stream to the tunnel.
# - The mapping of a failure to an `OpenError` is the table of `open_error_of` over komira's refusals: the host key not pinned is the
#   host key's, the certificate refused is the login's, a refused channel, pty or shell is the shell's, and every other refusal is the
#   connection's. (russh's `ChannelOpenFailure` is the shell's too: komira says it `SHELL_REFUSED`.)
# =============================================================================

from crypto.zeroize import zeroize_inline_array
from ssh_client import SshClient, SshClientError, SshClientRefusal
from ssh_keys import Ed25519PrivateKey

from hostkeeper_coordinator_ssh.ssh_tunnel import MAX_FRAME, Tunnels, close_frame, data_frame

comptime CLIENT_ID: StaticString = "hostkeeper-coordinator"
"""The software part of the identification the client sends (`SSH-2.0-hostkeeper-coordinator`): the name of the product and no version,
so a host's log does not say which build it was."""

comptime MAX_EARLY: Int = 64 * 1024
"""The most bytes of output the host may send before it answers the shell request: a shell's banner is a few lines, and a host that sends
more without answering is not held in memory for it."""


struct OpenError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the terminal could not be opened; it writes the words of the Rust error."""

    var _kind: Int

    comptime HOST_KEY = OpenError(0)
    """The host's key is not one the operator pinned: nothing was sent past the key exchange."""
    comptime AUTH = OpenError(1)
    """The host refused the certificate."""
    comptime SHELL = OpenError(2)
    """The host refused the channel, the pty or the shell."""
    comptime CONNECTION = OpenError(3)
    """The connection broke before the host answered."""

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == 0:
            writer.write("the host's key is not in the pinned set")
        elif self._kind == 1:
            writer.write("the host refused the certificate")
        elif self._kind == 2:
            writer.write("the host refused the shell")
        else:
            writer.write("the connection to the host broke")


def open_error_of(refusal: SshClientRefusal) -> OpenError:
    """The step that failed, from the refusal of the client that stopped."""
    if refusal == SshClientRefusal.HOST_KEY_NOT_PINNED:
        return OpenError.HOST_KEY
    if refusal == SshClientRefusal.AUTH_REFUSED:
        return OpenError.AUTH
    if refusal == SshClientRefusal.SHELL_REFUSED:
        return OpenError.SHELL
    return OpenError.CONNECTION


struct TerminalKey(Movable):
    """The terminal's key: the Ed25519 key a seed makes. The seed is zeroed when the key is dropped."""

    var _seed: Array[UInt8, 32]

    def __init__(out self, seed: Array[UInt8, 32]):
        self._seed = seed.copy()

    def __deinit__(deinit self):
        zeroize_inline_array(self._seed)

    def seed(self) -> Array[UInt8, 32]:
        """A copy of the seed, for the login that signs with it."""
        return self._seed.copy()

    def public_line(self) -> String:
        """The public key in `authorized_keys` syntax, with no comment. A key that cannot be written is no key: the text is empty, and
        the signing refuses it (`bad_key`)."""
        try:
            return Ed25519PrivateKey(self._seed).public_key().line()
        except:
            return String()

    def fingerprint(self) -> String:
        """The `SHA256:` fingerprint of the public key (empty for a key that cannot be written)."""
        try:
            return Ed25519PrivateKey(self._seed).public_key().fingerprint()
        except:
            return String()


def key_from_seed(seed: Array[UInt8, 32]) -> TerminalKey:
    """The terminal's key: the Ed25519 key `seed` makes."""
    return TerminalKey(seed)


struct Bridge(Movable):
    """The terminal's end of a tunnel: the bytes the client writes, waiting to go out in frames, and what the tunnel said last."""

    var id: UInt64
    """The tunnel."""
    var up: List[UInt8]
    """What the client wrote and the tunnel did not take yet, and how much of it the tunnel took."""
    var up_at: Int
    var cause: Optional[String]
    """The cause of the tunnel's `close` frame, once it arrived."""
    var down_ended: Bool
    """The tunnel's `close` frame arrived: the client is given no more bytes."""
    var up_ended: Bool
    """The end of the client's stream was taken by the tunnel."""

    def __init__(out self, id: UInt64):
        self.id = id
        self.up = List[UInt8]()
        self.up_at = 0
        self.cause = Optional[String]()
        self.down_ended = False
        self.up_ended = False

    def pump_up(mut self, mut client: SshClient, mut tunnels: Tunnels):
        """Offers what the client wrote to the tunnel as `data` frames of at most `MAX_FRAME` bytes, in order, as far as the tunnel takes
        them; the client is asked for more only when everything it wrote before was taken."""
        if self.up_at >= len(self.up):
            self.up = client.outgoing()
            self.up_at = 0
        while self.up_at < len(self.up):
            var n = min(MAX_FRAME, len(self.up) - self.up_at)
            var piece = List[UInt8](capacity=n)
            for i in range(n):
                piece.append(self.up[self.up_at + i])
            if not tunnels.offer_frame(self.id, data_frame(piece)):
                return
            self.up_at += n

    def drained(self) -> Bool:
        """Whether the tunnel took everything the client wrote so far."""
        return self.up_at >= len(self.up)

    def pump_down(mut self, mut client: SshClient, mut tunnels: Tunnels) raises SshClientError:
        """Takes the frames the tunnel answers: `data` is given to the client, `close` is kept as the cause and ends what the client is
        given, and the rest (the `opened` frame) is passed over. Raises what the client refuses."""
        while True:
            var frame = tunnels.take(self.id)
            if not frame:
                return
            var f = frame.take()
            if f._oneof0_case == 2:
                if not self.down_ended:
                    client.receive(Span(f.data.value()))
            elif f._oneof0_case == 3:
                self.cause = Optional[String](f.close.value().cause.copy())
                self.down_ended = True

    def end_up(mut self, mut tunnels: Tunnels) -> Bool:
        """Offers the end of the client's stream to the tunnel (which ends `eof`); whether the tunnel took it, now or before."""
        if not self.up_ended and tunnels.offer_end(self.id):
            self.up_ended = True
        return self.up_ended

    def close_eof(mut self, mut tunnels: Tunnels) -> Bool:
        """Offers a `close{eof}` frame, the end of the client's stream as the tunnel's client writes it when it closes its half."""
        if not self.up_ended and tunnels.offer_frame(self.id, close_frame("eof")):
            self.up_ended = True
        return self.up_ended
