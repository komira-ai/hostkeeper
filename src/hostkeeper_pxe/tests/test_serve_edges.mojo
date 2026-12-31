# =============================================================================
# test_serve_edges.mojo -- the edges of a run: a menu whose platform has no boot set, a seed refused once its record changed, a
# DHCP port already taken, a keys file that is not there, the program's own `serve`, a send or a transfer socket that fails, and
# a `HEAD` of a seed.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/edges.rs (a_menu_for_a_platform_with_no_boot_set_boots_the_local_disk,
# a_seed_whose_record_changed_since_its_menu_is_refused, a_taken_dhcp_port_or_a_missing_keys_file_refuses_the_start,
# the_program_runs_serve, a_send_or_a_transfer_socket_that_fails_is_logged, a_head_of_a_seed_is_not_its_fetch); the host's stop
# at SIGTERM is in test_serve_host_stop.mojo, which holds that one test because the signal's flag lasts for the process.
#
# Where this differs from the Rust: `the_program_runs_serve` runs the program's own `main_with` (the Rust's `cli::main`) with
# the command line's flags after the verb and no program name, and then the verb over a serve (`Stopped`) that runs with ports
# whose stop is already requested and whose log is a buffer, where the Rust has no test of a serve that stops well.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.udp_socket import Ipv4Address, UdpEndpoint

from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import LOCAL_DISK_MENU
from hostkeeper_proto.enrollment import InventoryRecord
from hostkeeper_steps._sys import join
from libc.process_calls import geteuid

from hostkeeper_pxe.cli import Serve, main_with
from hostkeeper_pxe.cli_kit import run_with
from hostkeeper_pxe.hook_kit import FakeSystemctl, Unreached
from hostkeeper_pxe.hook_host import Host
from hostkeeper_pxe.serve import ServePorts, serve_with
from hostkeeper_pxe.serve_flags import ServeFlags
from hostkeeper_pxe.serve_text import Why
from hostkeeper_pxe.serve_fake import inventory_record
from hostkeeper_pxe.serve_kit import (
    ENROLLED,
    NOW,
    RECORDED,
    Client,
    Kit,
    Running,
    dhcp,
    flag_at,
    http,
    proxy_args,
    refused,
    rrq,
    tftp_read,
    with_flag,
)
from hostkeeper_pxe.serve_log import Lines, Log
from hostkeeper_pxe.serve_pool import Stop


def one(text: String) -> List[String]:
    var out = List[String]()
    out.append(text)
    return out^


def one2(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    out.append(second.copy())
    return out^


def bytes_equal(a: List[UInt8], b: String) -> Bool:
    var other = b.as_bytes()
    if len(a) != len(other):
        return False
    for i in range(len(a)):
        if a[i] != other[i]:
            return False
    return True


def test_a_menu_for_a_platform_with_no_boot_set_boots_the_local_disk() raises:
    """Proves that in proxy mode a record with no platform installs the platform GRUB states, and that when that platform has
    no boot set here, the menu is the local-disk one, and the log says so. Catches an install menu that names a kernel and an
    ISO this server does not hold."""
    var kit = Kit("edges-no-set", [LinuxPlatform.X86_64])
    var run = Running(proxy_args(kit))
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/arm64/", RECORDED))
    assert_true(menu.ok)
    assert_true(bytes_equal(menu.file, LOCAL_DISK_MENU))
    assert_equal(
        run.wait("menu grub/hostkeeper/arm64/"),
        String(NOW, " menu grub/hostkeeper/arm64/", RECORDED, ": local disk: linux-arm64 has no boot set here"),
    )
    var malformed = tftp_read(run.tftp, "/grub/hostkeeper/x86_64/not-a-mac")
    assert_true(malformed.ok)
    assert_true(bytes_equal(malformed.file, LOCAL_DISK_MENU))
    assert_equal(
        run.wait("not-a-mac"),
        String(
            NOW, " menu grub/hostkeeper/x86_64/not-a-mac: local disk: the menu path's MAC is not well-formed"
        ),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_a_seed_whose_record_changed_since_its_menu_is_refused() raises:
    """Proves that a machine given its install menu whose record became enrolled before the seed's first fetch is refused the
    seed (the read at the fetch is fresh), and the log names the reason, and that a seed file that is not `user-data` or
    `meta-data` is not served. Catches a seed served from a menu's stale answer, which would install a machine that was
    approved meanwhile."""
    var kit = Kit("edges-seed-changed")
    var run = Running(proxy_args(kit))
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    _ = run.wait("install linux-x86_64 as host new-1")
    assert_equal(http(run.http, "GET", String("/seed/", RECORDED, "/vendor-data")).status, 404)
    var records = List[InventoryRecord]()
    records.append(inventory_record("new-1", one(RECORDED), True))
    records.append(inventory_record("old-1", one(ENROLLED), True))
    kit.fake().set_records(records^)
    assert_equal(http(run.http, "GET", String("/seed/", RECORDED, "/user-data")).status, 404)
    assert_equal(
        run.wait("is no longer in the answer set"),
        String(
            NOW,
            " seed seed/",
            RECORDED,
            "/user-data: refused: ",
            RECORDED,
            " is no longer in the answer set as host new-1: the record of host new-1: a host is enrolled against it",
        ),
    )
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_a_taken_dhcp_port_or_a_missing_keys_file_refuses_the_start() raises:
    """Proves that a DHCP port another socket holds, and an SSH keys file that is not there, refuse the start with the line
    that names them. Catches a start that serves without its DHCP socket, or with no keys for the installed system's
    operator account."""
    var kit = Kit("edges-refusals")
    var reply_to = Client().local()
    var taken = Client()
    var port = String(taken.local())
    var end = refused(with_flag(kit.args("proxy", reply_to), "--dhcp-listen", port))
    assert_true(end.why().startswith(String("cannot bind the DHCP socket to ", port, ": ")), end.why())
    assert_equal(len(end.lines), 0)
    assert_false(taken.waiting(), "the socket that holds the port lives until the start was refused")
    var missing = join(kit.root, "no-keys")
    var keys = refused(with_flag(kit.args("proxy", reply_to), "--ssh-authorized-keys", missing))
    assert_equal(keys.why(), String(missing, ": No such file or directory (os error 2)"))
    kit.alive()


struct Stopped(Serve, Copyable, Movable):
    """A serve over ports whose stop is requested and whose log is a buffer: the run starts, serves nothing and stops."""

    var stop: Stop
    var lines: Lines

    def __init__(out self, stop: Stop, lines: Lines):
        self.stop = stop.copy()
        self.lines = lines.copy()

    def serve(self, flags: ServeFlags) raises Why:
        serve_with(flags, geteuid(), ServePorts(Log.to_lines(NOW, self.lines), self.stop.copy(), None))


def test_the_program_runs_serve() raises:
    """Proves that the program's own `serve` runs with the host's ports: a daemon config that is not there is refused with
    exit status 1 and the line `pxe serve: <why>` before any socket is bound; and that, over ports whose stop is requested, a
    `serve` that starts stops with exit status 0 and three lines of its log, and a flag it does not have exits 2 without
    starting. Catches a program whose `serve` verb is not wired to the run."""
    var kit = Kit("edges-main")
    var args = kit.args("router", Client().local())
    var missing = join(kit.root, "missing.toml")
    args[flag_at(args, "--daemon-config")] = missing
    var line = one("serve")
    line.extend(args.copy())
    var out = String()
    var err = String()
    assert_equal(main_with(line, None, out, err), 1)
    assert_equal(out, "")
    assert_true(err.startswith(String("pxe serve: ", missing, ": ")), err)
    var stop = Stop()
    stop.request()
    var lines = Lines()
    var good = one("serve")
    good.extend(kit.args("router", Client().local()))
    var host = Host[FakeSystemctl, Unreached](geteuid(), FakeSystemctl(), Unreached())
    var ran = run_with(good, Stopped(stop, lines), host)
    assert_equal(ran.status, 0, String(ran))
    assert_equal(ran.err, "")
    assert_equal(lines.count(), 3)
    var unknown = run_with(one2("serve", "--nonsense"), Stopped(stop, lines), host)
    assert_equal(unknown.status, 2)
    assert_true("unexpected argument '--nonsense' found" in unknown.err, unknown.err)
    assert_equal(lines.count(), 3)
    kit.alive()


def test_a_send_or_a_transfer_socket_that_fails_is_logged() raises:
    """Proves that a proxy offer that cannot be sent (`--dhcp-reply-to` is an address a loopback socket cannot send to) is
    logged with the address, and the run goes on, and that a TFTP transfer whose socket cannot be bound at `--address` (an
    address of no interface here) is logged, and nothing is sent to the reader. Catches an offer that silently goes nowhere,
    and a TFTP read that waits for ever on a server that could not answer it."""
    var kit = Kit("edges-send")
    var unreachable = UdpEndpoint(Ipv4Address(192, 0, 2, 1), 68)
    var run = Running(kit.args("proxy", unreachable))
    var firmware = Client()
    firmware.send_to(dhcp(1, RECORDED, Optional[String]("PXEClient"), Optional[Int](7), None), run.dhcp)
    var line = run.wait("could not be sent")
    assert_true(line.startswith(String(NOW, " dhcp: the answer to ", unreachable, " could not be sent: ")), line)
    var end = run^.stop()
    assert_true(end.ok(), end.why())

    var args = with_flag(kit.args("proxy", Client().local()), "--address", "192.0.2.10")
    var second = Running(args)
    var reader = Client()
    reader.send_to(rrq("grub/grub.cfg"), second.tftp)
    var failed = second.wait("no transfer socket")
    assert_true(
        failed.startswith(String(NOW, " tftp ", reader.local(), ": no transfer socket at 192.0.2.10:0: ")), failed
    )
    var stopped = second^.stop()
    assert_true(stopped.ok(), stopped.why())
    assert_false(reader.waiting())
    kit.alive()


def test_a_head_of_a_seed_is_not_its_fetch() raises:
    """Proves that a `HEAD` of a seed answers its size and is not its fetch: the MAC stays in the answer set, and its next
    DISCOVER still gets the offer; the `GET` that follows is the fetch. Catches a probe of a seed (`curl -I`) that takes the
    machine out of the answer set before its installer has the seed."""
    var kit = Kit("edges-head-seed")
    var firmware = Client()
    var run = Running(kit.args("proxy", firmware.local()))
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    _ = run.wait("install linux-x86_64 as host new-1")
    var head = http(run.http, "HEAD", String("/seed/", RECORDED, "/meta-data"))
    assert_equal(head.status, 200)
    assert_true("Content-Length: 30" in head.head, head.head)
    assert_equal(len(head.body), 0)
    firmware.send_to(dhcp(1, RECORDED, Optional[String]("PXEClient"), Optional[Int](7), None), run.dhcp)
    assert_true(
        run.wait(String("DHCPDISCOVER from ", RECORDED)).endswith(
            "proxy offer sent, boot file hostkeeper/shimx64.efi (linux-x86_64)"
        )
    )
    var get = http(run.http, "GET", String("/seed/", RECORDED, "/meta-data"))
    assert_true(bytes_equal(get.body, "instance-id: hostkeeper-new-1\n"))
    _ = run.wait("its install started")
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    var count = 0
    for line in end.lines:
        if "its install started" in line:
            count += 1
    assert_equal(count, 1)
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
