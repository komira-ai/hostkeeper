# =============================================================================
# test_tls_source.mojo -- the digest of a certificate pair, the TLS source of a listener (from files or from text), and what a look at its files does.
# =============================================================================
#
# The port of crates/hostkeeper-tls/tests/tls/{reload,client_auth,sources,logs}.rs over `TlsSource` and komira's `ServerTls`, with real handshakes on
# loopback (the stand-in of this file serves one connection per scripted look, on the I/O lane, and every wait is a count of tries, never a clock):
#
#   reload.rs   a_renewed_certificate_serves_new_handshakes                          -> same name
#               an_open_connection_survives_a_reload                                  -> difference (below)
#               a_half_written_pair_keeps_the_old_one_until_it_is_whole               -> same name
#               damaged_files_keep_the_old_configuration_and_count_one_refusal        -> same name (8 damages)
#               an_expired_certificate_is_not_applied                                 -> same name
#               the_first_load_must_work_but_may_be_expired                           -> same name
#               a_reloaded_client_ca_changes_who_may_connect                          -> same name
#   client_auth.rs  a_client_without_a_certificate_is_let_in_only_when_it_is_optional -> a_client_without_a_certificate_is_let_in_by_the_server_and_refused_by_the_listener (in test_listen_loopback);
#                                                                                        here: a_client_ca_asks_for_a_certificate_and_one_of_another_ca_is_refused
#               an_extra_root_admits_its_clients_and_a_reload_keeps_it                -> difference (below)
#   sources.rs  a_fixed_source_serves_its_text_and_never_changes                      -> same name
#               a_fixed_source_serves_a_replacement_to_new_handshakes                 -> difference (below)
#               a_source_offers_h2_only_unless_made_to_offer_http1_too                -> difference (below)
#               a_source_can_offer_http1_alone                                        -> difference (below)
#               text_that_does_not_make_a_configuration_is_refused                    -> same name
#               a_source_with_a_client_ca_requires_a_certificate_of_it                -> a_client_ca_asks_for_a_certificate_and_one_of_another_ca_is_refused
#               the_metrics_name_each_listener_and_outcome                            -> the counts half: the_counts_are_applied_rejected_and_unchanged
#   logs.rs     (two tests)                                                           -> difference (below)
#
# Differences from the Rust, stated:
#
# - The handshake of a source is komira's `ServerTls`: the source decides and hands the listener the pair a look applied (`take_pending`), and the
#   listener swaps it into its `ServerTls` before its next connection. The stand-in of this file does the same between connections. Which certificate
#   a client was served is told by which CA it trusts (a client that trusts only the CA of the leaf it expects completes the handshake, another is
#   refused), since komira's client does not hand its tests the leaf; the leaves of one test are made by different CAs for that.
# - `an_open_connection_survives_a_reload` is komira's contract of `ServerTls.swap` (a connection made before co-owns the old config), not this
#   package's; the swap between connections is what is tested here and in test_listen_loopback.
# - `an_extra_root_admits_its_clients_and_a_reload_keeps_it`, `a_fixed_source_serves_a_replacement_to_new_handshakes` (`replace`), and the ALPN list a
#   source offers (`Alpn`) are not in the Mojo `TlsSource`: the listener's ALPN is `["h2", "http/1.1"]` whatever the source says,
#   a replacement is a new source, and the enrollment's CA is not an extra root of this source (step H14 writes the merged bundle to the CA file).
# - `render_metrics` has no caller outside its own tests and is not ported; the counts it printed are asserted through `reloads()`.
# - The Rust `logs.rs` reads the lines of a look through a subscriber in a child process; the logger has no capture here, so the outcome each look
#   returns and the counts are what is held.
# - The text of a refusal is s2n's and komira's where the Rust's was rustls's: the tests hold the kind, and that the text of a missing key file names it.
# =============================================================================

from std.os import makedirs, remove
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from async_rt.runtime.tcp_stream import TcpListener, TcpStream
from crypto import hex_lower, sha256
from crypto.cert import CertificateTemplate, KeyUsage, P256PrivateKey, certificate_self_sign, certificate_sign
from encoding import pem_encode
from http_client.client_tls import ClientIdentity
from http_core.tls import ServerTls, client_cert_chain, tls_init
from runtime_paths import test_tmpdir

from hostkeeper_enrollment import SERVER_COMMON_NAME

from hostkeeper_testkit.loopback import Stop, accept_one, bind_loopback, handshake, lane, read_request, send_all, SPIN_CAP
from hostkeeper_testkit.tls_client import TlsClient
from hostkeeper_testkit.tls_pki import PairFiles, ServerIdentity, TestPki

from hostkeeper_coordinator_api.tls_digest import pair_digest
from hostkeeper_coordinator_api.tls_source import Outcome, PemPair, TlsError, TlsSource, chain_pem_of, key_pem_of

comptime _OK = "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok"
comptime _NOT_BASE64 = "-----BEGIN CERTIFICATE-----\n!!!!\n-----END CERTIFICATE-----\n"
comptime _NOT_X509 = "-----BEGIN CERTIFICATE-----\naGVsbG8=\n-----END CERTIFICATE-----\n"
comptime _KEY_NOT_BASE64 = "-----BEGIN PRIVATE KEY-----\n!!!!\n-----END PRIVATE KEY-----\n"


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
    var dir = test_tmpdir() + "/tls_source_" + name
    makedirs(dir, exist_ok=True)
    return dir^


def _put(path: String, text: String) raises:
    Path(path).write_text(text)


struct _Site(Movable):
    """The server's three files in a scratch directory: the certificate and the key of a leaf, and the client CA when there is one."""

    var cert: String
    var key: String
    var client_ca: Optional[String]

    def __init__(out self, dir: String, leaf: ServerIdentity, client_ca_pem: Optional[String]) raises:
        self.cert = dir + "/server.pem"
        self.key = dir + "/server.key"
        _put(self.cert, leaf.cert_pem)
        _put(self.key, leaf.key_pem)
        self.client_ca = Optional[String]()
        if client_ca_pem:
            var path = dir + "/client-ca.pem"
            _put(path, client_ca_pem.value())
            self.client_ca = Optional[String](path)

    def install(self, leaf: ServerIdentity) raises:
        _put(self.cert, leaf.cert_pem)
        _put(self.key, leaf.key_pem)

    def source(self, watch: Bool = True) raises TlsError -> TlsSource:
        return TlsSource.files("test", self.cert, self.key, self.client_ca.copy(), watch)


@fieldwise_init
struct _OtherCa(Movable):
    """A CA of another name than `hostkeeper CA` (every `TestPki` CA has that one subject, and a trust store of two certificates of one subject cannot
    tell their leaves apart), and a client pair it signed, written to files."""

    var ca_pem: String
    var cert_path: String
    var key_path: String


def _other_ca(dir: String, stem: String, pki: TestPki) raises -> _OtherCa:
    var now = Int64(pki.clock.now_unix())
    var ca_key = P256PrivateKey.generate()
    var ca_template = CertificateTemplate(UInt64(1), now - 60, now + 86400, String("second test CA"))
    ca_template.is_ca = True
    ca_template.path_len = Optional[Int](0)
    ca_template.key_usage = KeyUsage(False, True, True)
    var ca_der = certificate_self_sign(ca_template, ca_key)
    var key = P256PrivateKey.generate()
    var spki = key.public_key_der()
    var template = CertificateTemplate(UInt64(2), now - 60, now + 86400, String("node-2"))
    template.key_usage = KeyUsage(True, False, False)
    template.client_auth = True
    var der = certificate_sign(template, Span(spki), ca_key, Span(ca_der))
    var cert_path = dir + "/" + stem + "-cert.pem"
    var key_path = dir + "/" + stem + "-key.pem"
    _put(cert_path, pem_encode("CERTIFICATE", Span(der)))
    _put(key_path, key.pkcs8_pem())
    return _OtherCa(pem_encode("CERTIFICATE", Span(ca_der)), cert_path, key_path)


def _expired_leaf(pki: TestPki) raises -> ServerIdentity:
    """A leaf for localhost of `pki` whose validity ended a day ago."""
    var ca_pkcs8 = pki.ca.key_pkcs8_der()
    var ca_key = P256PrivateKey.from_pkcs8_der(Span(ca_pkcs8))
    var key = P256PrivateKey.generate()
    var spki = key.public_key_der()
    var now = Int64(pki.clock.now_unix())
    var template = CertificateTemplate(pki.issue_serial(), now - 172800, now - 86400, String(SERVER_COMMON_NAME))
    template.dns_names.append("localhost")
    template.key_usage = KeyUsage(True, False, False)
    template.server_auth = True
    var issuer = pki.ca_der()
    var der = certificate_sign(template, Span(spki), ca_key, Span(issuer))
    return ServerIdentity(pem_encode("CERTIFICATE", Span(der)), key.pkcs8_pem(), der^)


def _look(mut source: TlsSource) -> UInt8:
    """The kind of the outcome of one look (APPLIED, UNCHANGED or REJECTED), for a comparison that names it."""
    return source.reload().kind


def _pending_cert(mut source: TlsSource) -> String:
    """The certificate text of the pair a look applied that nobody has taken yet; an empty string when none."""
    var pending = source.take_pending()
    if not pending:
        return String()
    return pending.value().cert_pem


# ---- the handshakes ------------------------------------------------------------------------------------------------


struct _Shake(IoWork):
    """A server on the I/O lane that serves the connections that come until its stop is raised: the handshake under its `ServerTls` as it is now, the request,
    a 200; the outcome of each handshake and the number of certificates the client presented are recorded. The `ServerTls` is the test's to swap between phases."""

    var listener: TcpListener
    var tls: ServerTls
    var stop: Stop
    var shook: List[Bool]
    var chains: List[Int]

    def __init__(out self, var listener: TcpListener, var tls: ServerTls, stop: Stop):
        self.listener = listener^
        self.tls = tls^
        self.stop = stop.copy()
        self.shook = List[Bool]()
        self.chains = List[Int]()

    def run(mut self) raises:
        while not self.stop.is_set():
            var accepted = accept_one(self.listener, self.stop, SPIN_CAP)
            if not accepted:
                return
            var fd = accepted.value()
            var socket = TcpStream(fd)
            var conn = self.tls.connection()
            conn.bind_fd(fd)
            if not handshake(conn, SPIN_CAP):
                self.shook.append(False)
                self.chains.append(0)
                _ = conn^
                _ = socket^
                continue
            self.shook.append(True)
            self.chains.append(len(client_cert_chain(conn)))
            try:
                _ = read_request(conn, SPIN_CAP)
                var ok = _bytes(_OK)
                send_all(conn, Span(ok), SPIN_CAP)
                _ = conn.shutdown()
            except:
                pass
            _ = conn^
            _ = socket^


struct Server(Movable):
    """The stand-in of one test: the lane, the port and the running phase."""

    var rt: PerCoreAsyncRuntime[NoopSink]
    var port: Int
    var ticket: Optional[IoTicket[_Shake]]
    var job: Optional[_Shake]
    var job_stop: Stop

    def __init__(out self, var tls: ServerTls) raises:
        tls_init()
        self.rt = lane()
        var bound = bind_loopback()
        self.port = bound.port
        self.ticket = Optional[IoTicket[_Shake]]()
        self.job_stop = Stop()
        self.job = Optional[_Shake](_Shake(bound^.into_listener(), tls^, self.job_stop))

    def begin(mut self) raises:
        """Starts serving: every connection that comes is served until `end`."""
        var job = self.job.take()
        self.job_stop = Stop()
        job.stop = self.job_stop.copy()
        job.shook = List[Bool]()
        job.chains = List[Int]()
        var sub = submit_blocking(self.rt.dispatcher(), job^)
        self.ticket = Optional[IoTicket[_Shake]](sub.take_ticket())

    def end(mut self) raises:
        """Stops the phase after the connection it is on, and waits for it."""
        self.job_stop.set()
        var ticket = self.ticket.take()
        self.job = Optional[_Shake](ticket^.wait())

    def swap(mut self, pair: PemPair) raises:
        """What a listener does at the top of its next round: swaps the pair a look applied into its `ServerTls`."""
        self.job.value().tls.swap(pair.cert_pem, pair.key_pem)

    def url(self) -> String:
        return "https://localhost:" + String(self.port) + "/"

    def shook(self) -> List[Bool]:
        return self.job.value().shook.copy()

    def chains(self) -> List[Int]:
        return self.job.value().chains.copy()

    def finish(mut self) raises:
        self.rt.shutdown()


def _served_to(mut server: Server, trust_pem: String, identity: Optional[ClientIdentity] = None) raises -> Bool:
    """Whether a client that trusts `trust_pem` (and presents `identity`) completes a request against the server's current phase."""
    try:
        var client = TlsClient(trust_pem, identity.copy())
        var answer = client.get(server.url())
        return answer.status == 200
    except:
        return False


def _one_phase(mut server: Server, trust_pem: String, identity: Optional[ClientIdentity] = None) raises -> Bool:
    """One connection of a phase: whether it was served, and the server's own view of the handshake agrees."""
    server.begin()
    var served = _served_to(server, trust_pem, identity)
    server.end()
    var shook = server.shook()
    assert_true(len(shook) >= 1)
    assert_equal(shook[0], served)
    return served


# ---- the digest ------------------------------------------------------------------------------------------------------


def _expected_digest(cert: String, key: String, client_ca: Optional[String]) -> String:
    """The digest as the contract states it, with komira's SHA-256: for the certificate, the key and the client CA in this order, a 1, the length as
    eight big-endian bytes and the bytes of a part that is there, and a 0 for a missing CA."""
    var data = List[UInt8]()
    var parts = List[String]()
    parts.append(cert)
    parts.append(key)
    for i in range(len(parts)):
        data.append(1)
        var n = parts[i].byte_length()
        for shift in range(7, -1, -1):
            data.append(UInt8((n >> (8 * shift)) & 0xFF))
        data.extend(_bytes(parts[i]))
    if client_ca:
        data.append(1)
        var n = client_ca.value().byte_length()
        for shift in range(7, -1, -1):
            data.append(UInt8((n >> (8 * shift)) & 0xFF))
        data.extend(_bytes(client_ca.value()))
    else:
        data.append(0)
    var digest = sha256(Span(data))
    return hex_lower(Span(digest))


def _digest(cert: String, key: String, client_ca: Optional[String]) -> String:
    var c = _bytes(cert)
    var k = _bytes(key)
    if client_ca:
        return pair_digest(Span(c), Span(k), Optional[List[UInt8]](_bytes(client_ca.value())))
    return pair_digest(Span(c), Span(k), Optional[List[UInt8]]())


# Catches: a digest over other bytes, which would let two different pairs read as one so a renewal is never applied.
def test_the_digest_is_the_sha256_of_the_length_prefixed_parts() raises:
    """Proves: the digest of a pair is the SHA-256 of its parts as the contract writes them (a 1, the length as eight bytes and the bytes, for the certificate, the key and the client CA; a 0 for no CA), as 64 lower-case hex digits."""
    assert_equal(_digest("cert", "key", Optional[String]()), _expected_digest("cert", "key", Optional[String]()))
    assert_equal(_digest("cert", "key", Optional[String]("ca")), _expected_digest("cert", "key", Optional[String]("ca")))
    assert_equal(_digest("cert", "key", Optional[String]()).byte_length(), 64)


# Catches: a digest that cannot tell "ab" and "c" from "a" and "bc", or a source that takes the removal of the client CA for no change.
def test_the_digest_tells_each_part_and_a_missing_ca_from_an_empty_one() raises:
    """Proves: each part moves the digest; a byte moved from one part to the next does, because of the length prefix; and a missing CA is not an empty CA."""
    var base = _digest("cert", "key", Optional[String]("ca"))
    assert_false(base == _digest("cert2", "key", Optional[String]("ca")))
    assert_false(base == _digest("cert", "key2", Optional[String]("ca")))
    assert_false(base == _digest("cert", "key", Optional[String]("ca2")))
    assert_false(_digest("ab", "c", Optional[String]()) == _digest("a", "bc", Optional[String]()))
    assert_false(_digest("cert", "key", Optional[String]()) == _digest("cert", "key", Optional[String]("")))
    assert_equal(base, _digest("cert", "key", Optional[String]("ca")))


# ---- a look at the files -----------------------------------------------------------------------------------------------


# Catches: a source that reads the files once at start.
def test_a_renewed_certificate_serves_new_handshakes() raises:
    """Proves: a renewed pair is applied by one look, handed to the listener once (`take_pending`), counted as applied, and a look at the same files finds nothing new; the client sees the certificate that was on disk when its handshake began: the old one before the swap, the new one after."""
    var old_pki = TestPki()
    var new_pki = TestPki()
    var old = old_pki.server_identity(_localhost())
    var new = new_pki.server_identity(_localhost())
    var site = _Site(_scratch("renewed"), old, Optional[String]())
    var source = site.source()
    var alpn: List[String] = ["h2", "http/1.1"]
    var server = Server(ServerTls(old.cert_pem, old.key_pem, alpn))
    assert_true(_one_phase(server, old_pki.ca_pem()))
    assert_false(Bool(source.take_pending()))

    site.install(new)
    assert_equal(_look(source), Outcome.APPLIED)
    var pending = source.take_pending()
    assert_true(Bool(pending))
    assert_equal(pending.value().cert_pem, new.cert_pem)
    assert_false(Bool(source.take_pending()))
    server.swap(pending.value())
    assert_true(_one_phase(server, new_pki.ca_pem()))
    assert_false(_one_phase(server, old_pki.ca_pem()))
    var counts = source.reloads()
    assert_equal(counts.applied, UInt64(1))
    assert_equal(counts.rejected, UInt64(0))
    assert_equal(_look(source), Outcome.UNCHANGED)
    server.finish()


# Catches: a mismatched pair accepted; a swap before the pair is validated.
def test_a_half_written_pair_keeps_the_old_one_until_it_is_whole() raises:
    """Proves: a renewal written in two steps (certificate, then key) is a mismatch in between: the old pair keeps serving, the mismatch is counted, nothing is handed to the listener, and the whole pair is applied when the second file lands."""
    var old_pki = TestPki()
    var new_pki = TestPki()
    var old = old_pki.server_identity(_localhost())
    var new = new_pki.server_identity(_localhost())
    var site = _Site(_scratch("half"), old, Optional[String]())
    var source = site.source()
    var alpn: List[String] = ["h2", "http/1.1"]
    var server = Server(ServerTls(old.cert_pem, old.key_pem, alpn))

    _put(site.cert, new.cert_pem)
    assert_equal(_look(source), Outcome.REJECTED)
    assert_equal(_pending_cert(source), String())
    assert_true(_one_phase(server, old_pki.ca_pem()))
    assert_equal(source.reloads().applied, UInt64(0))
    assert_equal(source.reloads().rejected, UInt64(1))

    _put(site.key, new.key_pem)
    assert_equal(_look(source), Outcome.APPLIED)
    var pending = source.take_pending()
    assert_true(Bool(pending))
    server.swap(pending.value())
    assert_true(_one_phase(server, new_pki.ca_pem()))
    server.finish()


# Catches: garbage, a missing file or a CA bundle with nothing usable applied; a bad state counted again at every look.
def test_damaged_files_keep_the_old_configuration_and_count_one_refusal() raises:
    """Proves: what each kind of damage to each file does: nothing to the service, one refusal in the count however often the damage is looked at, nothing handed to the listener, and the good files applied when they are back."""
    var pki = TestPki()
    var client_pki = TestPki()
    var old = pki.server_identity(_localhost())
    var site = _Site(_scratch("damaged"), old, Optional[String](client_pki.ca_pem()))
    var source = site.source()
    var client_ca = site.client_ca.value()
    var good_ca = client_pki.ca_pem()

    # (the file, what is wrong, what it holds: an empty string for a file that is gone, its good text)
    var paths = List[String]()
    var whats = List[String]()
    var bads = List[String]()
    var goods = List[String]()
    paths.append(site.cert)
    whats.append("cert is text")
    bads.append("not a certificate")
    goods.append(old.cert_pem)
    paths.append(site.cert)
    whats.append("cert is not base64")
    bads.append(_NOT_BASE64)
    goods.append(old.cert_pem)
    paths.append(site.cert)
    whats.append("cert is not X.509")
    bads.append(_NOT_X509)
    goods.append(old.cert_pem)
    paths.append(site.cert)
    whats.append("cert is missing")
    bads.append("")
    goods.append(old.cert_pem)
    paths.append(site.key)
    whats.append("key is text")
    bads.append("not a key")
    goods.append(old.key_pem)
    paths.append(site.key)
    whats.append("key is not base64")
    bads.append(_KEY_NOT_BASE64)
    goods.append(old.key_pem)
    paths.append(client_ca)
    whats.append("CA is text")
    bads.append("not a CA")
    goods.append(good_ca)
    paths.append(client_ca)
    whats.append("CA holds no usable certificate")
    bads.append(_NOT_X509)
    goods.append(good_ca)

    for n in range(len(paths)):
        var what = whats[n]
        var before = source.reloads()
        if bads[n].byte_length() == 0:
            remove(paths[n])
        else:
            _put(paths[n], bads[n])
        assert_equal(_look(source), Outcome.REJECTED, what)
        # Several more looks at the same damage: not counted again, none applied.
        for _ in range(3):
            assert_equal(_look(source), Outcome.UNCHANGED, what + ": looked again")
        var after = source.reloads()
        assert_equal(after.rejected, before.rejected + 1, what + ": counted again")
        assert_equal(after.applied, before.applied, what + ": applied")
        assert_equal(_pending_cert(source), String(), what + ": a pair was handed on")
        _put(paths[n], goods[n])
        assert_equal(_look(source), Outcome.APPLIED, what + ": good file back")
        assert_equal(source.reloads().applied, before.applied + 1, "case " + String(n))
        assert_equal(source.reloads().rejected, before.rejected + 1, "case " + String(n))
        _ = source.take_pending()


# Catches: an expired certificate replacing a working one.
def test_an_expired_certificate_is_not_applied() raises:
    """Proves: a renewed pair whose validity has already ended is not applied (neither alone, as a mismatch, nor whole), nothing is handed to the listener, and the pair that is still valid keeps serving."""
    var pki = TestPki()
    var old = pki.server_identity(_localhost())
    var expired = _expired_leaf(pki)
    var site = _Site(_scratch("expired"), old, Optional[String]())
    var source = site.source()
    var alpn: List[String] = ["h2", "http/1.1"]
    var server = Server(ServerTls(old.cert_pem, old.key_pem, alpn))

    _put(site.key, expired.key_pem)
    assert_equal(_look(source), Outcome.REJECTED, "the mismatch")
    _put(site.cert, expired.cert_pem)
    assert_equal(_look(source), Outcome.REJECTED, "the expired pair")
    assert_equal(source.reloads().rejected, UInt64(2))
    assert_equal(source.reloads().applied, UInt64(0))
    assert_equal(_pending_cert(source), String())
    assert_true(_one_phase(server, pki.ca_pem()))
    server.finish()


# Catches: a start that refuses an expired certificate; a start that accepts bad files.
def test_the_first_load_must_work_but_may_be_expired() raises:
    """Proves: the server starts with the files it is given, an expired certificate included; files that do not make a configuration stop it, each with its kind: the key of another leaf is a configuration error, a certificate that is no PEM a PEM error, and a missing key file a read error whose text names the file."""
    var pki = TestPki()
    var expired_site = _Site(_scratch("start-expired"), _expired_leaf(pki), Optional[String]())
    _ = expired_site.source()

    var good = pki.server_identity(_localhost())
    var other = pki.server_identity(_localhost())
    var site = _Site(_scratch("start-bad"), good, Optional[String](pki.ca_pem()))
    _ = site.source()

    _put(site.key, other.key_pem)
    assert_equal(_start_error(site), TlsError.CONFIG)
    _put(site.key, good.key_pem)
    _put(site.cert, "nothing")
    assert_equal(_start_error(site), TlsError.PEM)
    _put(site.cert, good.cert_pem)
    remove(site.key)
    assert_equal(_start_error(site), TlsError.READ)
    assert_true(_start_message(site).find("server.key").or_else(-1) >= 0)


def _start_error(site: _Site) raises -> UInt8:
    try:
        _ = site.source()
    except e:
        return e.kind
    raise Error("the source started")


def _start_message(site: _Site) raises -> String:
    try:
        _ = site.source()
    except e:
        return e.text
    raise Error("the source started")


# Catches: a fixed list of files that is read again when the listener was told never to.
def test_a_source_that_is_not_watched_is_never_looked_at() raises:
    """Proves: a look at a source that is not watched is unchanged however the files change, and counted as such."""
    var pki = TestPki()
    var old = pki.server_identity(_localhost())
    var site = _Site(_scratch("unwatched"), old, Optional[String]())
    var source = site.source(False)
    site.install(pki.server_identity(_localhost()))
    assert_equal(_look(source), Outcome.UNCHANGED)
    _put(site.cert, "garbage")
    assert_equal(_look(source), Outcome.UNCHANGED)
    var counts = source.reloads()
    assert_equal(counts.unchanged, UInt64(2))
    assert_equal(counts.applied, UInt64(0))
    assert_equal(counts.rejected, UInt64(0))
    assert_equal(_pending_cert(source), String())


# Catches: a counter that is bumped for the wrong outcome or twice for one look (the counts half of the Rust metrics test).
def test_the_counts_are_applied_rejected_and_unchanged() raises:
    """Proves: unchanged, then applied, then rejected counts one of each, in `reloads()`."""
    var pki = TestPki()
    var site = _Site(_scratch("counts"), pki.server_identity(_localhost()), Optional[String]())
    var source = site.source()
    assert_equal(_look(source), Outcome.UNCHANGED)
    site.install(pki.server_identity(_localhost()))
    assert_equal(_look(source), Outcome.APPLIED)
    _put(site.cert, "garbage")
    assert_equal(_look(source), Outcome.REJECTED)
    var counts = source.reloads()
    assert_equal(counts.applied, UInt64(1))
    assert_equal(counts.rejected, UInt64(1))
    assert_equal(counts.unchanged, UInt64(1))


# Catches: a source that reloads the identity but keeps the client verifier.
def test_a_reloaded_client_ca_changes_who_may_connect() raises:
    """Proves: the trust roots are reloaded the same way: after the client CA file changes, a certificate of the old CA is refused on a new connection and one of the new CA is accepted; a bundle of both trusts both; a client with no certificate is let in by the handshake (the listener refuses it, see test_listen_loopback) and the server sees the client's chain."""
    var server_pki = TestPki()
    var ca_one = TestPki()
    var dir = _scratch("mtls")
    var one = ca_one.write_pair(ca_one.host_pair("node-1"), dir, "one")
    var ca_two = _other_ca(dir, "two", ca_one)
    var two = PairFiles(ca_two.cert_path.copy(), ca_two.key_path.copy())
    var leaf = server_pki.server_identity(_localhost())
    var site = _Site(dir, leaf, Optional[String](ca_one.ca_pem()))
    var source = site.source()
    var alpn: List[String] = ["h2", "http/1.1"]
    var server = Server(ServerTls(leaf.cert_pem, leaf.key_pem, alpn, site.client_ca.copy()))
    var as_one = Optional[ClientIdentity](ClientIdentity(one.cert_path.copy(), one.key_path.copy()))
    var as_two = Optional[ClientIdentity](ClientIdentity(two.cert_path.copy(), two.key_path.copy()))

    assert_true(_one_phase(server, server_pki.ca_pem(), as_one))
    assert_equal(server.chains()[0], 1)
    assert_true(_one_phase(server, server_pki.ca_pem()))
    assert_equal(server.chains()[0], 0)

    _put(site.client_ca.value(), ca_two.ca_pem)
    assert_equal(_look(source), Outcome.APPLIED)
    var applied_two = source.take_pending()
    server.swap(applied_two.value())
    assert_false(_one_phase(server, server_pki.ca_pem(), as_one))
    assert_true(_one_phase(server, server_pki.ca_pem(), as_two))

    # A bundle of both CAs trusts both.
    _put(site.client_ca.value(), ca_one.ca_pem() + ca_two.ca_pem)
    assert_equal(_look(source), Outcome.APPLIED)
    var applied_both = source.take_pending()
    server.swap(applied_both.value())
    assert_true(_one_phase(server, server_pki.ca_pem(), as_one))
    assert_true(_one_phase(server, server_pki.ca_pem(), as_two))
    server.finish()


# Catches: a source with a client CA that does not ask for a certificate, or one that lets in a certificate of a CA it does not trust.
def test_a_client_ca_asks_for_a_certificate_and_one_of_another_ca_is_refused() raises:
    """Proves: a source with a client CA has the server ask for a certificate: a client with one of that CA is served, and one whose certificate chains to another CA is refused."""
    var server_pki = TestPki()
    var client_pki = TestPki()
    var stranger = TestPki()
    var dir = _scratch("clientca")
    var member = client_pki.write_pair(client_pki.host_pair("host-1"), dir, "member")
    var foreign = stranger.write_pair(stranger.host_pair("host-2"), dir, "foreign")
    var leaf = server_pki.server_identity(_localhost())
    var site = _Site(dir, leaf, Optional[String](client_pki.ca_pem()))
    var source = site.source()
    var alpn: List[String] = ["h2", "http/1.1"]
    var server = Server(ServerTls(leaf.cert_pem, leaf.key_pem, alpn, site.client_ca.copy()))
    var as_member = Optional[ClientIdentity](ClientIdentity(member.cert_path.copy(), member.key_path.copy()))
    var as_foreign = Optional[ClientIdentity](ClientIdentity(foreign.cert_path.copy(), foreign.key_path.copy()))
    assert_true(_one_phase(server, server_pki.ca_pem(), as_member))
    assert_equal(server.chains()[0], 1)
    assert_false(_one_phase(server, server_pki.ca_pem(), as_foreign))
    server.finish()


# ---- a source made of text ---------------------------------------------------------------------------------------------


# Catches: a fixed source that is read again from nowhere, or that accepts an empty certificate.
def test_a_fixed_source_serves_its_text_and_never_changes() raises:
    """Proves: a source made of PEM text has no files: a look finds nothing new and is counted unchanged, nothing is ever handed to the listener, and a text of a certificate with a client CA is a source too; a bad text is refused when it is made, and the refusal of an empty certificate names what is missing."""
    var pki = TestPki()
    var leaf = pki.server_identity(_localhost())
    var source = TlsSource.fixed("test", leaf.cert_pem, leaf.key_pem, Optional[String]())
    assert_equal(_look(source), Outcome.UNCHANGED)
    assert_equal(source.reloads().unchanged, UInt64(1))
    assert_equal(_pending_cert(source), String())

    var named = String()
    var roots = Optional[String](pki.ca_pem())
    try:
        _ = TlsSource.fixed("test", String(), leaf.key_pem, roots.copy())
    except e:
        assert_equal(e.kind, TlsError.PEM)
        named = e.text
    assert_true(named.find("<certificate>").or_else(-1) >= 0, named)
    _ = TlsSource.fixed("test", leaf.cert_pem, leaf.key_pem, Optional[String](pki.ca_pem()))


def _fixed_kind(cert: String, key: String, roots: String) raises -> UInt8:
    try:
        _ = TlsSource.fixed("test", cert, key, Optional[String](roots))
    except e:
        return e.kind
    raise Error("the source was made")


# Catches: an error path that swallows the reason or accepts the text.
def test_text_that_does_not_make_a_configuration_is_refused() raises:
    """Proves: text that does not make a configuration is refused, each for its own reason: an empty certificate, a key that is no key and an empty CA are PEM errors; so are a CA that parses but is no trust anchor and a "leaf" that is no X.509 certificate; the key of another leaf is a configuration error."""
    var pki = TestPki()
    var server = pki.server_identity(_localhost())
    var other = pki.server_identity(_localhost())
    var garbage = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"
    assert_equal(_fixed_kind("", server.key_pem, pki.ca_pem()), TlsError.PEM)
    assert_equal(_fixed_kind(server.cert_pem, "not a key", pki.ca_pem()), TlsError.PEM)
    assert_equal(_fixed_kind(server.cert_pem, server.key_pem, ""), TlsError.PEM)
    assert_equal(_fixed_kind(server.cert_pem, server.key_pem, garbage), TlsError.PEM)
    assert_equal(_fixed_kind(server.cert_pem, other.key_pem, pki.ca_pem()), TlsError.CONFIG)
    assert_equal(_fixed_kind(garbage, server.key_pem, pki.ca_pem()), TlsError.PEM)


# Catches: a server certificate file (the certificate, the CA's and the key in one file, as the enrollment writes it) that the source refuses for
# having no key, because it read the label of the file's first block, or whose key block is handed to the TLS engine as part of the chain.
def test_one_file_of_the_certificates_and_the_key_is_both_the_certificate_and_the_key() raises:
    """Proves: a file holding the leaf, the CA's certificate and then the key makes a source when given as both the certificate and the key; its key is
    the key block alone and its chain the two certificates, line for line; a file of one kind is taken as it is, and one with no key keeps its text."""
    var pki = TestPki()
    var leaf = pki.server_identity(_localhost())
    var both = leaf.cert_pem + pki.ca_pem() + leaf.key_pem
    var dir = _scratch("one-file")
    var path = dir + "/server.pem"
    _put(path, both)
    _ = TlsSource.files("heartbeat", path, path, Optional[String](), False)
    assert_equal(key_pem_of(both), leaf.key_pem)
    assert_equal(chain_pem_of(both), leaf.cert_pem + pki.ca_pem())
    assert_equal(key_pem_of(leaf.key_pem), leaf.key_pem)
    assert_equal(chain_pem_of(leaf.cert_pem), leaf.cert_pem)
    assert_equal(key_pem_of(leaf.cert_pem), leaf.cert_pem)
    assert_equal(key_pem_of("nothing"), "nothing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
