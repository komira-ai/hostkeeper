# =============================================================================
# test_net_transport.mojo -- the host's transport `HttpsTransport` where no TLS session is made: the failures of its client
# sorted into the adapter's errors, a server that does not speak TLS, a plain `http` URL, a port nothing listens on, and a URL
# that is not a URL. Its sessions with a TLS server are test_net_tls.mojo.
# =============================================================================
#
# The port of `ureq_errors_map_to_net_errors`, `ureq_transport_reports_a_server_that_is_not_tls_as_no_connection` and
# `ureq_transport_refuses_a_plain_http_url` of crates/hostkeeper-package/src/net_tests.rs (the transport is komira's
# `http_client` here, not `ureq`: the names say `https_transport`).
#
# `call_error` takes the text of a failure of komira's `http_client` (it starts `HttpError[<KIND>]`), as the document getter
# of hostkeeper_oidc reads it: a timeout of the whole request is the deadline; a connect timeout, a refused connection, a TLS
# failure and every other failure are no connection. The roots are DER certificates, as in Rust; one that cannot be read is
# skipped, and a transport made with none trusts nothing and still builds.
#
# `ureq_response_is_read_into_status_length_and_body` of that file has no counterpart: it feeds `ureq`'s own response type to
# `response_of`. The status, the length and the body of a real response are test_net_tls.mojo's.
#
# New in the Mojo port: a port nothing listens on, a URL that is not a URL, and that a plain `http` URL is refused without a
# connection being made (the listener sees none).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import BACKEND_MOCK
from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PLACEMENT_FIXED, PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from libc.fd_write_all import write_all_fd

from hostkeeper_package.net import HttpsTransport, Timeouts, call_error
from hostkeeper_package.ports import NetError

# The server's wait for a client spins on a non-blocking accept; this bounds it, so a client that never comes ends the job with
# an error instead of a hang.
comptime _SPIN_CAP = 1 << 26


def _noop_sink_factory() -> NoopSink:
    return NoopSink(_placeholder=UInt8(0))


def _lane() raises -> PerCoreAsyncRuntime[NoopSink]:
    var rt = PerCoreAsyncRuntime[NoopSink](placement=PLACEMENT_FIXED)
    rt.attach_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.attach_io_workers(1, _noop_sink_factory, BACKEND_MOCK)
    rt.start()
    return rt^


def _listen() raises -> TcpListener:
    """A listener on 127.0.0.1 at a port the kernel picks."""
    return TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))


def _accept(listener: TcpListener) raises -> Int32:
    for _ in range(_SPIN_CAP):
        var r = listener.try_accept()
        if r.is_ready():
            return Int32(r.value())
        if r.is_error():
            raise Error("test server: accept failed, errno " + String(r.value()))
    raise Error("test server: no client connected")


struct _NotTls(IoWork):
    """Accepts one connection and answers it with bytes that are not TLS, then closes it."""

    var listener: TcpListener
    var served: Int

    def __init__(out self, var listener: TcpListener):
        self.listener = listener^
        self.served = 0

    def run(mut self) raises:
        var fd = _accept(self.listener)
        var socket = TcpStream(fd)
        var text = String("not tls at all")
        _ = write_all_fd(fd, text.as_bytes(), "the test server")
        self.served += 1
        _ = socket^


def _timeouts() -> Timeouts:
    return Timeouts(UInt64(30), UInt64(60))


def _error_of(transport: HttpsTransport, url: String) raises -> NetError:
    """The error `open` of `url` is refused with; raises when it is answered."""
    try:
        _ = transport.open(url, _timeouts())
    except e:
        return e.copy()
    raise Error("taken: the request was answered: " + url)


# Proves the failures of the client are sorted as the adapter reads them: a timeout of the whole request is the deadline, and a
# connect timeout, a refused connection, a failed TLS verification or handshake, a failed read and anything else are no
# connection. Catches a slow body reported as a refused connection, and a refused connection reported as a missed deadline.
def test_client_failures_map_to_net_errors() raises:
    assert_true(call_error("HttpError[TIMEOUT]: the request timed out") == NetError.deadline_exceeded())
    assert_true(call_error("HttpError[CONNECT_TIMEOUT]: no answer") == NetError.connect())
    assert_true(call_error("HttpError[CONNECT_FAILED]: refused") == NetError.connect())
    assert_true(call_error("HttpError[TLS_VERIFY_FAILED]: certificate") == NetError.connect())
    assert_true(call_error("HttpError[TLS_HANDSHAKE_FAILED]: alert") == NetError.connect())
    assert_true(call_error("HttpError[IO_ERROR]: reset") == NetError.connect())
    assert_true(call_error("HttpError[URL_INVALID]: empty url") == NetError.connect())
    assert_true(call_error("TcpStream.connect: connect() error") == NetError.connect())
    assert_true(call_error("") == NetError.connect())


# Proves a server that does not speak TLS is no connection, with no roots and with a root that is not a certificate (which is
# skipped), and the server was reached each time. Catches a handshake failure reported as a status or an I/O error of the body.
def test_https_transport_reports_a_server_that_is_not_tls_as_no_connection() raises:
    var lane = _lane()
    for round in range(2):
        var roots = List[List[UInt8]]()
        if round == 1:
            var junk = List[UInt8]()
            junk.append(1)
            junk.append(2)
            junk.append(3)
            roots.append(junk^)
        var listener = _listen()
        var port = listener.local_port()
        var sub = submit_blocking(lane.dispatcher(), _NotTls(listener^))
        var ticket = sub.take_ticket()
        var transport = HttpsTransport.new(roots)
        var refused = _error_of(transport, "https://127.0.0.1:" + String(port) + "/x")
        assert_true(refused == NetError.connect())
        var server = ticket^.wait()
        assert_equal(server.served, 1)
    lane.shutdown()


# Proves a plain `http` URL is refused (the client is HTTPS only) and no connection is made to the listener that would have
# answered it. Catches a client that would fetch a package over an unencrypted connection.
def test_https_transport_refuses_a_plain_http_url() raises:
    var listener = _listen()
    var port = listener.local_port()
    var transport = HttpsTransport.new(List[List[UInt8]]())
    assert_true(_error_of(transport, "http://127.0.0.1:" + String(port) + "/x") == NetError.connect())
    assert_false(listener.try_accept().is_ready())
    var following = HttpsTransport.following_redirects(List[List[UInt8]](), UInt32(3))
    assert_true(_error_of(following, "http://127.0.0.1:" + String(port) + "/x") == NetError.connect())
    assert_false(listener.try_accept().is_ready())


# Proves a port nothing listens on is no connection, and so is a URL that is not a URL or is empty. Catches a refused
# connection reported as a status, and a malformed URL that crashes.
def test_https_transport_reports_a_closed_port_and_a_bad_url_as_no_connection() raises:
    var listener = _listen()
    var port = listener.local_port()
    _ = listener^
    var transport = HttpsTransport.new(List[List[UInt8]]())
    assert_true(_error_of(transport, "https://127.0.0.1:" + String(port) + "/") == NetError.connect())
    assert_true(_error_of(transport, "not a url") == NetError.connect())
    assert_true(_error_of(transport, "") == NetError.connect())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
