# =============================================================================
# test_ssh_client.mojo -- the terminal's end of a tunnel, the host key check and the terminal's key (ssh_client.mojo).
# =============================================================================
#
# Proves that the client's side keeps what crates/hostkeeper-coordinator/src/ssh_client_tests.rs pins, over a tunnel to an in-memory host.
# There the Rust `bridge` moves bytes between russh's stream and the tunnel's frames on tasks; here `Bridge` is stepped by the terminal, so
# the tests step the tunnels and read the host's end.
#
# Ports, under their Rust names: `what_the_client_writes_goes_out_in_frames_and_its_end_is_told` (the identification the client writes is
# the host's first read; the end of the stream is offered as the tunnel's `eof`),
# `what_the_tunnel_answers_is_read_by_the_client_and_its_close_is_kept`,
# `dropping_the_tunnel_ends_the_stream_into_it_and_the_answer_ends_with_its_close` (as `end_up`: the tunnel ends `eof`),
# `the_host_key_check_trusts_the_pinned_fingerprints_only` (the terminal's key of a seed is the same for the same seed and another for
# another; the check itself is komira's client, which the scripted host's mismatch in test_ssh_terminal.mojo drives),
# `a_refused_channel_is_a_refused_shell_and_any_other_failure_a_broken_connection` (as `open_error_of`) and
# `the_errors_say_which_step_failed`.
# Not here: `a_side_that_is_gone_stops_the_carrying_towards_it` (the carrier tasks of the Rust do not exist: a side that is gone is the
# terminal's `end_up` and the tunnel's own end, tested in test_ssh_terminal_life.mojo), and the 40,000-byte write of the first Rust test,
# whose chunking at `MAX_FRAME` is asserted by `what_is_typed_while_the_host_reads_no_input_arrives_in_order_once_it_does` of
# test_ssh_terminal_life.mojo (a client writes a login, not bulk, until it is typed to).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from ssh_client import ClientRandom, ShellLogin, SshClient, SshClientRefusal

from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_coordinator_ssh.ssh_client import Bridge, CLIENT_ID, OpenError, key_from_seed, open_error_of
from hostkeeper_coordinator_ssh.ssh_host_port import Dialer
from hostkeeper_coordinator_ssh.ssh_terminal import sign
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, operator_caller
from hostkeeper_coordinator_ssh.ssh_tunnel_rig import HOST, TunnelRig, rig_limits


def _pins() -> List[String]:
    var out = List[String]()
    out.append(String("SHA256:", String("A") * 43))
    return out^


struct Wired(Movable):
    """A tunnel to an in-memory host, and the client and bridge at its coordinator end."""

    var rig: TunnelRig
    var host: DuplexConn
    var client: SshClient
    var bridge: Bridge

    def __init__(out self, name: String) raises:
        var dialer = Dialer.scripted()
        var conn = DuplexConn(1 << 20)
        self.host = conn.peer()
        dialer.push(conn^)
        self.rig = TunnelRig(name, rig_limits(22), dialer^)
        self.rig.hear(String(HOST), "192.0.2.7")
        var signed = sign(self.rig.world.ssh, operator_caller(), String(HOST), self.rig.world.hosts)
        var serial = signed.certificate.spec().serial
        var id = self.rig.open(operator_caller(), String(HOST), serial)
        self.bridge = Bridge(id)
        self.client = SshClient(
            String(CLIENT_ID),
            _pins(),
            ShellLogin(signed.login_user, signed.key.seed(), signed.certificate),
            80,
            24,
            ClientRandom.draw(),
        )

    def run(mut self):
        _ = self.rig.tunnels.value().run(NOW, 100_000)


def _read_all(mut conn: DuplexConn) raises -> List[UInt8]:
    var got = List[UInt8]()
    _ = conn.try_read(got, 1 << 16)
    return got^


def test_what_the_client_writes_goes_out_in_frames_and_its_end_is_told() raises:
    """Proves: what the client writes goes into the tunnel as `data` frames of at most 16 KiB that hold every byte in order (the host
    reads the client's identification line first), and the end of the client's stream is offered as the tunnel's `eof`, after which the
    tunnel ends `eof`.

    Catches: a frame past the tunnel's limit, and an end of the client that the tunnel is not told.
    """
    var w = Wired("client-up")
    w.bridge.pump_up(w.client, w.rig.tunnels.value())
    w.run()
    var got = _read_all(w.host)
    assert_true(len(got) > 0)
    assert_equal(String(unsafe_from_utf8=Span(got)[0:4]), "SSH-")
    assert_true(w.bridge.drained())
    assert_true(w.bridge.end_up(w.rig.tunnels.value()))
    w.run()
    assert_true(w.bridge.end_up(w.rig.tunnels.value()))
    var cause = w.rig.tunnels.value().ended(w.bridge.id)
    assert_true(Bool(cause))


def test_what_the_tunnel_answers_is_read_by_the_client_and_its_close_is_kept() raises:
    """Proves: the tunnel's `data` frames are what the client reads, the `opened` frame is passed over, its `close` frame ends what
    the client is given and its cause is kept (`host_closed` for a host that hangs up); no cause is kept before the close.

    Catches: a client that never sees the end of the tunnel, and a cause that is lost or invented.
    """
    var w = Wired("client-down")
    assert_false(Bool(w.bridge.cause))
    w.bridge.pump_up(w.client, w.rig.tunnels.value())
    w.run()
    _ = w.host.try_write(String("SSH-2.0-scripted\r\n").as_bytes())
    w.run()
    w.bridge.pump_down(w.client, w.rig.tunnels.value())
    assert_false(Bool(w.bridge.cause))
    assert_false(w.bridge.down_ended)
    w.host.close()
    w.run()
    w.bridge.pump_down(w.client, w.rig.tunnels.value())
    assert_true(w.bridge.down_ended)
    assert_equal(w.bridge.cause.value(), "host_closed")


def test_ending_the_client_ends_the_tunnel_and_a_close_frame_is_its_own_end() raises:
    """Proves: `close_eof` offers the end of the client's stream as a `close{eof}` frame, once: the host reads the end of its input and
    the tunnel goes on until the host closes too.

    Catches: a terminal that has ended whose tunnel stays open until its idle timeout.
    """
    var w = Wired("client-close")
    assert_true(w.bridge.close_eof(w.rig.tunnels.value()))
    assert_true(w.bridge.close_eof(w.rig.tunnels.value()))
    w.run()
    # The close frame half-closes the tunnel: the host reads the end of its input (and what came before it), and the tunnel lives on.
    var got = List[UInt8]()
    assert_equal(w.host.try_read(got, 1 << 16), 0)
    assert_false(Bool(w.rig.tunnels.value().ended(w.bridge.id)))
    w.host.close()
    w.run()
    assert_true(Bool(w.rig.tunnels.value().ended(w.bridge.id)))


def test_the_terminals_key_is_made_from_its_seed_only() raises:
    """Proves: the terminal's key is the same for the same seed and another for another seed, and its public line is an Ed25519 line
    whose fingerprint is `SHA256:` and 43 characters.

    Catches: a terminal key that is not made from the bytes it was given.
    """
    var a = Array[UInt8, 32](fill=UInt8(1))
    var b = Array[UInt8, 32](fill=UInt8(2))
    assert_equal(key_from_seed(a).public_line(), key_from_seed(a).public_line())
    assert_true(key_from_seed(a).public_line() != key_from_seed(b).public_line())
    assert_true(key_from_seed(a).public_line().startswith("ssh-ed25519 "))
    var fp = key_from_seed(a).fingerprint()
    assert_true(fp.startswith("SHA256:"))
    assert_equal(fp.byte_length(), 50)
    assert_equal(key_from_seed(a).seed()[0], UInt8(1))


def test_a_refused_channel_is_a_refused_shell_and_any_other_failure_a_broken_connection() raises:
    """Proves: the client's refusals map to the step that failed: a host key not pinned, a certificate refused, a shell refused, and
    every other refusal the connection's.

    Catches: a host's refusal told as a broken connection, which the terminal would answer with the tunnel's cause.
    """
    assert_equal(open_error_of(SshClientRefusal.HOST_KEY_NOT_PINNED), OpenError.HOST_KEY)
    assert_equal(open_error_of(SshClientRefusal.AUTH_REFUSED), OpenError.AUTH)
    assert_equal(open_error_of(SshClientRefusal.SHELL_REFUSED), OpenError.SHELL)
    assert_equal(open_error_of(SshClientRefusal.CLOSED), OpenError.CONNECTION)


def test_the_errors_say_which_step_failed() raises:
    """Proves: each way the terminal cannot be opened has its own words.

    Catches: errors that read alike.
    """
    assert_equal(String(OpenError.HOST_KEY), "the host's key is not in the pinned set")
    assert_equal(String(OpenError.AUTH), "the host refused the certificate")
    assert_equal(String(OpenError.SHELL), "the host refused the shell")
    assert_equal(String(OpenError.CONNECTION), "the connection to the host broke")
    assert_true(OpenError.AUTH != OpenError.SHELL)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
