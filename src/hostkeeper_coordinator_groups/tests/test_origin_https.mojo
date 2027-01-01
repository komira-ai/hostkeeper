# =============================================================================
# test_origin_https.mojo -- the URL of a repository origin, the TLS client that trusts the roots it is given, and a fetch.
# =============================================================================
#
# Ports `an_origin_url_names_the_host_the_port_and_the_target_of_a_path`, `an_origin_url_that_is_not_an_https_base_is_refused`,
# `a_tls_client_with_no_usable_root_is_refused` and the failing half of
# `the_production_dial_connects_to_a_listener_and_fails_where_none_listens` of
# crates/hostkeeper-coordinator/src/origin_https_tests.rs. Roots that are a Rust `Vec` of certificates there are a PEM file here
# (`Roots.given(path)`), as `hostkeeper_oidc` names them: an empty one, a file holding no certificate and a file that is not
# there. The fetch of `ClientOrigin` is over komira's `ScriptedConnector` with a stream that reports TLS, as the tests of
# `hostkeeper_coordinator_update` run their HTTPS client.
#
# Not ported: the half of the production dial test that connects to a listener and completes a connection: a TLS handshake needs
# a server with a certificate, which komira's own tests of its TLS client run. `rustls`'s certificate parsing (a `Vec` of
# `CertificateDer`) is komira's.
# =============================================================================

from std.memory import ArcPointer
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.reactor.socket_setup import inet_loopback_be
from async_rt.runtime.tcp_stream import TcpListener
from http_core.transport.scripted import ScriptedConnector, ScriptedStream
from runtime_paths import test_tmpdir

from hostkeeper_oidc.https import Roots

from hostkeeper_coordinator_groups.origin_https import ClientOrigin, OriginTlsError, https_origin
from hostkeeper_coordinator_groups.origin_url import OriginUrl, OriginUrlError
from hostkeeper_coordinator_groups.seams import ReadError


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _text(bytes: List[UInt8]) -> String:
    var out = String()
    for i in range(len(bytes)):
        out += chr(Int(bytes[i]))
    return out^


def _reply(status: String, body: String) -> String:
    return "HTTP/1.1 " + status + "\r\ncontent-length: " + String(body.byte_length()) + "\r\nconnection: close\r\n\r\n" + body


def _refusal(text: String) raises -> OriginUrlError:
    try:
        _ = OriginUrl.parse(text)
    except e:
        return e.copy()
    raise Error("the URL was not refused: " + text)


def _check(text: String, host: String, port: Int, authority: String, target: String) raises:
    var parsed = OriginUrl.parse(text)
    assert_equal(parsed.host(), host)
    assert_equal(parsed.port(), port)
    assert_equal(parsed.authority(), authority)
    assert_equal(parsed.target("x/y"), target)
    assert_equal(parsed.server(), host)


# Proves the URLs an origin may have: `https://` with a host a certificate can be checked for and no user, query or fragment;
# the port defaults to 443; a request's target is the base path, a `/` and the path asked for, whatever final `/` the base had.
# Catches a base that doubles or drops a `/`, an authority that loses its port, and a default port other than 443.
def test_an_origin_url_names_the_host_the_port_and_the_target_of_a_path() raises:
    _check("https://origin.example", "origin.example", 443, "origin.example", "/x/y")
    _check("https://origin.example/", "origin.example", 443, "origin.example", "/x/y")
    _check("https://origin.example:8443/debian/", "origin.example", 8443, "origin.example:8443", "/debian/x/y")
    _check("https://192.0.2.7/a/b", "192.0.2.7", 443, "192.0.2.7", "/a/b/x/y")


# Proves every URL an origin may not have is refused with the reason that names it, and the message of each reason.
# Catches a plain `http://` origin, a user, query or fragment taken into the base, and a host TLS cannot verify a certificate for.
def test_an_origin_url_that_is_not_an_https_base_is_refused() raises:
    var not_https = List[String]()
    not_https.append("http://origin.example")
    not_https.append("ftp://origin.example")
    not_https.append("/debian")
    not_https.append("origin.example")
    for i in range(len(not_https)):
        assert_true(_refusal(not_https[i]) == OriginUrlError(OriginUrlError.NOT_HTTPS, not_https[i]))
    var not_url = List[String]()
    not_url.append("not a url")
    not_url.append("https://")
    for i in range(len(not_url)):
        assert_true(_refusal(not_url[i]) == OriginUrlError(OriginUrlError.NOT_URL, not_url[i]))
    assert_true(_refusal("https://[::1]/debian") == OriginUrlError(OriginUrlError.HOST, String("https://[::1]/debian")))
    var not_base = List[String]()
    not_base.append("https://user@origin.example")
    not_base.append("https://origin.example/?v=1")
    not_base.append("https://origin.example/#top")
    for i in range(len(not_base)):
        assert_true(_refusal(not_base[i]) == OriginUrlError(OriginUrlError.NOT_BASE, not_base[i]))
    assert_equal(
        String(OriginUrlError(OriginUrlError.NOT_HTTPS, String("http://origin.example"))),
        '"http://origin.example" is not an https:// URL: an origin is fetched over HTTPS only',
    )
    assert_equal(String(OriginUrlError(OriginUrlError.NOT_URL, String("not a url"))), '"not a url" is not a URL')
    assert_equal(
        String(OriginUrlError(OriginUrlError.HOST, String("https://[::1]"))),
        '"https://[::1]" names no host a certificate can be checked for',
    )
    assert_equal(
        String(OriginUrlError(OriginUrlError.NOT_BASE, String("https://u@origin.example"))),
        '"https://u@origin.example" has a user, a query or a fragment: an origin\'s URL is a base URL',
    )


# Proves a TLS client with no root it can trust is refused at its making (every fetch would fail at the handshake, which a start
# should say instead): a PEM file with no certificate, an empty one and a file that is not there.
# Catches a client made over an empty root store.
def test_a_tls_client_with_no_usable_root_is_refused() raises:
    var none = test_tmpdir() + "/origin_no_roots.pem"
    Path(none).write_text("nothing to trust here\n")
    var empty = test_tmpdir() + "/origin_empty_roots.pem"
    Path(empty).write_text("")
    var paths = List[String]()
    paths.append(none)
    paths.append(empty)
    paths.append(test_tmpdir() + "/origin_missing_roots.pem")
    for i in range(len(paths)):
        var caught = Optional[OriginTlsError]()
        try:
            _ = https_origin(Roots.given(paths[i]))
        except e:
            caught = Optional[OriginTlsError](e.copy())
        assert_true(Bool(caught))
        assert_equal(caught.value().kind, OriginTlsError.NO_ROOTS)
        assert_equal(String(caught.value()), "no trusted root certificates for fetching from a repository origin")
    assert_equal(
        String(OriginTlsError(OriginTlsError.TLS, String("why"))), "the TLS client configuration: why"
    )


# Proves the client over the system roots is made, and a fetch from a port nothing listens on is a connect failure, not a
# status or a hang.
# Catches a dial that hides a refused connection.
def test_the_production_dial_fails_where_nothing_listens() raises:
    var listener = TcpListener.bind(inet_loopback_be(), UInt16(0), Int32(8))
    var port = listener.local_port()
    _ = listener^
    var origin = https_origin(Roots.system())
    var base = OriginUrl.parse("https://127.0.0.1:" + String(port) + "/debian")
    var why = Optional[ReadError]()
    try:
        _ = origin.get(base, "x", Optional[String](), 100, 30)
    except e:
        why = Optional[ReadError](e.copy())
    assert_true(Bool(why))
    assert_true(why.value() == ReadError(ReadError.CONNECT))


# Proves a fetch is one GET of the base path and the path asked for, to the origin's host and port, sent with the coordinator's
# user agent and `Connection: close`, and answers the body of the 200; a 404 is its status; a body over the most is `TOO_LARGE`.
# Catches a request to the wrong path (a doubled or dropped `/`), and a body taken from a failed answer.
def test_a_fetch_is_one_get_of_the_base_and_the_path() raises:
    var shared = ArcPointer[List[UInt8]](List[UInt8]())
    var stream = ScriptedStream.from_read_script_with_capture(_bytes(_reply("200 OK", "the file")), shared)
    var connector = ScriptedConnector.with_stream_tls(stream^)
    var missing = ArcPointer[List[UInt8]](List[UInt8]())
    connector.arm_next(ScriptedStream.from_read_script_with_capture(_bytes(_reply("404 Not Found", "no")), missing))
    var big = ArcPointer[List[UInt8]](List[UInt8]())
    connector.arm_next(ScriptedStream.from_read_script_with_capture(_bytes(_reply("200 OK", "0123456789")), big))
    var origin = ClientOrigin[ScriptedConnector](connector^)
    var base = OriginUrl.parse("https://origin.example:8443/debian/")
    var body = origin.get(base, "dists/stable/Release", Optional[String](), 1000, 30)
    assert_equal(_text(body), "the file")
    var head = _text(shared[]).lower()
    assert_true(head.startswith("get /debian/dists/stable/release http/1.1\r\n"))
    assert_true("\r\nhost: origin.example:8443\r\n" in head)
    assert_true("\r\nuser-agent: hostkeeper-coordinator\r\n" in head)
    assert_true("\r\nconnection: close\r\n" in head)

    var gone = Optional[ReadError]()
    try:
        _ = origin.get(base, "x", Optional[String](), 1000, 30)
    except e:
        gone = Optional[ReadError](e.copy())
    assert_true(gone.value() == ReadError.status(404))
    var large = Optional[ReadError]()
    try:
        _ = origin.get(base, "x", Optional[String](), 4, 30)
    except e:
        large = Optional[ReadError](e.copy())
    assert_true(large.value() == ReadError.too_large(4))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
