# =============================================================================
# test_json_stand_in.mojo -- the JSON stand-in coordinator, held to what a client sees and what the stand-in records.
# =============================================================================
#
# A stand-in on the I/O lane serves scripted replies on 127.0.0.1 at a port the kernel picks; the client is komira's
# `HttpClient` over its `ClientTlsConnector`, the classes hostkeeper dials with. What is checked: one reply per
# connection in order, every request recorded whole, the client's certificate chain and SNI recorded, a pair replaced
# on disk presented by the next request, a client with no certificate served and recorded with an empty chain, the
# handshakes a client or the stand-in refuses recorded as not completed, each way a reply ends the connection, and the
# two ways a stand-in nobody calls ends (the stop flag, the spin cap). No test waits for a clock.
# =============================================================================

from std.os import makedirs
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import X509Certificate, chain_verify, x509_parse_certificate
from http_client.client_tls import ClientIdentity

from hostkeeper_testkit.json_stand_in import (
    CLOSE_DROP,
    CLOSE_GARBAGE,
    CLOSE_NOTIFY,
    JsonReply,
    JsonSeen,
    garbage_record,
    serve_json,
)
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_client import Answer, TlsClient
from hostkeeper_testkit.tls_pki import TestPki
from runtime_paths import test_tmpdir


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


def _localhost() -> List[String]:
    var out = List[String]()
    out.append("localhost")
    return out^


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/json_stand_in_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _ok_close() -> JsonReply:
    """A reply that says the connection ends, so one client reuses nothing across requests."""
    return JsonReply.raw(_bytes("HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"))


def _civil(secs: Int) -> Tuple[UInt16, UInt8, UInt8, UInt8, UInt8, UInt8]:
    """The UTC calendar time of `secs` since the epoch, for komira's chain check."""
    var days = secs // 86400
    var rest = secs - days * 86400
    var z = days + 719468
    var era = z // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var day = doy - (153 * mp + 2) // 5 + 1
    var month = mp + 3 if mp < 10 else mp - 9
    var year = yoe + era * 400 + (1 if month <= 2 else 0)
    return (
        UInt16(year),
        UInt8(month),
        UInt8(day),
        UInt8(rest // 3600),
        UInt8((rest % 3600) // 60),
        UInt8(rest % 60),
    )


def _get(trust_pem: String, url: String) raises -> Answer:
    """One GET of `url` by a new client trusting `trust_pem` alone."""
    var client = TlsClient(trust_pem)
    return client.get(url)


def _post(trust_pem: String, url: String, body: String) raises -> Answer:
    """One POST of `body` to `url` by a new client trusting `trust_pem` alone."""
    var client = TlsClient(trust_pem)
    return client.post(url, body)


def _identity_of(files_cert: String, files_key: String) -> Optional[ClientIdentity]:
    return Optional[ClientIdentity](ClientIdentity(files_cert.copy(), files_key.copy()))


# Proves the stand-in answers one reply per connection in the order scripted, and records each request whole: the
# request line, a header, the body and the SNI. Catches replies out of order, a body cut short or a request line lost.
def test_the_stand_in_answers_one_reply_per_connection_in_order_and_records_each_request() raises:
    var pki = TestPki()
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(JsonReply.http(200, "{\"n\":1}"))
    replies.append(JsonReply.http(409, "{\"n\":2}"))
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^)
    var url = serving.endpoint()
    var first = _get(pki.ca_pem(), url + "/one")
    var second = _post(pki.ca_pem(), url + "/two", "{\"a\":1}")
    var seen = serving.finish()
    rt.shutdown()
    assert_equal(first.status, 200)
    assert_equal(first.body, "{\"n\":1}")
    assert_equal(second.status, 409)
    assert_equal(second.body, "{\"n\":2}")
    assert_equal(len(seen), 2)
    assert_true(seen[0].handshook)
    assert_equal(seen[0].request_line(), "GET /one HTTP/1.1")
    assert_equal(len(seen[0].body), 0)
    assert_equal(seen[1].request_line(), "POST /two HTTP/1.1")
    assert_equal(seen[1].header("Content-Type"), "application/json")
    assert_equal(seen[1].header("content-length"), "7")
    assert_true(seen[1].body == _bytes("{\"a\":1}"))
    assert_true(seen[1].head_text().startswith("POST /two HTTP/1.1\r\n"))
    assert_equal(seen[1].sni, "localhost")
    assert_equal(len(seen[1].client_chain), 0)
    assert_equal(len(seen[1].peer_leaf()), 0)


# Proves a client that presents a certificate is recorded with its chain, leaf first, byte for byte. Catches a chain
# that is empty or another certificate's.
def test_it_records_the_clients_certificate_chain_leaf_first() raises:
    var dir = _scratch("chain")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var files = pki.write_pair(pair, dir, "host")
    var ca_file = pki.write_ca(dir, "ca.pem")
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](ca_file.copy()), replies^)
    var client = TlsClient(pki.ca_pem(), _identity_of(files.cert_path, files.key_path))
    var answer = client.get(serving.endpoint() + "/")
    var seen = serving.finish()
    rt.shutdown()
    assert_equal(answer.status, 200)
    assert_equal(len(seen), 1)
    assert_equal(len(seen[0].client_chain), 1)
    assert_true(seen[0].peer_leaf() == pair.cert_der)


# Proves a pair replaced on disk between two requests is the one the next request presents. Catches a client or a
# stand-in that keeps showing the first pair.
def test_a_pair_replaced_on_disk_is_the_one_the_next_request_presents() raises:
    var dir = _scratch("replaced")
    var pki = TestPki()
    var first = pki.host_pair("web-1")
    var second = pki.host_pair("web-1")
    var files = pki.write_pair(first, dir, "host")
    var ca_file = pki.write_ca(dir, "ca.pem")
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](ca_file.copy()), replies^)
    var client = TlsClient(pki.ca_pem(), _identity_of(files.cert_path, files.key_path))
    _ = client.get(serving.endpoint() + "/1")
    _ = pki.write_pair(second, dir, "host")
    _ = client.get(serving.endpoint() + "/2")
    var seen = serving.finish()
    rt.shutdown()
    assert_equal(len(seen), 2)
    assert_true(seen[0].peer_leaf() == first.cert_der)
    assert_true(seen[1].peer_leaf() == second.cert_der)
    assert_false(first.cert_der == second.cert_der)


# Proves that with a client CA a client with no certificate is served and recorded with an empty chain (the
# certificate is optional). Catches a test that expects the stand-in to refuse such a client.
def test_a_client_without_a_certificate_is_served_and_recorded_with_an_empty_chain() raises:
    var dir = _scratch("optional")
    var pki = TestPki()
    var ca_file = pki.write_ca(dir, "ca.pem")
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](ca_file.copy()), replies^)
    var answer = _get(pki.ca_pem(), serving.endpoint() + "/")
    var seen = serving.finish()
    rt.shutdown()
    assert_equal(answer.status, 200)
    assert_true(seen[0].handshook)
    assert_equal(len(seen[0].client_chain), 0)


# Proves a client certificate of another CA fails the handshake, which is recorded as not completed with nothing
# else, and that the connection still used up its reply. Catches a stand-in that accepts any client certificate.
def test_a_client_certificate_of_another_ca_fails_the_handshake_and_is_recorded_unshaken() raises:
    var dir = _scratch("another_ca")
    var pki = TestPki()
    var other = TestPki()
    var stranger = other.host_pair("web-1")
    var files = other.write_pair(stranger, dir, "host")
    var ca_file = pki.write_ca(dir, "ca.pem")
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](ca_file.copy()), replies^)
    var client = TlsClient(pki.ca_pem(), _identity_of(files.cert_path, files.key_path))
    var served = False
    try:
        var answer = client.get(serving.endpoint() + "/")
        served = answer.status == 200
    except:
        served = False
    var seen = serving.finish()
    rt.shutdown()
    assert_false(served)
    assert_equal(len(seen), 1)
    assert_false(seen[0].handshook)
    assert_equal(len(seen[0].head), 0)
    assert_equal(len(seen[0].client_chain), 0)


# Proves a client that does not trust the server's certificate refuses it, and the stand-in records the handshake as
# not completed. Catches a certificate presented that a client trusting another CA would accept.
def test_a_client_that_distrusts_the_server_certificate_is_recorded_unshaken() raises:
    var pki = TestPki()
    var other = TestPki()
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^)
    var refused = String()
    try:
        _ = _get(other.ca_pem(), serving.endpoint() + "/")
    except e:
        refused = String(e)
    var seen = serving.finish()
    rt.shutdown()
    assert_true(refused.find("handshake failed").or_else(-1) >= 0)
    assert_equal(len(seen), 1)
    assert_false(seen[0].handshook)
    assert_equal(seen[0].sni, "")


# Proves an impostor certificate (made for client authentication only) is not a server's: the TLS layer of the pin does
# not look at the extended key usage, so the check a client makes is komira's chain check, which refuses it for the
# missing serverAuth. Catches an impostor identity that is also good as a server's.
def test_a_server_certificate_for_client_authentication_only_is_refused() raises:
    var pki = TestPki()
    var impostor = pki.impostor_server_identity(_localhost())
    var anchors = List[X509Certificate]()
    anchors.append(x509_parse_certificate(Span(pki.ca_der())))
    var chain = List[X509Certificate]()
    chain.append(x509_parse_certificate(Span(impostor.cert_der)))
    var inside = _civil(Int(pki.clock.now_unix()) + 60)
    var refused = String()
    try:
        _ = chain_verify(chain, anchors, inside)
    except e:
        refused = String(e)
    assert_true(refused.find("serverAuth").or_else(-1) >= 0)
    var proper = pki.server_identity(_localhost())
    var good = List[X509Certificate]()
    good.append(x509_parse_certificate(Span(proper.cert_der)))
    assert_true(chain_verify(good, anchors, inside))



# Proves a hang-up reply reads the request and writes nothing, and the client sees no answer. Catches a stand-in that
# answers a reply that says it does not.
def test_a_hang_up_reply_reads_the_request_and_answers_nothing() raises:
    var pki = TestPki()
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(JsonReply.no_answer())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^)
    var failed = False
    try:
        _ = _get(pki.ca_pem(), serving.endpoint() + "/x")
    except:
        failed = True
    var seen = serving.finish()
    rt.shutdown()
    assert_true(failed)
    assert_equal(len(seen), 1)
    assert_equal(seen[0].request_line(), "GET /x HTTP/1.1")


# Proves a raw reply is written byte for byte: a 204 with no body reaches the client as that status and an empty body.
# Catches a stand-in that adds to or reshapes the bytes it is given.
def test_a_raw_reply_is_written_byte_for_byte() raises:
    var pki = TestPki()
    var rt = lane()
    var bytes = _bytes("HTTP/1.1 204 No Content\r\nconnection: close\r\n\r\n")
    var reply = JsonReply.raw(bytes.copy())
    assert_true(reply.bytes == bytes)
    assert_equal(reply.close, CLOSE_NOTIFY)
    assert_false(reply.hang_up)
    var replies = List[JsonReply]()
    replies.append(reply^)
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^)
    var answer = _get(pki.ca_pem(), serving.endpoint() + "/")
    _ = serving.finish()
    rt.shutdown()
    assert_equal(answer.status, 204)
    assert_equal(answer.body, "")


# Proves the HTTP reply helper writes the status line, the two headers and the body exactly as the Rust helper does,
# and the other constructors set their fields. Catches a header spelled or ordered differently, or a length that
# counts characters of a body that has others.
def test_the_http_reply_is_the_bytes_of_the_rust_helper() raises:
    var reply = JsonReply.http(404, "{\"a\":1}")
    var expected = "HTTP/1.1 404 X\r\ncontent-type: application/json\r\ncontent-length: 7\r\n\r\n{\"a\":1}"
    assert_true(reply.bytes == _bytes(expected))
    assert_equal(reply.close, CLOSE_NOTIFY)
    assert_false(reply.hang_up)
    var dropped = JsonReply.http(200, "é", CLOSE_DROP)
    assert_equal(dropped.close, CLOSE_DROP)
    assert_true(String(unsafe_from_utf8=Span(dropped.bytes)).find("content-length: 2\r\n").or_else(-1) >= 0)
    var none = JsonReply.no_answer()
    assert_true(none.hang_up)
    assert_equal(len(none.bytes), 0)
    var record = garbage_record()
    assert_equal(len(record), 37)
    assert_equal(Int(record[0]), 0x17)
    assert_equal(Int(record[4]), 0x20)
    var nobody = JsonSeen.unshaken()
    assert_false(nobody.handshook)
    assert_equal(len(nobody.peer_leaf()), 0)


# Proves each way a reply ends the connection leaves the client the answer its length gave (a close with no TLS close
# included), and the stand-in records the request. Catches a close that loses the reply, or a garbage record that fails
# the stand-in itself.
def test_each_close_ends_the_connection_after_the_reply_as_named() raises:
    var pki = TestPki()
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(JsonReply.http(200, "ok", CLOSE_NOTIFY))
    replies.append(JsonReply.http(200, "ok", CLOSE_DROP))
    replies.append(JsonReply.http(200, "ok", CLOSE_GARBAGE))
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^)
    var notified = _get(pki.ca_pem(), serving.endpoint() + "/a")
    var dropped = _get(pki.ca_pem(), serving.endpoint() + "/b")
    try:
        _ = _get(pki.ca_pem(), serving.endpoint() + "/c")
    except:
        pass
    var seen = serving.finish()
    rt.shutdown()
    assert_equal(notified.body, "ok")
    assert_equal(dropped.body, "ok")
    assert_equal(len(seen), 3)
    assert_equal(seen[2].request_line(), "GET /c HTTP/1.1")


# Proves a stand-in nobody calls ends when cancelled, with nothing seen. Catches a cancel that waits for a client.
def test_cancel_ends_a_stand_in_nobody_called_with_nothing_seen() raises:
    var pki = TestPki()
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^)
    var seen = serving.cancel()
    rt.shutdown()
    assert_equal(len(seen), 0)


# Proves a stand-in nobody calls gives up at its spin cap with the testkit's text. Catches a server that waits for
# ever.
def test_a_stand_in_nobody_called_gives_up_at_the_spin_cap() raises:
    var pki = TestPki()
    var rt = lane()
    var replies = List[JsonReply]()
    replies.append(_ok_close())
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), replies^, 1000)
    var refused = String()
    try:
        _ = serving.finish()
    except e:
        refused = String(e)
    rt.shutdown()
    assert_equal(refused, "stand-in: no client connected")


# Proves two stand-ins serve at once on one lane of two workers, each its own client. Catches a lane that serves one
# stand-in at a time.
def test_a_second_stand_in_serves_on_the_same_lane() raises:
    var pki = TestPki()
    var rt = lane(2)
    var first_replies = List[JsonReply]()
    first_replies.append(JsonReply.http(200, "first"))
    var second_replies = List[JsonReply]()
    second_replies.append(JsonReply.http(200, "second"))
    var one = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), first_replies^)
    var two = serve_json(rt, pki.server_identity(_localhost()), Optional[String](), second_replies^)
    var from_two = _get(pki.ca_pem(), two.endpoint() + "/")
    var from_one = _get(pki.ca_pem(), one.endpoint() + "/")
    _ = one.finish()
    _ = two.finish()
    rt.shutdown()
    assert_equal(from_one.body, "first")
    assert_equal(from_two.body, "second")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
