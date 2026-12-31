# =============================================================================
# test_serve_http.mojo -- HTTP, end to end: every sealed file at `/` and its name, the fixed `grub.cfg` and the menus under
# `/grub/`, by `GET` and `HEAD` only; everything else refused.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/http.rs (every_sealed_file_is_served_whole_by_get_and_sized_by_head,
# the_size_of_a_file_is_spelt_as_grub_reads_it, every_other_request_is_refused, grub_cfg_and_the_menus_are_served_by_http), and
# the Mojo-only checks of the connection: a keep-alive connection serves requests one after the other, a request the server
# cannot read is answered 400, and a request that does not arrive by its deadline ends the connection.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_io import try_io_accept
from async_rt.reactor.socket_setup import (
    bind_inet,
    close_fd,
    getsockname_port,
    listen_socket,
    socket_tcp_nonblocking,
    wait_readable,
)
from clock import ManualClock
from libc.udp_socket import Ipv4Address, UdpEndpoint

from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import GRUB_CFG, LOCAL_DISK_MENU

from hostkeeper_pxe.serve_kit import (
    ENROLLED,
    GUARD_MS,
    ISO_BYTES,
    NOW,
    SHIM_BYTES,
    Client,
    Kit,
    Running,
    content,
    header,
    http,
    iso_name,
    proxy_args,
)
from hostkeeper_pxe.serve_http import HEAD_ENDED, HEAD_REFUSED, MAX_HEAD, REQUEST_MS, Connection, read_head
from hostkeeper_pxe.serve_pool import Stop
from hostkeeper_pxe.serve_sys import recv_some, send_some, tcp_connect


def bytes_equal(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def text_equal(a: List[UInt8], b: String) -> Bool:
    return bytes_equal(a, List[UInt8](b.as_bytes()))


def test_every_sealed_file_is_served_whole_by_get_and_sized_by_head() raises:
    """Proves that a GET of each sealed file is its exact bytes, with its Content-Length: the kernel, the initrd, the deb, the
    shim and GRUB of each platform, and the ISO, larger than one chunk, streamed whole; that a HEAD gives the same
    Content-Length and no body; and that each request is logged. Catches a file cut at a chunk, a body of another file, and a
    HEAD that sends the ISO."""
    var kit = Kit("http-files")
    var run = Running(proxy_args(kit))
    for platform in LinuxPlatform.ALL():
        var arch = platform.deb_arch()
        var efi = String("x64")
        if platform == LinuxPlatform.ARM64:
            efi = String("aa64")
        var paths: List[String] = [
            String("/vmlinuz-", platform),
            String("/initrd-", platform),
            String("/deb/hostkeeper_", arch, ".deb"),
            String("/hostkeeper/shim", efi, ".efi"),
            String("/hostkeeper/grub", efi, ".efi"),
            String("/", iso_name(platform)),
        ]
        var parts: List[String] = ["kernel", "initrd", "deb", "shim", "grub", "iso"]
        var lengths: List[Int] = [200, 400, 300, SHIM_BYTES, 700, ISO_BYTES]
        for i in range(6):
            var path = paths[i]
            var got = http(run.http, "GET", path)
            assert_equal(got.status, 200, path)
            var length = header(got.head, "content-length")
            assert_true(Bool(length) and length.value() == String(lengths[i]), path)
            assert_true(bytes_equal(got.body, content(platform, parts[i], lengths[i])), path)
            var line = run.wait(String(": GET ", path, ": "))
            assert_true(line.startswith(String(NOW, " http 127.0.0.1:")), line)
            assert_true(line.endswith(String(": GET ", path, ": 200")), line)
    var iso = String("/", iso_name(LinuxPlatform.X86_64))
    var head = http(run.http, "HEAD", iso)
    assert_equal(head.status, 200)
    var length = header(head.head, "content-length")
    assert_true(Bool(length) and length.value() == String(ISO_BYTES))
    assert_equal(len(head.body), 0)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_the_size_of_a_file_is_spelt_as_grub_reads_it() raises:
    """Proves that the header names of an answer are in title case, as GRUB's HTTP client reads them: it matches
    `Content-Length: ` byte for byte, and a GRUB that finds none loads no kernel ("out of memory"). Catches a server whose
    answers spell `content-length` in lower case, which a browser or curl reads and GRUB does not."""
    var kit = Kit("http-grub-headers")
    var run = Running(proxy_args(kit))
    var got = http(run.http, "GET", "/vmlinuz-linux-x86_64")
    assert_equal(got.status, 200)
    var lines = got.head.split("\r\n")
    var found = False
    for i in range(1, len(lines)):
        var line = String(lines[i])
        if line == "Content-Length: 200":
            found = True
        var colon = line.find(":").or_else(-1)
        assert_true(colon > 0, line)
        var name = String(line[byte=:colon])
        for word in name.split("-"):
            var first = String(word).as_bytes()[0]
            assert_true(first >= 65 and first <= 90, String("every header name is in title case: ", name))
    assert_true(found, got.head)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_every_other_request_is_refused() raises:
    """Proves that every method but GET and HEAD is answered 405 with `Allow: GET, HEAD`, and that an unknown path, the seal
    itself (in the directory, but not a sealed file), a path with a query, and `/` are answered 404. Catches an HTTP server
    that accepts a write, serves a file of the directory that was not sealed, or reads a query as part of a name."""
    var kit = Kit("http-refused")
    var run = Running(proxy_args(kit))
    for method in ["POST", "PUT", "DELETE"]:
        var got = http(run.http, method, "/vmlinuz-linux-x86_64")
        assert_equal(got.status, 405, method)
        var allow = header(got.head, "allow")
        assert_true(Bool(allow) and allow.value() == "GET, HEAD", method)
        assert_equal(len(got.body), 0)
        assert_true(run.wait(String(": ", method, " ")).endswith(": 405"), method)
    for path in [
        "/missing", "/seal.json", "/vmlinuz-linux-x86_64?x=1", "/", "/seed/not-a-mac/user-data"
    ]:
        var got = http(run.http, "GET", path)
        assert_equal(got.status, 404, path)
        assert_equal(len(got.body), 0, path)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_grub_cfg_and_the_menus_are_served_by_http() raises:
    """Proves that the fixed `grub.cfg` and a MAC's menu are served by HTTP too, at the paths GRUB reads them by TFTP, for a
    GRUB that UEFI HTTP boot loaded. Catches an HTTP-booted GRUB that finds no `grub.cfg`."""
    var kit = Kit("http-grub")
    var run = Running(proxy_args(kit))
    var cfg = http(run.http, "GET", "/grub/grub.cfg")
    assert_equal(cfg.status, 200)
    assert_true(text_equal(cfg.body, "configfile ${prefix}/hostkeeper/${grub_cpu}/${net_default_mac}\n"))
    assert_true(text_equal(cfg.body, GRUB_CFG))
    var menu = http(run.http, "GET", String("/grub/hostkeeper/arm64/", ENROLLED))
    assert_equal(menu.status, 200)
    assert_true(text_equal(menu.body, LOCAL_DISK_MENU))
    _ = run.wait(String("menu grub/hostkeeper/arm64/", ENROLLED, ": local disk"))
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def raw(run_http: UdpEndpoint, request: String) raises -> String:
    """What the server answers to `request` written as it is on a connection of its own, until it closes the connection."""
    var fd = tcp_connect(Int(run_http.address.bits), Int(run_http.port))
    assert_true(fd >= 0)
    var bytes = List[UInt8](request.as_bytes())
    var sent = 0
    while sent < len(bytes):
        var n = send_some(fd, Span(bytes)[sent:])
        assert_true(n > 0)
        sent += n
    var answer = List[UInt8]()
    while True:
        if not wait_readable(fd, -1, GUARD_MS):
            break
        var got = recv_some(fd, 65536)
        if got[1] == 11 or got[1] == 4:
            continue
        if got[1] != 0 or len(got[0]) == 0:
            break
        answer.extend(got[0].copy())
    close_fd(fd)
    return String(unsafe_from_utf8=Span(answer))


def test_a_connection_serves_requests_one_after_the_other_and_a_bad_request_is_answered_400() raises:
    """Proves that a connection kept open serves a GET and then a HEAD, that `Connection: close` ends it, and that a request
    line that is not `METHOD target HTTP/1.x`, a target that does not start with `/`, a header with no colon and a chunked
    body are each answered 400 and end the connection. Catches a server that hangs a connection on the second request or
    answers a malformed request as a file."""
    var kit = Kit("http-connection")
    var run = Running(proxy_args(kit))
    var two = raw(
        run.http,
        String(
            "GET /vmlinuz-linux-x86_64 HTTP/1.1\r\nHost: boot\r\n\r\n",
            "HEAD /initrd-linux-x86_64 HTTP/1.1\r\nHost: boot\r\nConnection: close\r\n\r\n",
        ),
    )
    assert_true(two.startswith("HTTP/1.1 200 OK\r\nContent-Length: 200\r\n"), two)
    assert_true("HTTP/1.1 200 OK\r\nContent-Length: 400\r\n" in two, two)
    for bad in [
        "NONSENSE\r\n\r\n",
        "GET nothing HTTP/1.1\r\n\r\n",
        "GET / HTTP/2.0\r\n\r\n",
        "GET / HTTP/1.1\r\nno colon here\r\n\r\n",
        "GET / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n",
        "GET / HTTP/1.1\r\nContent-Length: x\r\n\r\n",
    ]:
        var answer = raw(run.http, bad)
        assert_true(answer.startswith("HTTP/1.1 400 Bad Request\r\n"), String(bad, " -> ", answer))
    var body = raw(
        run.http,
        "POST /x HTTP/1.1\r\nContent-Length: 5\r\nConnection: close\r\n\r\nabcde",
    )
    assert_true(body.startswith("HTTP/1.1 405 Method Not Allowed\r\n"), body)
    var old = raw(run.http, "GET /vmlinuz-linux-x86_64 HTTP/1.0\r\n\r\n")
    assert_true(old.startswith("HTTP/1.1 200 OK\r\n"), old)
    assert_true("Connection: close" in old, old)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def loopback_pair() raises -> Tuple[Int32, Int32]:
    """A connected TCP pair on 127.0.0.1, at a port the kernel chose: the client's socket and the server's."""
    var listener = socket_tcp_nonblocking()
    bind_inet(listener, (UInt32(1) << 24) | UInt32(127), 0)
    listen_socket(listener, 1)
    var port = Int(getsockname_port(listener))
    var client = tcp_connect(Int(Ipv4Address(127, 0, 0, 1).bits), port)
    assert_true(client >= 0)
    assert_true(wait_readable(listener, -1, GUARD_MS))
    var accepted = try_io_accept(listener)
    assert_true(accepted.is_ready())
    close_fd(listener)
    return (client, Int32(accepted.value()))


def send_text(fd: Int32, text: String) raises:
    var bytes = List[UInt8](text.as_bytes())
    var sent = 0
    while sent < len(bytes):
        var n = send_some(fd, Span(bytes)[sent:])
        assert_true(n > 0)
        sent += n


def test_a_request_that_does_not_arrive_by_its_deadline_ends_the_connection() raises:
    """Proves that a whole request head is read while the clock is before the request's deadline, and that once the clock
    reaches the deadline the reader ends the connection without another wait, though part of a head is waiting on it. Catches a client that sends a byte at a time (each within `IDLE_MS`) holding a worker of the
    fixed lane without end, which would let a few such clients take every worker from DHCP, TFTP and HTTP."""
    var clock = ManualClock(1_000)
    var deadline = UInt64(1_000) + UInt64(REQUEST_MS) * 1_000_000
    var stop = Stop()
    var pair = loopback_pair()
    var conn = Connection(pair[1])
    send_text(pair[0], "GET /vmlinuz-linux-x86_64 HTTP/1.1\r\nHost: boot\r\n\r\n")
    var whole = read_head(conn, stop, clock, deadline)
    assert_equal(whole, String("GET /vmlinuz-linux-x86_64 HTTP/1.1\r\nHost: boot\r\n\r\n").byte_length())
    var late = Connection(pair[1])
    send_text(pair[0], "GET /vml")
    clock.advance_ns(UInt64(REQUEST_MS) * 1_000_000)
    assert_equal(read_head(late, stop, clock, deadline), HEAD_ENDED)
    close_fd(pair[0])
    close_fd(pair[1])


def test_a_head_that_is_not_utf8_or_too_long_is_refused() raises:
    """Proves that a request head holding a byte sequence that is not UTF-8 is refused for a 400 before it is read as text,
    end to end as well as by the reader, and that a head of more than `MAX_HEAD` bytes with no empty line is refused the
    same way. Catches bytes a client chose taken as text by the parser and the log line, and a head read without end."""
    var clock = ManualClock(0)
    var stop = Stop()
    var pair = loopback_pair()
    var conn = Connection(pair[1])
    send_text(pair[0], "GET /a HTTP/1.1\r\nHost: b")
    var bad = List[UInt8]()
    bad.append(0xFF)
    for b in String("\r\n\r\n").as_bytes():
        bad.append(b)
    assert_equal(send_some(pair[0], Span(bad)), len(bad))
    assert_equal(read_head(conn, stop, clock, UInt64(REQUEST_MS) * 1_000_000), HEAD_REFUSED)
    var long = Connection(pair[1])
    var filler = String("GET /")
    for _ in range(MAX_HEAD):
        filler += "a"
    send_text(pair[0], filler)
    assert_equal(read_head(long, stop, clock, UInt64(REQUEST_MS) * 1_000_000), HEAD_REFUSED)
    close_fd(pair[0])
    close_fd(pair[1])
    var kit = Kit("http-not-utf8")
    var run = Running(proxy_args(kit))
    var request = List[UInt8](String("GET /").as_bytes())
    request.append(0xC3)
    request.extend(List[UInt8](String(" HTTP/1.1\r\n\r\n").as_bytes()))
    # A lone lead byte: the bytes are not UTF-8, and `raw` only sends them.
    var answer = raw(run.http, String(unsafe_from_utf8=Span(request)))
    assert_true(answer.startswith("HTTP/1.1 400 Bad Request\r\n"), answer)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
