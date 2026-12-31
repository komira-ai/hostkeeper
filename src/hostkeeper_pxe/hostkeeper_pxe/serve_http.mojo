# =============================================================================
# serve_http.mojo -- the HTTP server of a run (HTTP/1.1): `GET` and `HEAD` of the names `Server.content` serves by HTTP, each at
# `/` and its name: every sealed file, the fixed `grub.cfg` and the menus under `/grub/`, and the seeds under
# `/seed/<mac>/`. Any other path is answered 404, a path with a query 404, and every other method 405 with `Allow: GET, HEAD`;
# nothing is ever written. A sealed file is sent a chunk at a time from the descriptor checked at start.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/http.rs. Header names are written in title case (`Content-Length`), the spelling
# GRUB's HTTP client matches, byte for byte: a GRUB that reads no `Content-Length` takes the size as unknown, and its `linux`
# and `initrd` then fail with "out of memory" (found by the network-install end-to-end test,
# `crates/hostkeeper-privileged/tests/net_install.rs`). Each request is logged with the peer, the method, the path and the
# status.
#
# Where this differs from the Rust: Rust's `hyper` is a library of its own; here the one request line and the headers a boot
# client sends are read by hand, with `poll` on the connection and the run's stop descriptor, and an answer is written the same
# way. A connection serves requests one after the other until the client closes it, sends `Connection: close` or HTTP/1.0, is
# silent for `IDLE_MS`, or takes more than `REQUEST_MS` to send one request, its head and its body (a client that sends a byte
# at a time holds its worker no longer); a request head over `MAX_HEAD` bytes, one that is not UTF-8, a request that is not
# `METHOD target HTTP/1.x`, a target that does not start with `/`, and a body that is chunked or over `MAX_BODY` bytes are
# answered 400 and end the connection. A
# request body that is `Content-Length` long is read and dropped. The connection is one job of the fixed worker lane
# (`serve_pool.mojo`).
# =============================================================================

from async_rt.reactor.socket_setup import close_fd, wait_readable
from clock import Clock, MonotonicClock
from hostkeeper_pxe.serve_sealed import CHUNK
from hostkeeper_pxe_packets.ipv4 import Ipv4

from hostkeeper_pxe.serve_pool import Stop
from hostkeeper_pxe.serve_server import Content, Protocol, Server
from hostkeeper_pxe.serve_sys import peer_of, recv_some, send_some, wait_writable
from hostkeeper_pxe.serve_text import find_byte, is_utf8, slice, split, tail

comptime IDLE_MS: Int = 10_000
"""How long a connection may be silent before it is closed: between two requests, or in the middle of one."""

comptime REQUEST_MS: Int = 30_000
"""How long one request, its head and its body, may take to arrive, from the first wait for it."""

comptime WRITE_STALL_MS: Int = 30_000
"""How long a write may wait for the client to read before the connection is dropped."""

comptime MAX_HEAD: Int = 16 * 1024
"""The most bytes of a request head (its line and its headers) that are read."""

comptime MAX_BODY: Int = 1 << 20
"""The most bytes of a request body that are read and dropped."""


def peer_text(fd: Int32) -> String:
    """The peer of the connection `fd` as `ip:port`; `unknown` when it cannot be read."""
    var peer = peer_of(fd)
    if not peer:
        return String("unknown")
    var ip = peer.value()[0]
    return String(Ipv4.of((ip >> 24) & 0xFF, (ip >> 16) & 0xFF, (ip >> 8) & 0xFF, ip & 0xFF), ":", peer.value()[1])


struct _Head(Movable):
    var method: String
    var target: String
    var close: Bool
    """The connection ends after this answer."""
    var body: Int
    """The bytes of body behind the head; -1 for a body this server does not read."""
    var bad: Bool

    def __init__(out self):
        self.method = String()
        self.target = String()
        self.close = False
        self.body = 0
        self.bad = False


def _find_head_end(bytes: List[UInt8]) -> Int:
    """The index just past the first `\\r\\n\\r\\n`; -1 when there is none."""
    if len(bytes) < 4:
        return -1
    for i in range(len(bytes) - 3):
        if bytes[i] == 13 and bytes[i + 1] == 10 and bytes[i + 2] == 13 and bytes[i + 3] == 10:
            return i + 4
    return -1


def _lower(text: String) -> String:
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= 65 and b <= 90:
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def _parse_head(text: String) -> _Head:
    """The method, target and the few headers of the request head `text` that decide how the connection goes on."""
    var head = _Head()
    var lines = List[String]()
    var start = 0
    var bytes = text.as_bytes()
    var i = 0
    while i + 1 < len(bytes):
        if bytes[i] == 13 and bytes[i + 1] == 10:
            lines.append(slice(text, start, i))
            start = i + 2
            i += 2
        else:
            i += 1
    if len(lines) == 0:
        head.bad = True
        return head^
    var parts = split(lines[0], 32)
    if len(parts) != 3 or parts[0].byte_length() == 0:
        head.bad = True
        return head^
    var version = parts[2]
    if version != "HTTP/1.1" and version != "HTTP/1.0":
        head.bad = True
        return head^
    head.method = parts[0].copy()
    head.target = parts[1].copy()
    if not head.target.startswith("/"):
        head.bad = True
        return head^
    head.close = version == "HTTP/1.0"
    for n in range(1, len(lines)):
        if lines[n].byte_length() == 0:
            # The empty line that ends the head.
            break
        var colon = find_byte(lines[n], 58)
        if colon <= 0:
            head.bad = True
            return head^
        var name = _lower(slice(lines[n], 0, colon))
        var value = _lower(String(tail(lines[n], colon + 1).strip()))
        if name == "connection":
            if value == "close":
                head.close = True
            elif value == "keep-alive":
                head.close = False
        elif name == "content-length":
            var length = 0
            var digits = value.as_bytes()
            if len(digits) == 0 or len(digits) > 9:
                head.bad = True
            for d in range(len(digits)):
                if digits[d] < 48 or digits[d] > 57:
                    head.bad = True
                else:
                    length = length * 10 + Int(digits[d] - 48)
            head.body = length
        elif name == "transfer-encoding":
            head.body = -1
    return head^


struct Connection(Movable):
    """A connection being served: its socket (borrowed: `serve_connection` closes it), and what it has read and not used
    yet."""

    var fd: Int32
    var pending: List[UInt8]

    def __init__(out self, fd: Int32):
        self.fd = fd
        self.pending = List[UInt8]()


def _fill[C: Clock](mut conn: Connection, stop: Stop, clock: C, deadline_ns: UInt64) -> Bool:
    """Reads more bytes into `conn.pending`, waiting up to `IDLE_MS` and never past `deadline_ns` of `clock`; False when the
    client closed, the wait or the request's time ran out, the run is stopping, or the read failed. A read that finds nothing
    after all (EAGAIN, EINTR) is True with nothing added, and the caller waits again."""
    var now = clock.now_ns()
    if now >= deadline_ns:
        return False
    var left_ms = Int((deadline_ns - now + 999_999) // 1_000_000)
    var ready = False
    try:
        ready = wait_readable(conn.fd, stop.fd(), min(IDLE_MS, left_ms))
    except:
        return False
    if not ready or stop.requested():
        return False
    var got = recv_some(conn.fd, 64 * 1024)
    if got[1] == 11 or got[1] == 4:
        return True
    if got[1] != 0 or len(got[0]) == 0:
        return False
    for b in got[0]:
        conn.pending.append(b)
    return True


def _write_all(fd: Int32, data: Span[UInt8, _]) -> Bool:
    """Writes every byte of `data`, waiting for room when the socket is full; False when the client went away or stalled."""
    var done = 0
    while done < len(data):
        var n = send_some(fd, data[done:])
        if n > 0:
            done += n
        elif n == -11 or n == -4:
            if not wait_writable(fd, WRITE_STALL_MS):
                return False
        else:
            return False
    return True


def _status_text(status: Int) -> String:
    if status == 200:
        return "OK"
    if status == 400:
        return "Bad Request"
    if status == 404:
        return "Not Found"
    return "Method Not Allowed"


def _respond(
    fd: Int32, status: Int, close: Bool, content: Optional[Content], with_body: Bool, allow: Bool
) -> Bool:
    """Writes one answer; False when the connection must end because a write failed."""
    var head = String("HTTP/1.1 ", status, " ", _status_text(status), "\r\n")
    if allow:
        head += "Allow: GET, HEAD\r\n"
    var size = UInt64(0)
    if content:
        size = content.value().size()
        head += String("Content-Length: ", size, "\r\nContent-Type: application/octet-stream\r\n")
    else:
        head += "Content-Length: 0\r\n"
    if close:
        head += "Connection: close\r\n"
    head += "\r\n"
    if not _write_all(fd, head.as_bytes()):
        return False
    if not content or not with_body:
        return True
    var offset = UInt64(0)
    while offset < size:
        var count = CHUNK
        if size - offset < UInt64(CHUNK):
            count = Int(size - offset)
        var chunk: List[UInt8]
        try:
            # One chunk from each offset; a read that fails ends the body, so the client sees a body shorter than its
            # Content-Length, never a whole one.
            chunk = content.value().read(offset, count)
        except:
            return False
        if not _write_all(fd, Span(chunk)):
            return False
        offset += UInt64(count)
    return True


comptime HEAD_ENDED: Int = -1
"""`read_head`: the connection ends, with no answer (closed, silent, out of time, or the run stopping)."""

comptime HEAD_REFUSED: Int = -2
"""`read_head`: the head is answered 400 (over `MAX_HEAD` bytes, or not UTF-8)."""


def read_head[C: Clock](mut conn: Connection, stop: Stop, clock: C, deadline_ns: UInt64) -> Int:
    """Reads until `conn.pending` holds a whole request head, by `deadline_ns` of `clock`: the index just past its empty
    line, or `HEAD_ENDED` or `HEAD_REFUSED`."""
    var end = _find_head_end(conn.pending)
    while end < 0 and len(conn.pending) <= MAX_HEAD:
        if not _fill(conn, stop, clock, deadline_ns):
            return HEAD_ENDED
        end = _find_head_end(conn.pending)
    if end < 0:
        return HEAD_REFUSED
    var head_bytes = List[UInt8](capacity=end)
    for i in range(end):
        head_bytes.append(conn.pending[i])
    if not is_utf8(head_bytes):
        return HEAD_REFUSED
    return end


def serve_connection(server: Server, fd: Int32, stop: Stop):
    """Serves the requests of the connection `fd` until it ends, then closes it."""
    var clock = MonotonicClock()
    var peer = peer_text(fd)
    var conn = Connection(fd)
    while not stop.requested():
        var deadline_ns = clock.now_ns() + UInt64(REQUEST_MS) * 1_000_000
        var end = read_head(conn, stop, clock, deadline_ns)
        if end == HEAD_ENDED:
            close_fd(fd)
            return
        if end == HEAD_REFUSED:
            _ = _respond(fd, 400, True, None, False, False)
            close_fd(fd)
            return
        # `read_head` checked that these bytes are UTF-8.
        var head_text = String(unsafe_from_utf8=Span(conn.pending)[0:end])
        var rest = List[UInt8]()
        for i in range(end, len(conn.pending)):
            rest.append(conn.pending[i])
        conn.pending = rest^
        var head = _parse_head(head_text)
        if head.bad or head.body < 0 or head.body > MAX_BODY:
            _ = _respond(fd, 400, True, None, False, False)
            close_fd(fd)
            return
        while len(conn.pending) < head.body:
            if not _fill(conn, stop, clock, deadline_ns):
                close_fd(fd)
                return
        var after = List[UInt8]()
        for i in range(head.body, len(conn.pending)):
            after.append(conn.pending[i])
        conn.pending = after^
        var question = find_byte(head.target, 63)
        var path = head.target.copy()
        if question >= 0:
            path = slice(head.target, 0, question)
        var status = 405
        var content = Optional[Content]()
        var is_head = head.method == "HEAD"
        if head.method == "GET" or is_head:
            status = 404
            # The path of an HTTP/1.1 request starts with `/`.
            if question < 0:
                content = server.content(tail(path, 1), Protocol.HEAD if is_head else Protocol.HTTP)
            if content:
                status = 200
        server.log().line(String("http ", peer, ": ", head.method, " ", path, ": ", status))
        var written = _respond(fd, status, head.close, content, not is_head, status == 405)
        if not written or head.close:
            close_fd(fd)
            return
    close_fd(fd)
