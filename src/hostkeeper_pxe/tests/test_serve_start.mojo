# =============================================================================
# test_serve_start.mojo -- the start of `serve`: each file, socket, drop and read it depends on refuses the start with one line
# that names what is wrong, before anything is served; a start that succeeds says how it runs in its first line, and a stop says
# so in its last.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/start.rs (a_seal_mismatch_refuses_the_start_naming_the_file,
# the_files_read_at_the_start_are_refused_with_their_rule, extra_partitions_and_kernel_parameters_given_twice_refuse_the_start,
# the_token_file_is_held_to_the_secret_file_rule, the_drop_refuses_root_and_a_group_it_cannot_take,
# a_taken_port_or_an_unusable_address_refuses_the_start, the_coordinator_is_read_once_at_the_start,
# a_start_says_how_it_runs_and_a_stop_says_it_stopped, router_mode_binds_no_proxy_socket,
# the_host_ports_stamp_by_the_system_clock), and the Mojo-only checks of the flags' reader, of the shared helpers
# and of a CA file that is not UTF-8.
#
# Where this differs from the Rust: the coordinator's token is not visible to the fake (komira's gRPC dispatch gives a handler
# no request header), so the fake's call count stands for "the token was sent": a coordinator whose certificate does not chain
# to the CA is sent no call at all. The TLS fixtures are staged under tls/ from komira's http_core.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_setup import bind_inet, getsockname_port, inet_loopback_be, listen_socket, socket_tcp_nonblocking
from libc.process_calls import getegid, geteuid

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.seal import Seal
from hostkeeper_pxe.testing import sha256_hex
from hostkeeper_proto.enrollment import PendingEnrollment
from hostkeeper_steps._sys import chmod, join, read_file

from hostkeeper_pxe.serve import ServePorts, serve_with
from hostkeeper_pxe.serve_fake import Coordinator as FakeCoordinator, Fake, pending_request, other_pki, pki
from hostkeeper_pxe.serve_flags import ServeFlags
from hostkeeper_pxe.serve_kit import (
    DAEMON_CONFIG,
    KEY_BLOB,
    NOW,
    TOKEN,
    Client,
    Kit,
    Running,
    a_closed_tcp_port,
    proxy_args,
    refusal,
    refused,
    with_flag,
    write_file,
)
from hostkeeper_pxe.serve_log import Lines, Log
from hostkeeper_pxe.serve_pool import Stop


def extra(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def test_a_seal_mismatch_refuses_the_start_naming_the_file() raises:
    """Proves that a sealed file that differs from its seal by one byte refuses the start, naming the directory, the file and
    both digests. Catches a tampered or stale boot set that is served."""
    var kit = Kit("start-seal")
    var deb = join(kit.dir, "deb/hostkeeper_amd64.deb")
    var bytes = read_file(deb)
    bytes[0] = bytes[0] ^ 1
    write_bytes(deb, Span(bytes))
    var why = refusal(proxy_args(kit))
    var prefix = String(kit.dir, ": deb/hostkeeper_amd64.deb: its SHA-256 is ", sha256_hex(bytes), ", and the seal says ")
    assert_true(why.startswith(prefix), why)
    kit.alive()


def test_the_files_read_at_the_start_are_refused_with_their_rule() raises:
    """Proves that the files read as root are refused, each naming its path and the rule: a daemon config the daemon's parser
    refuses, one the group may write, one that is not UTF-8, one owned by another user than the trusted one; an SSH keys file
    holding a private key; a CA file that is not there. Catches a seed made from a config the daemon would refuse on twenty
    machines, and a private key copied into every seed."""
    var kit = Kit("start-files")
    var config = kit.config.copy()
    write_file(kit.config, "nonsense = 1\n", 0o644)
    var why = refusal(proxy_args(kit))
    assert_true(why.startswith(String(config, ": ")), why)
    assert_true("nonsense" in why, why)
    write_file(kit.config, DAEMON_CONFIG, 0o664)
    assert_equal(refusal(proxy_args(kit)), String(config, ": mode 664 lets the group or others write it"))
    var not_text: List[UInt8] = [UInt8(0xFF), UInt8(0xFE)]
    write_bytes(kit.config, Span(not_text))
    chmod(kit.config, 0o644)
    assert_equal(refusal(proxy_args(kit)), String(config, ": not UTF-8"))
    write_file(kit.config, DAEMON_CONFIG, 0o644)
    var me = geteuid()
    var flags = ServeFlags.parse(proxy_args(kit))
    var lines = Lines()
    var stop = Stop()
    stop.request()
    var failed = False
    try:
        serve_with(flags, me + 1, ServePorts(Log.to_lines(NOW, lines), stop.copy(), None))
    except e:
        failed = True
        assert_equal(String(e), String(config, ": owned by uid ", me, ", not the trusted uid ", me + 1))
    assert_true(failed)
    assert_equal(lines.count(), 0)
    var keys = kit.keys.copy()
    write_file(
        kit.keys,
        "-----BEGIN OPENSSH PRIVATE KEY-----\nAAAA\n-----END OPENSSH PRIVATE KEY-----\n",
        0o644,
    )
    assert_equal(
        refusal(proxy_args(kit)),
        String(keys, ": the SSH keys file holds a private key at line 1; it must hold public keys only"),
    )
    write_file(kit.keys, String("ssh-ed25519 ", KEY_BLOB, " operator@farm\n"), 0o644)
    var missing = join(kit.root, "missing-ca.pem")
    assert_equal(
        refusal(with_flag(proxy_args(kit), "--ca-file", missing)),
        String(missing, ": No such file or directory (os error 2)"),
    )
    kit.alive()


def test_a_ca_file_that_is_not_utf8_refuses_the_start_naming_it() raises:
    """Proves that a `--ca-file` whose bytes are not UTF-8 refuses the start with one line naming the file, and that the
    coordinator is sent no call. Catches a CA read as text without a check of its bytes, which reaches the TLS layer as a
    string that is not one."""
    var kit = Kit("start-ca-utf8")
    var ca = kit.ca.copy()
    var not_text: List[UInt8] = [UInt8(0x2D), UInt8(0x2D), UInt8(0xFF), UInt8(0xFE), UInt8(0x0A)]
    write_bytes(kit.ca, not_text)
    assert_equal(refusal(proxy_args(kit)), String(ca, ": not UTF-8"))
    assert_equal(kit.fake().calls(), 0)
    kit.alive()


def test_extra_partitions_and_kernel_parameters_given_twice_refuse_the_start() raises:
    """Proves that the extra partitions and the kernel parameters are judged as a whole before any file is read or socket
    bound: a GPT label, a mount point or a parameter's name given twice refuses the start with one line naming it, and
    nothing is logged. Catches two partitions the installer cannot both make (one label) or that mount over each other (one
    mount point), and two values of one kernel parameter, served to every machine of the run."""
    var kit = Kit("start-extras")
    assert_equal(
        refusal(proxy_args(kit, extra("--extra-partition", "cache:1GiB:xfs:/a", "--extra-partition", "cache:1GiB:xfs:/b"))),
        "--extra-partition's GPT label cache is given twice",
    )
    assert_equal(
        refusal(proxy_args(kit, extra("--extra-partition", "a:1GiB:xfs:/srv", "--extra-partition", "b:1GiB:ext4:/srv"))),
        "--extra-partition's mount point /srv is given twice",
    )
    assert_equal(
        refusal(
            proxy_args(
                kit, extra("--kernel-parameter", "fuse.enable_uring=1", "--kernel-parameter", "fuse.enable_uring=0")
            )
        ),
        "--kernel-parameter's name fuse.enable_uring is given twice",
    )
    kit.alive()


def test_the_token_file_is_held_to_the_secret_file_rule() raises:
    """Proves that the token file is checked when it is opened, as root, and read after the drop: a file the group or others
    may read is refused at the open, a file too short at the read; neither error shows the token or the path. Catches a token
    readable by every user of the host, and one read before the drop."""
    var kit = Kit("start-token")
    write_file(kit.token, String(TOKEN, "\n"), 0o644)
    assert_equal(refusal(proxy_args(kit)), "--token-file: its mode must be 0600 or 0400")
    write_file(kit.token, "short\n", 0o600)
    assert_equal(
        refusal(proxy_args(kit)), "--token-file: it must hold one token of 32 to 4096 visible ASCII characters"
    )
    kit.alive()


def test_the_drop_refuses_root_and_a_group_it_cannot_take() raises:
    """Proves that the drop refuses root as the user to drop to, and a group the starting user cannot take. Catches a `serve`
    that parses packets as root."""
    var kit = Kit("start-drop")
    assert_equal(
        refusal(with_flag(proxy_args(kit), "--user-id", "0")),
        "--user-id and --group-id must name an unprivileged user and group, not root (0)",
    )
    var other = Int(getegid()) + 1
    if other < 1:
        other = 1
    var why = refusal(with_flag(proxy_args(kit), "--group-id", String(other)))
    assert_true(why.startswith(String("cannot set the group to ", other, ": ")), why)
    kit.alive()


def test_a_taken_port_or_an_unusable_address_refuses_the_start() raises:
    """Proves that a port already taken refuses the start naming the socket and the address, and that an address that names no
    one host, which the menus and seeds would carry, refuses it too. Catches a run that serves nothing on one protocol while
    the others answer, and menus that name 0.0.0.0."""
    var kit = Kit("start-sockets")
    var taken = socket_tcp_nonblocking()
    bind_inet(taken, inet_loopback_be(), UInt16(0))
    listen_socket(taken, 1)
    var address = String("127.0.0.1:", Int(getsockname_port(taken)))
    var why = refusal(with_flag(proxy_args(kit), "--http-listen", address))
    assert_true(why.startswith(String("cannot bind the HTTP socket to ", address, ": ")), why)
    assert_equal(
        refusal(with_flag(proxy_args(kit), "--address", "0.0.0.0")),
        "--address 0.0.0.0: the boot server's address 0.0.0.0 names no one host",
    )
    kit.alive()


def test_the_coordinator_is_read_once_at_the_start() raises:
    """Proves that a coordinator that does not answer at the start refuses it, naming the call; that so does one whose
    certificate does not chain to `--ca-file` (another CA's), which is sent no call; and that a `--reinstall` of a host id no
    record has refuses it. Catches a run started against a wrong address or token that then answers nothing for hours, a
    token sent to a coordinator the CA does not vouch for, and a reinstall that names a host it can never install."""
    var kit = Kit("start-coordinator")
    var end = refused(with_flag(proxy_args(kit), "--coordinator", String("https://127.0.0.1:", a_closed_tcp_port())))
    assert_false(end.ok())
    assert_true(
        end.why().startswith("the coordinator could not be read: Enrollment.ListRecords: Unavailable: "), end.why()
    )
    assert_equal(len(end.lines), 0)
    var stranger_fake = Fake()
    var stranger = FakeCoordinator.start(other_pki(), stranger_fake.copy())
    var ca = read_file(kit.ca)
    assert_equal(len(ca), len(kit.pki.ca.as_bytes()))
    var why = refusal(with_flag(proxy_args(kit), "--coordinator", stranger.endpoint()))
    assert_true(why.startswith("the coordinator could not be read: Enrollment.ListRecords: "), why)
    assert_equal(stranger_fake.calls(), 0)
    assert_equal(
        refusal(proxy_args(kit, extra("--reinstall", "nobody-1"))),
        "--reinstall nobody-1: no inventory record has that host id",
    )
    kit.alive()
    stranger.alive()


def test_a_start_says_how_it_runs_and_a_stop_says_it_stopped() raises:
    """Proves that a run that starts says, in its first line, the mode, the user and group it dropped to, the address it
    answers as, the release and platforms of its boot sets and where each socket is bound; then a line for a platform of the
    seal it does not serve, one for each `--reinstall`, and what the coordinator holds; that the coordinator is read twice at
    the start, once for each of its two lists; that `--interface lo` binds every socket to that interface; and that the stop
    is the last line. Catches a start that does not say which boot sets it serves, or as whom it runs."""
    var kit = Kit("start-lines")
    var seal_path = join(kit.dir, "seal.json")
    var seal = Seal.parse(String(unsafe_from_utf8=Span(read_file(seal_path))))
    var x86 = seal.platforms.sets[seal.platforms.index("linux-x86_64")].copy()
    seal.platforms.insert("macos-arm64", x86^)
    write_file(seal_path, seal.to_json(), 0o644)
    var requests = List[PendingEnrollment]()
    requests.append(pending_request("r-1", "old-1"))
    kit.fake().set_pending(requests^)
    var run = Running(proxy_args(kit, extra("--reinstall", "new-1", "--interface", "lo")))
    var dhcp = run.dhcp
    var proxy = run.proxy.value()
    var tftp = run.tftp
    var http = run.http
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    var uid = geteuid()
    var gid = getegid()
    assert_equal(len(end.lines), 5)
    assert_equal(
        end.lines[0],
        String(
            NOW,
            " started in proxy mode as uid ",
            uid,
            " gid ",
            gid,
            ", answering as 127.0.0.1: the boot sets of hostkeeper 1.2.3 for linux-x86_64 and linux-arm64; DHCP ",
            dhcp,
            ", proxyDHCP ",
            proxy,
            ", TFTP ",
            tftp,
            ", HTTP ",
            http,
        ),
    )
    assert_equal(
        end.lines[1],
        String(NOW, " the seal names the platform \"macos-arm64\", which this release does not serve: it is not served"),
    )
    assert_equal(
        end.lines[2],
        String(NOW, " --reinstall new-1: its record is installed even while a host or a pending request holds it"),
    )
    assert_equal(
        end.lines[3],
        String(NOW, " the coordinator holds 2 records and 1 pending requests; 1 MACs are in the answer set"),
    )
    assert_equal(end.lines[4], String(NOW, " stopped"))
    assert_equal(kit.fake().calls(), 2)
    kit.alive()


def test_router_mode_binds_no_proxy_socket() raises:
    """Proves that router mode binds no proxyDHCP socket, and says so. Catches a router-mode run that holds UDP 4011."""
    var kit = Kit("start-router")
    var sink = Client()
    var run = Running(kit.args("router", sink.local()))
    assert_false(Bool(run.proxy))
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    assert_true("started in router mode" in end.lines[0], end.lines[0])
    assert_true(", proxyDHCP not bound," in end.lines[0], end.lines[0])
    kit.alive()


def test_the_host_ports_stamp_by_the_system_clock() raises:
    """Proves that the host's ports stamp the log by the system clock, which is past the first release of network install.
    Catches a log stamped with a fixed or zero time on a host."""
    var ports = ServePorts.host_ports(None)
    assert_true(ports.log.stamp() > 1_788_220_800)
    assert_true(ports.host)
    ports.log.line("a line of the host ports' test")


def test_the_flags_reader_takes_each_flag_and_refuses_what_it_cannot_read() raises:
    """Proves that `ServeFlags.parse` gives the defaults of the flags a command line omits, reads `--name=value`, and refuses
    an unknown flag, a missing value, a missing required flag and a value that is not one, each with one line. Catches a flag
    read with another's default."""
    var kit = Kit("start-flags")
    var minimal = List[String]()
    for part in proxy_args(kit):
        minimal.append(part)
    var without = List[String]()
    var skip = 0
    for i in range(len(minimal)):
        if skip > 0:
            skip -= 1
            continue
        if minimal[i] == "--dhcp-listen" or minimal[i] == "--proxy-listen" or minimal[i] == "--tftp-listen" or minimal[i] == "--http-listen" or minimal[i] == "--dhcp-reply-to" or minimal[i] == "--tftp-timeout-ms":
            skip = 1
            continue
        without.append(minimal[i])
    var given = without.copy()
    given.append("--tftp-timeout-ms=7")
    given.append("--notify-systemd")
    var flags = ServeFlags.parse(given)
    assert_equal(flags.tftp_timeout_ms, 7)
    assert_true(flags.notify_systemd)
    var defaults = ServeFlags.parse(without)
    assert_equal(String(defaults.dhcp_listen), "0.0.0.0:67")
    assert_equal(String(defaults.proxy_listen), "0.0.0.0:4011")
    assert_equal(String(defaults.tftp_listen), "0.0.0.0:69")
    assert_equal(String(defaults.http_listen), "0.0.0.0:80")
    assert_equal(String(defaults.dhcp_reply_to), "255.255.255.255:68")
    assert_equal(defaults.tftp_timeout_ms, 1000)
    var bad_lines = List[List[String]]()
    var nonsense = without.copy()
    nonsense.append("--nonsense")
    nonsense.append("1")
    bad_lines.append(nonsense^)
    var no_value = without.copy()
    no_value.append("--http-listen")
    bad_lines.append(no_value^)
    bad_lines.append(with_flag(without, "--mode", "both"))
    var no_timeout = without.copy()
    no_timeout.append("--tftp-timeout-ms")
    no_timeout.append("0")
    bad_lines.append(no_timeout^)
    bad_lines.append(with_flag(without, "--user-id", "-1"))
    var nowhere = without.copy()
    nowhere.append("--http-listen")
    nowhere.append("nowhere")
    bad_lines.append(nowhere^)
    var stray = without.copy()
    stray.append("stray")
    bad_lines.append(stray^)
    for i in range(len(bad_lines)):
        var refused_it = False
        try:
            _ = ServeFlags.parse(bad_lines[i])
        except why:
            refused_it = True
            assert_true(String(why).byte_length() > 0)
        assert_true(refused_it, String("line ", i))
    var missing = False
    try:
        _ = ServeFlags.parse(extra("--mode", "proxy"))
    except why:
        missing = String(why) == (
            "the following required arguments were not provided: --address <ADDRESS> --coordinator <COORDINATOR>"
            " --ca-file <CA_FILE> --token-file <TOKEN_FILE> --dir <DIR> --daemon-config <DAEMON_CONFIG>"
            " --ssh-authorized-keys <SSH_AUTHORIZED_KEYS> --user-id <USER_ID> --group-id <GROUP_ID>"
        )
    assert_true(missing)
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
