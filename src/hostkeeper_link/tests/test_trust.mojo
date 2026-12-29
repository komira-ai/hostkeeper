# =============================================================================
# test_trust.mojo -- the coordinator's address, the pinned roots and the TLS configuration of a heartbeat.
# =============================================================================
#
# The port of the endpoint, the bundle and the client-pair tests of crates/hostkeeper-link/tests/heartbeat/link.rs that need no
# connection. Certificates come from the testkit's `TestPki`; nothing is dialed.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config.daemon import HttpsUrl, Sha256Hex
from hostkeeper_steps._sys import join, remove_tree, write_private
from hostkeeper_steps.fakes import scratch
from hostkeeper_testkit.tls_pki import TestPki

from hostkeeper_link.ports import ClientIdentity, LinkError, TrustFault
from hostkeeper_link.trust import Endpoint, EndpointError, client_config, is_server_name, pem_blocks, pinned_roots


def _url(text: String) -> HttpsUrl:
    return HttpsUrl(_checked=text)


def _pin(pki: TestPki) -> Sha256Hex:
    return Sha256Hex.parse(pki.ca_sha256_hex()).value().copy()


def _put(path: String, text: String) raises:
    write_private(path, Span(text.as_bytes()))


def _identity(cert: String, key: String) -> ClientIdentity:
    return ClientIdentity(List[UInt8](cert.as_bytes()), List[UInt8](key.as_bytes()))


# Proves the endpoint is the host and port of the address (443 when it names none), with brackets stripped from an address and
# the authority kept as written. Catches a port lost, a default of another port, or brackets kept in the name.
def test_the_link_dials_the_host_and_port_of_the_daemon_config() raises:
    var named = Endpoint.of(_url("https://coordinator.example.com:8443"))
    assert_equal(named.host, "coordinator.example.com")
    assert_equal(named.port, UInt16(8443))
    assert_equal(named.authority, "coordinator.example.com:8443")
    var plain = Endpoint.of(_url("https://coordinator.example.com"))
    assert_equal(plain.port, UInt16(443))
    assert_equal(plain.authority, "coordinator.example.com")
    var rooted = Endpoint.of(_url("https://coordinator.example.com/"))
    assert_equal(rooted.host, "coordinator.example.com")
    var v6 = Endpoint.of(_url("https://[::1]:9443"))
    assert_equal(v6.host, "::1")
    assert_equal(v6.port, UInt16(9443))
    assert_equal(v6.authority, "[::1]:9443")
    var v6_default = Endpoint.of(_url("https://[::1]"))
    assert_equal(v6_default.port, UInt16(443))
    var literal = Endpoint.of(_url("https://127.0.0.1:1234"))
    assert_equal(literal.host, "127.0.0.1")


# Proves an address with a path is refused by its words, and one with no host a certificate can be checked against, or a port
# that is not one, is refused by its words. Catches a path ignored, or a host accepted that no certificate can name.
def test_an_address_with_a_path_or_a_bad_host_is_refused() raises:
    var path = String()
    try:
        _ = Endpoint.of(_url("https://coordinator.example.com/v1"))
    except e:
        path = String(e)
        assert_equal(e, EndpointError.path("https://coordinator.example.com/v1"))
    assert_equal(
        path,
        "the coordinator address \"https://coordinator.example.com/v1\" has a path: the heartbeat goes to /v1/heartbeat at its root",
    )
    var bad = List[String]()
    bad.append("https://bad..example.com")
    bad.append("https://-bad.example.com")
    bad.append("https://bad-.example.com")
    bad.append("https://bad host.example.com")
    bad.append("https://example.com:99999")
    bad.append("https://example.com:port")
    bad.append("https://")
    for i in range(len(bad)):
        var refused = False
        try:
            _ = Endpoint.of(_url(bad[i]))
        except e:
            refused = e == EndpointError.host(bad[i])
        assert_true(refused)
    var words = String(EndpointError.host("https://bad..example.com"))
    assert_equal(words, "the coordinator address \"https://bad..example.com\" has no host a certificate can be checked against")


# Proves the rule of a server name: addresses and DNS names pass, a name whose last label is all digits or whose label is over 63
# bytes does not. Catches a name read too widely.
def test_a_server_name_is_an_address_or_a_dns_name() raises:
    assert_true(is_server_name("localhost"))
    assert_true(is_server_name("a-b.example.com"))
    assert_true(is_server_name("example.com."))
    assert_true(is_server_name("under_score.example.com"))
    assert_true(is_server_name("10.0.0.1"))
    assert_true(is_server_name("::1"))
    assert_false(is_server_name(""))
    assert_false(is_server_name("example.123"))
    assert_false(is_server_name(String("a") * 64 + ".example.com"))
    assert_false(is_server_name("."))
    assert_false(is_server_name("exa mple.example.com"))


# Proves the roots are the pinned certificates of the bundle, read again at every call: a bundle replaced between two calls is
# the one read. Catches a bundle read once and kept.
def test_the_ca_bundle_is_read_again_at_every_call() raises:
    var dir = scratch(test_tmpdir(), "trust_reread")
    var first = TestPki()
    var second = TestPki()
    var path = join(dir, "ca.pem")
    _put(path, first.ca_pem())
    var one = pinned_roots(path, _pin(first))
    assert_equal(len(pem_blocks(one)), 1)
    _put(path, second.ca_pem())
    var refused = False
    try:
        _ = pinned_roots(path, _pin(first))
    except e:
        refused = e == LinkError.untrusted(TrustFault.NO_PINNED_CA)
    assert_true(refused)
    var two = pinned_roots(path, _pin(second))
    assert_equal(len(pem_blocks(two)), 1)
    remove_tree(dir)


# Proves a bundle of several CAs trusts only the one whose digest is pinned. Catches every certificate of the bundle trusted.
def test_a_bundle_with_other_cas_trusts_only_the_pinned_one() raises:
    var dir = scratch(test_tmpdir(), "trust_pinned_only")
    var pinned = TestPki()
    var other = TestPki()
    var path = join(dir, "ca.pem")
    _put(path, other.ca_pem() + "\n" + pinned.ca_pem() + "\n")
    var roots = pinned_roots(path, _pin(pinned))
    var blocks = pem_blocks(roots)
    assert_equal(len(blocks), 1)
    assert_true(blocks[0] in pinned.ca_pem())
    remove_tree(dir)


# Proves a bundle that cannot be read, or holds no pinned certificate, is NO_PINNED_CA. Catches a missing bundle trusted or a
# crash.
def test_no_pinned_ca_means_the_bundle_is_refused() raises:
    var dir = scratch(test_tmpdir(), "trust_none")
    var pki = TestPki()
    var missing = False
    try:
        _ = pinned_roots(join(dir, "absent.pem"), _pin(pki))
    except e:
        missing = e == LinkError.untrusted(TrustFault.NO_PINNED_CA)
    assert_true(missing)
    var path = join(dir, "ca.pem")
    _put(path, "not a certificate")
    var empty = False
    try:
        _ = pinned_roots(path, _pin(pki))
    except e:
        empty = e == LinkError.untrusted(TrustFault.NO_PINNED_CA)
    assert_true(empty)
    remove_tree(dir)


# Proves a client pair that is not a TLS identity is refused as the client identity: a certificate that is not PEM, a key that
# is not PEM, and a key TLS cannot use. Catches a pair sent that the coordinator would
# refuse after a dial.
def test_a_client_pair_that_is_not_a_tls_identity_is_not_sent() raises:
    var pki = TestPki()
    var roots = pki.ca_pem()
    var pair = pki.host_pair("web-1")
    var bad = List[ClientIdentity]()
    bad.append(_identity("not pem", pair.key_pem))
    bad.append(_identity(pair.cert_pem, "not pem"))
    bad.append(_identity(pair.cert_pem, "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----\n"))
    for i in range(len(bad)):
        var refused = False
        try:
            _ = client_config(roots, bad[i], "h2")
        except e:
            refused = e == LinkError.untrusted(TrustFault.CLIENT_IDENTITY)
        assert_true(refused)
    _ = client_config(roots, _identity(pair.cert_pem, pair.key_pem), "http/1.1")


# Proves a block that never ends is skipped, a block that is not a certificate is skipped when the bundle is read for the pinned
# one, a port that is a sign alone is no port, and a client pair that is not text is not an identity. Catches a bundle read past
# its end, a bad block that stops the reading, or a pair of bytes that TLS is given.
def test_a_bundle_and_an_address_that_are_cut_short_are_read_as_far_as_they_go() raises:
    var open_block = String("-----BEGIN CERTIFICATE-----\nAAAA\n")
    assert_equal(len(pem_blocks(open_block)), 0)
    var dir = scratch(test_tmpdir(), "trust_cut")
    var pki = TestPki()
    var path = join(dir, "ca.pem")
    _put(path, "-----BEGIN CERTIFICATE-----\n!!!\n-----END CERTIFICATE-----\n")
    var none = False
    try:
        _ = pinned_roots(path, _pin(pki))
    except e:
        none = e == LinkError.untrusted(TrustFault.NO_PINNED_CA)
    assert_true(none)
    var refused = False
    try:
        _ = Endpoint.of(_url("https://coordinator.example.com:+"))
    except e:
        refused = e == EndpointError.host("https://coordinator.example.com:+")
    assert_true(refused)
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    var not_text = False
    var roots = pki.ca_pem()
    var garbage = ClientIdentity(bytes.copy(), bytes.copy())
    try:
        _ = client_config(roots, garbage, "h2")
    except e:
        not_text = e == LinkError.untrusted(TrustFault.CLIENT_IDENTITY)
    assert_true(not_text)
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
