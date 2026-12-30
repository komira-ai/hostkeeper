# =============================================================================
# test_health.mojo -- the health URL's checks, and the real HTTP probe driven over the in-memory transport: no socket is
# opened.
# =============================================================================
#
# The port of crates/hostkeeper-observe/tests/health.rs. Every test of the Rust file is ported under the same name with
# `test_` before it, and asserts the same values and texts, except where the Mojo API differs:
#
# - A failure of the transport is an operating-system error number (`IoError.os`), where Rust has an `io::ErrorKind`; the
#   text of the error is then the text of the system for that number followed by `(os error N)`, which this file pins (the
#   Rust tests pinned the text of the kind). The kinds map to numbers as `ErrorKind::ConnectionRefused` to ECONNREFUSED,
#   `InvalidInput` to EINVAL, `PermissionDenied` to EACCES, `OutOfMemory` to ENOMEM and `Other` to EIO. The numbers differ
#   between Linux and macOS, so the file takes them from a table of both.
# - `ErrorKind::UnexpectedEof` has no number: the end of a reply is a read that gives 0 bytes, not an error, so that kind
#   is not in `test_every_peer_failure_kind_is_unreachable`; the end of a reply with no status line is held by
#   `test_a_reply_with_no_http_status_line_is_unreachable` (its first reply is empty).
# - A deadline is in milliseconds (`connect_ms`, `read_ms`).
#
# Every test is deterministic: the transport is `FakeConnect`, which plays scripted bytes and failures, and no test waits
# for a time.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_observe.error import ObserveError, RunError
from hostkeeper_observe.fake_io import Chunk, FakeConnect
from hostkeeper_observe.health import HttpHealthClient, MAX_REPLY_BYTES
from hostkeeper_observe.ports import Deadline, HealthClient, HealthReply
from hostkeeper_observe.url import HealthUrl, UrlRefusal


def _os(linux: Int, macos: Int) -> Int:
    """The operating-system error number on this platform: `linux` there, `macos` on a Mac."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


def _econnrefused() -> Int:
    return _os(111, 61)


def _econnreset() -> Int:
    return _os(104, 54)


def _econnaborted() -> Int:
    return _os(103, 53)


def _enotconn() -> Int:
    return _os(107, 57)


def _epipe() -> Int:
    return 32


def _etimedout() -> Int:
    return _os(110, 60)


def _eagain() -> Int:
    return _os(11, 35)


def _ehostunreach() -> Int:
    return _os(113, 65)


def _enetunreach() -> Int:
    return _os(101, 51)


def _eaddrnotavail() -> Int:
    return _os(99, 49)


def _eintr() -> Int:
    return 4


def _eacces() -> Int:
    return 13


def _enomem() -> Int:
    return 12


def _eio() -> Int:
    return 5


def _einval() -> Int:
    return 22


def _os_text(name: String, code: Int) -> String:
    """What the system's error `code` reads as: its text (`name`, the same on both platforms) and `(os error N)`."""
    return name + " (os error " + String(code) + ")"


def _deadline() -> Deadline:
    """The deadline of the Rust tests: one second to connect, two to read."""
    return Deadline(UInt64(1000), UInt64(2000))


def _b(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def _bytes(text: String) -> Chunk:
    """A chunk of the peer's reply: the bytes of `text`."""
    return Chunk.bytes(_b(text))


def _one(var a: Chunk) -> List[Chunk]:
    var out = List[Chunk]()
    out.append(a^)
    return out^


def _two(var a: Chunk, var b: Chunk) -> List[Chunk]:
    var out = List[Chunk]()
    out.append(a^)
    out.append(b^)
    return out^


def _four(var a: Chunk, var b: Chunk, var c: Chunk, var d: Chunk) -> List[Chunk]:
    var out = List[Chunk]()
    out.append(a^)
    out.append(b^)
    out.append(c^)
    out.append(d^)
    return out^


def _same_bytes(got: List[UInt8], want: List[UInt8], label: String = "") raises:
    """Both lists hold the same bytes."""
    assert_equal(len(got), len(want), label)
    for i in range(len(want)):
        assert_equal(Int(got[i]), Int(want[i]), label + " at byte " + String(i))


def _url(text: String) raises -> HealthUrl:
    """The health URL `text`, which the test holds valid."""
    try:
        return HealthUrl.parse(text)
    except e:
        raise Error("taken: a valid URL was refused: " + text + ": " + String(e))


def _refusal_token(text: String) -> String:
    """The token of the refusal of the URL `text`, `accepted` when it is read."""
    try:
        _ = HealthUrl.parse(text)
    except e:
        return e.token()
    return String("accepted")


def _get[H: HealthClient](client: H, url: HealthUrl) raises -> HealthReply:
    """The reply of `client` to a GET of `url`; raises when it failed."""
    try:
        return client.get(url, _deadline())
    except e:
        raise Error("taken: the probe failed: " + String(e))


def _fails[H: HealthClient](client: H, url: HealthUrl) raises -> ObserveError:
    """The error of `client`'s GET of `url`; raises when it answered."""
    try:
        _ = client.get(url, _deadline())
    except e:
        return e.copy()
    raise Error("taken: the probe answered " + String(url))


def _is_reply(
    got: HealthReply, status: Int, body_bytes_read: Int, body: List[UInt8], label: String = ""
) raises:
    """The reply holds `status`, counts `body_bytes_read` bytes read after the header block, and keeps `body`."""
    assert_equal(Int(got.status), status, label)
    assert_equal(got.body_bytes_read, body_bytes_read, label)
    _same_bytes(got.body, body, label)


def _is_unreachable(e: ObserveError, url: String, why: String, label: String = "") raises:
    assert_true(e == ObserveError.unreachable(url, why), label + ": " + String(e))


def _is_probe(e: ObserveError, url: String, why: String, label: String = "") raises:
    assert_true(e == ObserveError.probe(url, why), label + ": " + String(e))


def _refusals() -> List[UrlRefusal]:
    """The five refusals, in the order of the Rust enum."""
    var out = List[UrlRefusal]()
    out.append(UrlRefusal.SCHEME)
    out.append(UrlRefusal.USERINFO)
    out.append(UrlRefusal.HOST)
    out.append(UrlRefusal.PORT)
    out.append(UrlRefusal.PATH)
    return out^


def _case(text: String, token: String) raises:
    """The URL `text` is refused with the refusal of `token`."""
    assert_equal(_refusal_token(text), token, text)


# Proves a URL that names a host to resolve, uses TLS, or carries credentials is refused with the right refusal, that each
# refusal has its token, and that the host's refusal says what is allowed. Catches a URL that names a host to resolve, uses
# TLS, or carries credentials being probed.
def test_health_url_refuses_names_https_and_userinfo() raises:
    _case("https://127.0.0.1/healthz", "scheme")
    _case("HTTP://127.0.0.1/healthz", "scheme")
    _case("127.0.0.1/healthz", "scheme")
    _case("http://user@127.0.0.1/healthz", "userinfo")
    _case("http://user:pw@127.0.0.1:80/", "userinfo")
    _case("http://example.com/healthz", "host")
    _case("http://localhost:9301/healthz", "host")
    _case("http://:9301/healthz", "host")
    _case("http://127.0.0.1:/healthz", "port")
    _case("http://127.0.0.1:0/healthz", "port")
    _case("http://127.0.0.1:65536/healthz", "port")
    _case("http://127.0.0.1:+80/healthz", "port")
    _case("http://127.0.0.1:{port}/healthz", "port")
    _case("http://127.0.0.1/health z", "path")
    _case("http://127.0.0.1/healthz\r\nX: y", "path")
    _case("http://127.0.0.1/healthz#top", "path")
    _case("http://127.0.0.1/hé", "path")
    var all = _refusals()
    var tokens = List[String]()
    for i in range(len(all)):
        tokens.append(all[i].token())
    var want = List[String]()
    want.append("scheme")
    want.append("userinfo")
    want.append("host")
    want.append("port")
    want.append("path")
    assert_equal(len(tokens), len(want))
    for i in range(len(want)):
        assert_equal(tokens[i], want[i])
    assert_equal(String(UrlRefusal.HOST), "the health URL's host is not 127.0.0.1 or [::1]")


def _accepted(text: String, addr: String, port: Int, v6: Bool, target: String) raises:
    """The URL `text` is read, at the address `addr` and the request target `target`, and writes as `text`."""
    var parsed = _url(text)
    var found = parsed.addr()
    assert_equal(String(found), addr, text)
    assert_equal(Int(found.port), port, text)
    assert_equal(found.is_v6, v6, text)
    assert_equal(parsed.target(), target, text)
    assert_equal(String(parsed), text)


# Proves the loopback check is neither wider nor narrower than the decision: 127.0.0.1 and ::1 (in any spelling) are
# accepted; a name (never resolved), the second loopback address (loopback, but not the address the design and the manifest loader name),
# 0.0.0.0 (unspecified, not loopback) and an IPv4 address in IPv6 form (not ::1) are refused. Catches a loopback check wider
# or narrower than the decision.
def test_health_url_accepts_ipv4_and_ipv6_loopback_literals_only() raises:
    _accepted("http://127.0.0.1:9301/healthz", "127.0.0.1:9301", 9301, False, "/healthz")
    _accepted("http://[::1]:9301/healthz", "[::1]:9301", 9301, True, "/healthz")
    _accepted("http://[0:0:0:0:0:0:0:1]/", "[::1]:80", 80, True, "/")
    _accepted("http://127.0.0.1", "127.0.0.1:80", 80, False, "/")
    _accepted("http://127.0.0.1?deep=1", "127.0.0.1:80", 80, False, "/?deep=1")
    _accepted("http://[::1]/ready?deep=1&x=%2F", "[::1]:80", 80, True, "/ready?deep=1&x=%2F")
    _case("http://localhost/healthz", "host")
    _case("http://127.0.0." + String(2) + "/healthz", "host")
    _case("http://0.0.0.0/healthz", "host")
    _case("http://[::]/healthz", "host")
    _case("http://[::ffff:127.0.0.1]/healthz", "host")
    _case("http://127.1/healthz", "host")
    _case("http://[::1/healthz", "host")
    _case("http://::1/healthz", "host")


# Proves the request is one plain GET of the URL's path and query that closes the connection, written once to the address
# the URL names, within the deadline given. Catches a request that asks anything but a plain GET of the URL's path and
# query, or keeps the connection open.
def test_the_request_is_one_get_that_closes_the_connection() raises:
    assert_equal(
        _url("http://[::1]:9301/ready?deep=1").request(),
        "GET /ready?deep=1 HTTP/1.1\r\nHost: [::1]:9301\r\nUser-Agent: hostkeeper\r\nAccept: */*\r\nConnection: close\r\n\r\n",
    )
    var peer = FakeConnect()
    peer.reply(_one(_bytes("HTTP/1.1 200 OK\r\n\r\n")))
    var client = HttpHealthClient(peer.copy())
    var target = _url("http://127.0.0.1:9301/healthz")
    _ = _get(client, target)
    _same_bytes(peer.written(), _b(target.request()))
    var connected = peer.connected()
    assert_equal(len(connected), 1)
    assert_equal(String(connected[0][0]), String(target.addr()))
    assert_equal(Int(connected[0][1].connect_ms), 1000)
    assert_equal(Int(connected[0][1].read_ms), 2000)


def _status(reply: String, status: Int, counted: Int) raises:
    """A peer that plays `reply` is read as `status`, with `counted` bytes counted after the header block and none kept."""
    var peer = FakeConnect()
    peer.reply(_one(_bytes(reply)))
    var got = _get(HttpHealthClient(peer^), _url("http://127.0.0.1/"))
    _is_reply(got, status, counted, List[UInt8](), reply)


# Proves the code is read from an HTTP/1.x status line, and what follows the header block in the same read is counted, not
# judged. Catches the status line read wrongly.
def test_the_status_code_is_read_from_the_status_line() raises:
    _status("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok", 200, 2)
    _status("HTTP/1.0 204\r\n\r\n", 204, 0)
    _status("HTTP/1.1 503 Service Unavailable\r\n\r\n", 503, 0)
    _status("HTTP/1.1 302 Found\r\nLocation: /elsewhere\r\n\r\n", 302, 0)


def _no_status_line(reply: List[UInt8], label: String) raises:
    """A peer that plays `reply` did not answer: the reply has no HTTP status line."""
    var peer = FakeConnect()
    peer.reply(_one(Chunk.bytes(reply.copy())))
    var e = _fails(HttpHealthClient(peer^), _url("http://127.0.0.1/"))
    _is_unreachable(e, "http://127.0.0.1/", "the reply has no HTTP status line", label)


# Proves a reply that is not HTTP is not read as an answer: no status line, a status line of another protocol or version, a
# code that is not three digits, a line with no end, and a status line that is not UTF-8. Catches a reply that is not HTTP
# being read as an answer.
def test_a_reply_with_no_http_status_line_is_unreachable() raises:
    _no_status_line(_b(""), "empty")
    _no_status_line(_b("SSH-2.0-OpenSSH\r\n\r\n"), "ssh")
    _no_status_line(_b("HTTP/2 200\r\n\r\n"), "http2")
    _no_status_line(_b("HTTP/1.1 20 OK\r\n\r\n"), "two digits")
    _no_status_line(_b("HTTP/1.1 2000 OK\r\n\r\n"), "four digits")
    _no_status_line(_b("HTTP/1.1 2x0 OK\r\n\r\n"), "a letter")
    _no_status_line(_b("HTTP/1.1\r\n\r\n"), "no code")
    _no_status_line(_b("HTTP/1.1 200 OK"), "no line end")
    _no_status_line(_b("ÿþ 200\r\n\r\n"), "not a protocol")
    # Not UTF-8: a lone 0x80 byte stands where the code's first digit would be.
    var raw = _b("HTTP/1.1 ")
    raw.append(UInt8(0x80))
    raw.extend(_b("00\r\n\r\n"))
    _no_status_line(raw, "not UTF-8")


# Proves a redirect is the answer: no second connection or request is made. Catches a redirect being followed.
def test_a_redirect_is_unhealthy_and_is_not_followed() raises:
    var peer = FakeConnect()
    peer.reply(
        _one(_bytes("HTTP/1.1 301 Moved Permanently\r\nLocation: http://127.0.0.1:9302/healthz\r\n\r\n"))
    )
    peer.reply(_one(_bytes("HTTP/1.1 200 OK\r\n\r\n")))
    var target = _url("http://127.0.0.1:9301/healthz")
    var got = _get(HttpHealthClient(peer.copy()), target)
    assert_equal(Int(got.status), 301)
    assert_equal(len(peer.connected()), 1)
    _same_bytes(peer.written(), _b(target.request()))


def _padded(var head: List[UInt8], total: Int) -> List[UInt8]:
    """`head` followed by `x` bytes, `total` bytes in all."""
    while len(head) < total:
        head.append(UInt8(ord("x")))
    return head^


# Proves a reply is read without going past 4 KiB: a peer that would send 1 MiB of header is read to 4096 bytes and no
# further, with the status line within it counted; a reply that arrives in pieces is read until its header block ends, and
# no further. Catches a reply read without bound.
def test_the_response_is_read_to_at_most_4_kib() raises:
    assert_equal(MAX_REPLY_BYTES, 4096)
    var flood = _padded(_b("HTTP/1.1 200 OK\r\n"), 1024 * 1024)
    var peer = FakeConnect()
    peer.reply(_one(Chunk.bytes(flood^)))
    var got = _get(HttpHealthClient(peer.copy()), _url("http://127.0.0.1/"))
    _is_reply(got, 200, 0, List[UInt8]())
    assert_equal(peer.served(), MAX_REPLY_BYTES)

    # A reply that arrives in pieces is read until its header block ends, and no further.
    var pieces = FakeConnect()
    pieces.reply(
        _four(_bytes("HTTP/1.1 2"), _bytes("00 OK\r\n"), _bytes("\r\nbody"), _bytes("never read"))
    )
    var again = _get(HttpHealthClient(pieces.copy()), _url("http://127.0.0.1/"))
    _is_reply(again, 200, 4, List[UInt8]())
    assert_equal(pieces.served(), String("HTTP/1.1 200 OK\r\n\r\nbody").byte_length())


# Proves a transport failure is judged by whose it is: a peer that refuses, resets or times out did not answer (unreachable);
# a failure on this side (a bad argument) means the probe was not made; an interrupted read is read again; a failure after
# the status line arrived does not hide the answer. Catches a transport failure judged wrongly.
def test_transport_failures_are_told_apart() raises:
    var text = "http://127.0.0.1:9301/healthz"
    var target = _url(text)
    var refused = FakeConnect()
    refused.refuse(_econnrefused())
    var why_refused = _os_text("Connection refused", _econnrefused())
    _is_unreachable(_fails(HttpHealthClient(refused^), target), text, why_refused)
    # A transport with no connection scripted refuses as well.
    _is_unreachable(_fails(HttpHealthClient(FakeConnect()), target), text, why_refused)
    var local = FakeConnect()
    local.refuse(_einval())
    _is_probe(_fails(HttpHealthClient(local^), target), text, _os_text("Invalid argument", _einval()))

    var reset = FakeConnect()
    reset.reply(_one(Chunk.fail(_econnreset())))
    _is_unreachable(
        _fails(HttpHealthClient(reset^), target), text, _os_text("Connection reset by peer", _econnreset()), "case 0"
    )
    var blocked = FakeConnect()
    blocked.reply(_two(_bytes("HTTP/1.1 2"), Chunk.fail(_eagain())))
    _is_unreachable(
        _fails(HttpHealthClient(blocked^), target),
        text,
        _os_text("Resource temporarily unavailable", _eagain()),
        "case 1",
    )
    var interrupted = FakeConnect()
    interrupted.reply(_two(Chunk.fail(_eintr()), _bytes("HTTP/1.1 200 OK\r\n\r\n")))
    _is_reply(_get(HttpHealthClient(interrupted^), target), 200, 0, List[UInt8](), "case 2")
    var late = FakeConnect()
    late.reply(_two(_bytes("HTTP/1.1 500 Oops\r\n"), Chunk.fail(_etimedout())))
    _is_reply(_get(HttpHealthClient(late^), target), 500, 0, List[UInt8](), "case 3")


def _refuses_with(code: Int) raises -> ObserveError:
    """The error of a probe whose connection fails with the operating-system error `code`."""
    var peer = FakeConnect()
    peer.refuse(code)
    return _fails(HttpHealthClient(peer^), _url("http://127.0.0.1/"))


# Proves every transport error that means the peer did not answer, and only those, is read as unreachable. Catches a peer's
# failure read as not made, or one of this side's read as the peer's.
def test_every_peer_failure_kind_is_unreachable() raises:
    var peer_codes = List[Int]()
    peer_codes.append(_econnrefused())
    peer_codes.append(_econnreset())
    peer_codes.append(_econnaborted())
    peer_codes.append(_enotconn())
    peer_codes.append(_epipe())
    peer_codes.append(_etimedout())
    peer_codes.append(_eagain())
    peer_codes.append(_ehostunreach())
    peer_codes.append(_enetunreach())
    peer_codes.append(_eaddrnotavail())
    for i in range(len(peer_codes)):
        var e = _refuses_with(peer_codes[i])
        assert_equal(e.kind, ObserveError.UNREACHABLE, "os error " + String(peer_codes[i]))
    var ours = List[Int]()
    ours.append(_eacces())
    ours.append(_enomem())
    ours.append(_eio())
    for i in range(len(ours)):
        var e = _refuses_with(ours[i])
        assert_equal(e.kind, ObserveError.PROBE, "os error " + String(ours[i]))


# Proves a request that could not be written is not an answer: a peer that closed is unreachable; a failure on this side
# means the probe was not made. Nothing is read after it. Catches a request that could not be written being read as an
# answer.
def test_a_request_that_cannot_be_written_is_not_an_answer() raises:
    var text = "http://127.0.0.1:9301/healthz"
    var target = _url(text)
    var closed = FakeConnect()
    closed.reply(_one(_bytes("HTTP/1.1 200 OK\r\n\r\n")))
    closed.fail_writes(_epipe())
    _is_unreachable(_fails(HttpHealthClient(closed.copy()), target), text, _os_text("Broken pipe", _epipe()))
    assert_equal(closed.served(), 0)
    assert_equal(len(closed.written()), 0)
    var local = FakeConnect()
    local.reply(_one(_bytes("HTTP/1.1 200 OK\r\n\r\n")))
    local.fail_writes(_einval())
    _is_probe(_fails(HttpHealthClient(local^), target), text, _os_text("Invalid argument", _einval()))


# Proves each error says what failed and why: the whole text of every variant of the observer's errors, the runner's errors
# and the URL's refusals. Catches an error message that loses what failed or why.
def test_every_error_says_what_failed_and_why() raises:
    assert_equal(
        String(ObserveError.manager("u.service", "w")), "the service manager cannot tell the state of u.service: w"
    )
    assert_equal(String(ObserveError.process(UInt32(7), "w")), "process 7 cannot be read: w")
    assert_equal(String(ObserveError.unreachable("U", "w")), "U did not answer: w")
    assert_equal(String(ObserveError.probe("U", "w")), "the probe of U could not be made: w")
    assert_equal(String(RunError.empty()), "there is no program to run")
    assert_equal(String(RunError.failed("p", "w")), "cannot run p: w")
    assert_equal(String(RunError.timed_out("p")), "p did not finish within its deadline and was killed")
    assert_equal(String(UrlRefusal.SCHEME), "the health URL is not http://")
    assert_equal(String(UrlRefusal.USERINFO), "the health URL has a user name")
    assert_equal(String(UrlRefusal.HOST), "the health URL's host is not 127.0.0.1 or [::1]")
    assert_equal(String(UrlRefusal.PORT), "the health URL's port is not a number from 1 to 65535")
    assert_equal(String(UrlRefusal.PATH), "the health URL's path or query holds a character it may not")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
