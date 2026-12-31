# =============================================================================
# test_job_server_read.mojo -- the address of the job server's metrics and the read of it over a scripted connection.
# =============================================================================
#
# Ports `the_address_is_http_and_names_no_user_query_or_fragment`, `a_read_is_one_get_of_the_path_and_returns_the_text` and
# `each_failure_of_a_read_is_named` of crates/hostkeeper-coordinator/src/job_server_tests.rs. The Rust stand-in job server (a
# duplex pipe behind a `Dial`) is komira's `ScriptedConnector`: each dial takes the next scripted stream, which answers raw
# HTTP/1.1 bytes and records what the client wrote. Nothing is dialed and nothing waits on a clock.
#
# Not ported: `a_job_server_that_never_answers_times_out` (a test on tokio's paused clock): the timeout is komira's request
# timeout, so what is tested is the sorting of komira's failures into a `ReadError` (`classify_failure`, a table) and the connect
# that never resolves, which the scripted connector models. `the_loop_reads_at_once_and_every_minute_and_never_without_an_address`
# is replaced by test_job_server.mojo's `tick`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_core.transport.scripted import ScriptedConnector, ScriptedStream

from hostkeeper_coordinator_groups.http_get import ClientFetch, classify_failure
from hostkeeper_coordinator_groups.job_server import MAX_METRICS_BYTES, read_text
from hostkeeper_coordinator_groups.metrics_url import MetricsUrl, UrlError
from hostkeeper_coordinator_groups.seams import ReadError

comptime URL = "http://192.0.2.5:9100/metrics"
comptime Wire = ClientFetch[ScriptedConnector]


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _answer(status: String, body: List[UInt8]) -> List[UInt8]:
    var head = "HTTP/1.1 " + status + "\r\ncontent-length: " + String(len(body)) + "\r\nconnection: close\r\n\r\n"
    var out = _bytes(head)
    for b in body:
        out.append(b)
    return out^


def _ok(text: String) -> List[UInt8]:
    return _answer("200 OK", _bytes(text))


def _wire(reply: List[UInt8], shared: ArcPointer[List[UInt8]]) -> Wire:
    """A client whose one dial gets the scripted `reply`; what it writes is kept in `shared`."""
    var stream = ScriptedStream.from_read_script_with_capture(reply.copy(), shared)
    return Wire(ScriptedConnector.with_stream(stream^))


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _url() raises -> MetricsUrl:
    return MetricsUrl.parse(String(URL))


def _failure(reply: List[UInt8], max_bytes: Int) raises -> ReadError:
    """The error of a read of `reply`, at most `max_bytes` long."""
    var wire = _wire(reply, ArcPointer[List[UInt8]](List[UInt8]()))
    var url = _url()
    try:
        _ = read_text(wire, url, max_bytes)
    except e:
        return e.copy()
    raise Error("the read was not refused")


def _parsed(text: String) raises -> MetricsUrl:
    return MetricsUrl.parse(text)


def _error_of(text: String) raises -> UrlError:
    try:
        _ = MetricsUrl.parse(text)
    except e:
        return e.copy()
    raise Error("the address was not refused: " + text)


# Proves: an `http://` address is split into the host to dial (an IPv6 one without its brackets), the port (80 when it names
# none), the `Host` header and the path; an address that is not `http://` (`https://`, none, no scheme) is refused, and so is
# one with a user, a query or a fragment, each with its own words.
# Catches: a metrics address read over TLS or sent to another host, and a credential or a query accepted in it.
def test_the_address_is_http_and_names_no_user_query_or_fragment() raises:
    var a = _parsed(URL)
    assert_equal(a.host, "192.0.2.5")
    assert_equal(a.port, 9100)
    assert_equal(a.authority, "192.0.2.5:9100")
    assert_equal(a.path, "/metrics")
    var b = _parsed("http://[2001:db8::5]:9100/metrics")
    assert_equal(b.host, "2001:db8::5")
    assert_equal(b.port, 9100)
    assert_equal(b.authority, "[2001:db8::5]:9100")
    assert_equal(b.path, "/metrics")
    var c = _parsed("http://jobs.example.com/metrics")
    assert_equal(c.host, "jobs.example.com")
    assert_equal(c.port, 80)
    assert_equal(c.authority, "jobs.example.com")
    assert_equal(c.path, "/metrics")
    var bare = _parsed("http://jobs.example.com")
    assert_equal(bare.path, "/")
    assert_equal(bare.address(), "http://jobs.example.com/")
    assert_equal(a.address(), URL)
    var not_http = List[String]()
    not_http.append("https://jobs.example.com/metrics")
    not_http.append("jobs.example.com/metrics")
    not_http.append("/metrics")
    not_http.append("a b")
    for i in range(len(not_http)):
        assert_equal(_error_of(not_http[i]).kind, UrlError.NOT_HTTP)
    var extra = List[String]()
    extra.append("http://ops:secret@jobs.example.com/metrics")
    extra.append("http://jobs.example.com/metrics?host=mac-1")
    extra.append("http://jobs.example.com/metrics#top")
    for i in range(len(extra)):
        assert_equal(_error_of(extra[i]).kind, UrlError.EXTRA)
    assert_equal(
        String(_error_of(String("https://") + "x")), "not an http:// address (the job server serves its metrics in plain HTTP)"
    )
    assert_equal(
        String(_error_of(String("http://") + "a@x")), "an address of the job server's metrics names no user, query or fragment"
    )


# Proves: a read sends one GET of the path, with the address's authority as `Host`, the coordinator's user agent and
# `Connection: close`, and returns the body of the 200.
# Catches: a request to the wrong path or host, and a connection kept open between reads.
def test_a_read_is_one_get_of_the_path_and_returns_the_text() raises:
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var wire = _wire(_ok('js_jobs{state="queued"} 3\n'), shared)
    var text = read_text(wire, _url(), MAX_METRICS_BYTES)
    assert_equal(text, 'js_jobs{state="queued"} 3\n')
    var head = _text(shared[]).lower()
    assert_true(head.startswith("get /metrics http/1.1\r\n"))
    assert_true("\r\nhost: 192.0.2.5:9100\r\n" in head)
    assert_true("\r\nuser-agent: hostkeeper-coordinator\r\n" in head)
    assert_true("\r\nconnection: close\r\n" in head)
    assert_true(head.endswith("\r\n\r\n"))


# Proves: each way a read fails is its own error with its own words: a connection refused, an answer that is no HTTP, a status
# other than 200, a body over the most read, a body cut short, a body that is not UTF-8.
# Catches: a failed read taken as metrics of no host, which would end every host's run.
def test_each_failure_of_a_read_is_named() raises:
    var refused = ScriptedConnector()
    refused.arm_connect_error(Int64(111))
    var wire = Wire(refused^)
    var why = Optional[ReadError]()
    var url = _url()
    try:
        _ = read_text(wire, url, MAX_METRICS_BYTES)
    except e:
        why = Optional[ReadError](e.copy())
    assert_true(why.value() == ReadError(ReadError.CONNECT))

    assert_true(_failure(_bytes("nonsense\r\n\r\n"), MAX_METRICS_BYTES) == ReadError(ReadError.HTTP))
    assert_true(_failure(_answer("500 Internal Server Error", List[UInt8]()), MAX_METRICS_BYTES) == ReadError.status(500))
    assert_true(_failure(_ok("0123456789"), 4) == ReadError.too_large(4))
    assert_true(
        _failure(_bytes("HTTP/1.1 200 OK\r\ncontent-length: 100\r\n\r\nabc"), MAX_METRICS_BYTES) == ReadError(ReadError.HTTP)
    )
    var binary = List[UInt8]()
    binary.append(0xFF)
    binary.append(0xFE)
    assert_true(_failure(_answer("200 OK", binary), MAX_METRICS_BYTES) == ReadError(ReadError.NOT_TEXT))

    assert_equal(String(ReadError(ReadError.CONNECT)), "the connection failed")
    assert_equal(String(ReadError(ReadError.HTTP)), "the HTTP exchange failed")
    assert_equal(String(ReadError.status(500)), "the job server answered 500")
    assert_equal(String(ReadError.too_large(4)), "the answer is longer than 4 bytes")
    assert_equal(String(ReadError(ReadError.NOT_TEXT)), "the answer is not text")
    assert_equal(String(ReadError(ReadError.TIMED_OUT)), "the read took longer than 30 s")


# Proves: a dial that never resolves is a connect failure (the scripted connector reports it as one); a body of exactly the most is
# read whole and one byte more is `TOO_LARGE`; and `classify_failure` sorts komira's failures: either timeout is `TIMED_OUT`, a
# body over the cap is `TOO_LARGE`, a refused dial or a failed handshake is `CONNECT`, anything else of the exchange is `HTTP`.
# Catches: a job server that hangs read as a status, a timeout read as a refusal, and a limit that is off by one.
def test_a_hang_is_named_the_limit_is_exact_and_failures_are_sorted() raises:
    var hanging = ScriptedConnector()
    hanging.arm_connect_never_resolves()
    var wire = Wire(hanging^)
    var why = Optional[ReadError]()
    var url = _url()
    try:
        _ = read_text(wire, url, MAX_METRICS_BYTES)
    except e:
        why = Optional[ReadError](e.copy())
    assert_true(why.value() == ReadError(ReadError.CONNECT))

    var exact = _wire(_ok("0123"), ArcPointer[List[UInt8]](List[UInt8]()))
    assert_equal(read_text(exact, _url(), 4), "0123")
    assert_true(_failure(_ok("01234"), 4) == ReadError.too_large(4))

    assert_true(classify_failure("HttpError[TIMEOUT]: x", 9) == ReadError(ReadError.TIMED_OUT))
    assert_true(classify_failure("HttpError[CONNECT_TIMEOUT]: x", 9) == ReadError(ReadError.TIMED_OUT))
    assert_true(classify_failure("HttpError[BODY_TOO_LARGE]: x", 9) == ReadError.too_large(9))
    assert_true(classify_failure("HttpError[CONNECT_FAILED]: x", 9) == ReadError(ReadError.CONNECT))
    assert_true(classify_failure("TcpStream.connect refused", 9) == ReadError(ReadError.CONNECT))
    assert_true(classify_failure("TLS handshake failed", 9) == ReadError(ReadError.CONNECT))
    assert_true(classify_failure("HttpError[TLS_ALERT]: x", 9) == ReadError(ReadError.CONNECT))
    assert_true(classify_failure("HttpError[PROTOCOL]: x", 9) == ReadError(ReadError.HTTP))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
