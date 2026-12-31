# =============================================================================
# test_https.mojo -- the machine's `Web` (web.mojo) over a scripted connection.
# =============================================================================
#
# The port of the tests of crates/xtask/src/coordinator_update/
# public_tests.rs that run the real client against the HTTPS fake of
# https_tests.rs (a TLS server on loopback). Here the client is `ClientWeb`
# over komira's `ScriptedConnector`: each request takes the next scripted
# stream, which answers with raw HTTP/1.1 bytes and records what the client
# wrote, so what goes on the wire is read from the record. Nothing is dialed
# and nothing waits on a clock.
#
# A scripted stream carries no TLS, so Rust's "a server whose certificate does
# not chain to the roots it was given is refused" is in tests/test_tls_roots.mojo,
# a real handshake over a socketpair against the client's TLS configuration;
# here `https_web` refuses a PEM text with no certificate.
# One test has no Rust counterpart: Rust's `Web` writes into a `Write`, this
# port writes a 200's body into the new file `to_file`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from http_core.transport.scripted import ScriptedConnector, ScriptedStream
from runtime_paths import test_tmpdir

from hostkeeper_config import debug_str
from hostkeeper_coordinator_update.contract import REPO
from hostkeeper_coordinator_update.files import join, make_dirs, path_exists, read_text
from hostkeeper_coordinator_update.ports import Answer, Get, PortError, Release, StoredAsset
from hostkeeper_coordinator_update.public import API_JSON, PublicReleases, USER_AGENT
from hostkeeper_coordinator_update.web import ClientWeb, https_web

comptime Wire = ClientWeb[ScriptedConnector]
"""The client under test."""
comptime Captures = List[ArcPointer[List[UInt8]]]
"""What the client wrote to each scripted stream, in dial order."""


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _text(bytes: List[UInt8]) -> String:
    """The bytes as text (the wire here is ASCII)."""
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _reply(status: Int, reason: String, headers: String, body: String) -> String:
    """One raw HTTP/1.1 answer: `headers` is each header with its CRLF."""
    return (
        "HTTP/1.1 "
        + String(status)
        + " "
        + reason
        + "\r\n"
        + headers
        + "content-length: "
        + String(body.byte_length())
        + "\r\n\r\n"
        + body
    )


def _wire(replies: List[String], mut captures: Captures) -> Wire:
    """A client whose dials get the scripted answers `replies`, in order; the
    bytes it writes to each are recorded in `captures`."""
    var connector = ScriptedConnector()
    for i in range(len(replies)):
        var shared = ArcPointer[List[UInt8]](List[UInt8]())
        captures.append(ArcPointer[List[UInt8]](copy=shared))
        var stream = ScriptedStream.from_read_script_with_capture(_bytes(replies[i]), shared)
        if i == 0:
            # `with_stream_tls` reports a TLS connection, which an `https://`
            # URL needs of its connector; the bytes still flow in the clear.
            connector = ScriptedConnector.with_stream_tls(stream^)
        else:
            connector.arm_next(stream^)
    return Wire(connector^)


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = _one(a)
    out.append(b)
    return out^


def _request(captures: Captures, i: Int) -> String:
    """What the client wrote to the `i`th stream, in lower case (header names
    go out in lower case, and their case is not what is tested)."""
    return _text(captures[i][]).lower()


def _request_line(captures: Captures, i: Int) -> String:
    var text = _text(captures[i][])
    var end = text.find("\r\n").or_else(-1)
    if end < 0:
        return text^
    return String(text[byte=:end])


def _count(text: String, needle: String) -> Int:
    var n = 0
    var at = text.find(needle).or_else(-1)
    while at >= 0:
        n += 1
        at = text.find(needle, at + needle.byte_length()).or_else(-1)
    return n


def _get(
    mut web: Wire, url: String, etag: Optional[String], limit: Optional[UInt64]
) raises PortError -> Answer:
    return web.get(Get(url.copy(), String(API_JSON), etag.copy(), limit.copy()), Optional[String]())


def _refusal(mut web: Wire, url: String, limit: Optional[UInt64]) raises -> PortError:
    """The error of one GET that got no answer."""
    try:
        _ = _get(web, url, Optional[String](), limit)
    except e:
        return e.copy()
    raise Error("the request was not refused: " + url)


def _list_json() -> String:
    return (
        '[{"assets":[{"digest":null,"name":"SHA256SUMS"}],"draft":false,"tag_name":"v0.1.219",'
        '"target_commitish":"0771c30f87f375ffd8b39e8b4630cd6ea377b764"}]'
    )


def _releases() -> List[Release]:
    var assets = List[StoredAsset]()
    assets.append(StoredAsset(String("SHA256SUMS"), Optional[String]()))
    var out = List[Release]()
    out.append(
        Release(String("v0.1.219"), String("0771c30f87f375ffd8b39e8b4630cd6ea377b764"), False, assets^)
    )
    return out^


# Proves: the client sends Accept, If-None-Match and its User-Agent and no
# Authorization; it reads the status, the ETag and the limit's headers; it
# gives the body of a 200 and of nothing else; and it follows an https redirect
# to its target. Catches: a credential or a second User-Agent sent, a header
# not read, a body kept for a 403, a redirect not followed.
def test_the_https_client_sends_no_credential_reads_the_headers_and_writes_only_a_200_body() raises:
    var replies = List[String]()
    replies.append(
        _reply(
            200,
            "OK",
            'etag: W/"e"\r\nx-ratelimit-remaining: 41\r\nx-ratelimit-reset: 1794337278\r\n',
            "the body",
        )
    )
    replies.append(_reply(403, "Forbidden", "x-ratelimit-remaining: 0\r\nretry-after: 60\r\n", "rate limited"))
    replies.append(_reply(302, "Found", "location: https://127.0.0.1/list\r\n", ""))
    replies.append(_reply(200, "OK", "", "the body"))
    var captures = Captures()
    var web = _wire(replies, captures)

    var first = _get(
        web,
        "https://127.0.0.1/list",
        Optional[String](String('W/"d"')),
        Optional[UInt64](UInt64(64)),
    )
    assert_equal(first.head.status, 200)
    assert_equal(first.head.etag.value(), 'W/"e"')
    assert_equal(first.head.remaining.value(), "41")
    assert_equal(first.head.reset.value(), "1794337278")
    assert_false(Bool(first.head.retry_after))
    assert_equal(_text(first.body), "the body")
    var sent = _request(captures, 0)
    assert_equal(_request_line(captures, 0), "GET /list HTTP/1.1")
    assert_true(sent.find("accept: " + String(API_JSON) + "\r\n").or_else(-1) >= 0, sent)
    assert_true(sent.find('if-none-match: w/"d"\r\n').or_else(-1) >= 0, sent)
    assert_true(sent.find("user-agent: " + String(USER_AGENT) + "\r\n").or_else(-1) >= 0, sent)
    assert_equal(_count(sent, "user-agent:"), 1)
    assert_equal(sent.find("authorization").or_else(-1), -1)

    var limited = _get(web, "https://127.0.0.1/limited", Optional[String](), Optional[UInt64]())
    assert_equal(limited.head.status, 403)
    assert_equal(limited.head.remaining.value(), "0")
    assert_equal(limited.head.retry_after.value(), "60")
    assert_equal(len(limited.body), 0)
    assert_equal(_request(captures, 1).find("if-none-match").or_else(-1), -1)

    var moved = _get(web, "https://127.0.0.1/moved", Optional[String](), Optional[UInt64]())
    assert_equal(moved.head.status, 200)
    assert_equal(_text(moved.body), "the body")
    assert_equal(_request_line(captures, 2), "GET /moved HTTP/1.1")
    assert_equal(_request_line(captures, 3), "GET /list HTTP/1.1")
    for i in range(len(captures)):
        assert_equal(_request(captures, i).find("authorization").or_else(-1), -1)


# Proves: a redirect to http://, and a body one byte longer than the request's
# limit, are errors naming the request, not answers (a body of exactly the
# limit is read); a URL that is not https:// is never fetched (nothing is
# written to any connection). Catches: a downgrade to plain http followed, a
# limit off by one in either direction, a plain http URL dialed.
def test_the_https_client_refuses_plain_http_and_a_body_over_its_limit() raises:
    var replies = List[String]()
    replies.append(_reply(302, "Found", "location: http://127.0.0.1/x\r\n", ""))
    replies.append(_reply(200, "OK", "", "0123456789"))
    replies.append(_reply(200, "OK", "", "0123456789"))
    var captures = Captures()
    var web = _wire(replies, captures)

    var plain = "https://127.0.0.1/plain"
    var err = _refusal(web, plain, Optional[UInt64]())
    assert_equal(err.what, "GET " + plain)
    assert_true(err.why.byte_length() > 0)
    assert_equal(_request_line(captures, 0), "GET /plain HTTP/1.1")

    var direct = "http://127.0.0.1/x"
    var err2 = _refusal(web, direct, Optional[UInt64]())
    assert_true(String(err2).startswith("GET " + direct + ": "), String(err2))
    assert_equal(len(captures[1][]), 0, "nothing was dialed for a URL that is not https://")

    var long = "https://127.0.0.1/long"
    var over = _refusal(web, long, Optional[UInt64](UInt64(9)))
    assert_equal(String(over), "GET " + long + ": the body is longer than 9 bytes")
    var exact = _get(web, long, Optional[String](), Optional[UInt64](UInt64(10)))
    assert_equal(exact.head.status, 200)
    assert_equal(_text(exact.body), "0123456789")


def _https_error(pem: String) raises -> PortError:
    try:
        _ = https_web(pem)
    except e:
        return e.copy()
    raise Error("a PEM text with no certificate was accepted")


# Proves: `https_web` refuses a PEM text with no certificate (a key alone, or
# nothing), so the client never starts with nothing to trust. Catches: a client
# built over an empty or certificate-less bundle.
def test_https_web_refuses_a_pem_with_no_certificate() raises:
    var key = "-----BEGIN PRIVATE KEY-----\nMC4CAQAwBQYDK2VwBCIEIHVk\n-----END PRIVATE KEY-----\n"
    for round in range(2):
        var pem = String() if round == 0 else key.copy()
        var err = _https_error(pem)
        assert_equal(err.what, "TLS roots")
        assert_equal(err.why, "no certificate could be read")


# Proves, end to end over the scripted connection: the list's 200 and its
# ETag, the 304 of the next run with nothing kept changed, and an asset whose
# download URL redirects to storage, with no request carrying a credential.
# Catches: the client and `PublicReleases` disagreeing on the request, the
# conditional request, or the redirect.
def test_the_public_releases_read_github_over_https_with_no_token() raises:
    var list_head = 'etag: W/"1"\r\n'
    var replies = List[String]()
    replies.append(_reply(200, "OK", list_head, _list_json()))
    replies.append(_reply(304, "Not Modified", list_head, ""))
    replies.append(_reply(302, "Found", "location: https://127.0.0.1/storage/sums\r\n", ""))
    replies.append(_reply(200, "OK", "", "the sums"))
    var captures = Captures()
    var web = _wire(replies, captures)
    var dir = join(test_tmpdir(), "cu-https-e2e")
    make_dirs(dir, "make " + dir)
    var releases = PublicReleases[Wire](web^, "https://127.0.0.1", "https://127.0.0.1", dir)
    assert_true(releases.list(String(REPO)) == _releases())
    assert_true(releases.list(String(REPO)) == _releases())
    releases.download(String(REPO), "v0.1.219", "SHA256SUMS", dir)
    assert_equal(read_text(join(dir, "SHA256SUMS")), "the sums")
    var list_line = "GET /repos/komira-ai/hostkeeper/releases?per_page=100 HTTP/1.1"
    assert_equal(_request_line(captures, 0), list_line)
    assert_equal(_request_line(captures, 1), list_line)
    assert_equal(_request_line(captures, 2), "GET /komira-ai/hostkeeper/releases/download/v0.1.219/SHA256SUMS HTTP/1.1")
    assert_equal(_request_line(captures, 3), "GET /storage/sums HTTP/1.1")
    assert_equal(_request(captures, 0).find("if-none-match").or_else(-1), -1)
    assert_true(_request(captures, 1).find('if-none-match: w/"1"\r\n').or_else(-1) >= 0)
    for i in range(len(captures)):
        assert_equal(_request(captures, i).find("authorization").or_else(-1), -1)


# Proves: the body of a 200 goes into the new file `to_file` and into no
# answer; the body of any other status goes nowhere and creates no file; a file
# that is there already is never overwritten. Catches: a body of a 404 written
# as the asset, a body returned as well as written, an existing file truncated.
def test_the_https_client_writes_a_200_body_to_the_new_file_and_no_other() raises:
    var replies = List[String]()
    replies.append(_reply(200, "OK", "", "the asset"))
    replies.append(_reply(404, "Not Found", "", "not here"))
    replies.append(_reply(200, "OK", "", "again"))
    var captures = Captures()
    var web = _wire(replies, captures)
    var dir = join(test_tmpdir(), "cu-https-file")
    make_dirs(dir, "make " + dir)
    var asset = join(dir, "asset")
    var got = web.get(
        Get(String("https://127.0.0.1/asset"), String("application/octet-stream"), Optional[String](), Optional[UInt64]()),
        Optional[String](asset),
    )
    assert_equal(got.head.status, 200)
    assert_equal(len(got.body), 0)
    assert_equal(read_text(asset), "the asset")

    var absent = join(dir, "absent")
    var refused = web.get(
        Get(String("https://127.0.0.1/absent"), String("application/octet-stream"), Optional[String](), Optional[UInt64]()),
        Optional[String](absent),
    )
    assert_equal(refused.head.status, 404)
    assert_false(path_exists(absent))

    var failed = False
    try:
        _ = web.get(
            Get(String("https://127.0.0.1/asset"), String("application/octet-stream"), Optional[String](), Optional[UInt64]()),
            Optional[String](asset),
        )
    except e:
        failed = True
        assert_equal(e.what, "GET https://127.0.0.1/asset")
    assert_true(failed)
    assert_equal(read_text(asset), "the asset")


def test_the_https_client_refuses_a_url_with_credentials_and_dials_nothing() raises:
    """A URL carrying a user name and password is refused whole, naming the
    request, and nothing is written to any connection."""
    var replies = List[String]()
    replies.append(_reply(200, "OK", "", "secret"))
    var captures = Captures()
    var web = _wire(replies, captures)
    var url = "https://user:pw@127.0.0.1/x"
    var err = _refusal(web, url, Optional[UInt64]())
    assert_equal(String(err), "GET " + url + ": a URL with credentials is not fetched")
    assert_equal(len(captures[0][]), 0)


def test_the_https_client_stops_after_five_redirects() raises:
    """A chain of redirects is followed five times and the sixth is refused as
    `too many redirects`, naming the first request."""
    var replies = List[String]()
    for _ in range(6):
        replies.append(_reply(302, "Found", "location: https://127.0.0.1/loop\r\n", ""))
    var captures = Captures()
    var web = _wire(replies, captures)
    var url = "https://127.0.0.1/loop"
    var err = _refusal(web, url, Optional[UInt64]())
    assert_equal(String(err), "GET " + url + ": too many redirects")
    assert_equal(len(captures), 6)


def test_the_https_client_refuses_a_redirect_it_cannot_resolve() raises:
    """A redirect to a path-relative location, or to a host with no path, is
    refused naming the location as written; it is not guessed at."""
    var replies = List[String]()
    replies.append(_reply(302, "Found", "location: relative/page\r\n", ""))
    replies.append(_reply(302, "Found", "location: https://127.0.0.1\r\n", ""))
    var captures = Captures()
    var web = _wire(replies, captures)
    var first = "https://127.0.0.1/a"
    var err = _refusal(web, first, Optional[UInt64]())
    assert_equal(String(err), "GET " + first + ": cannot follow the redirect to " + debug_str("relative/page"))
    var second = "https://127.0.0.1/b"
    var err2 = _refusal(web, second, Optional[UInt64]())
    assert_equal(String(err2), "GET " + second + ": cannot follow the redirect to " + debug_str("https://127.0.0.1"))


def test_the_https_client_refuses_a_body_cut_short() raises:
    """A 200 whose connection ends before the length it announced is an error
    naming the request, not a shorter answer."""
    var replies = List[String]()
    replies.append("HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nabc")
    var captures = Captures()
    var web = _wire(replies, captures)
    var url = "https://127.0.0.1/cut"
    var err = _refusal(web, url, Optional[UInt64]())
    assert_equal(err.what, "GET " + url)
    assert_true(err.why.byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
