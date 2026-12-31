# =============================================================================
# test_rust_ca.mojo -- the CA of the Rust crate and the CA of this package are
# the same CA: the files one wrote, the other loads; what one issues, the other
# issued the same.
# =============================================================================
#
# The fixtures are crates/hostkeeper-enrollment/tests/fixtures/ca, written by the
# Rust crate at NOW = 1_800_000_000 (see its README): the CA's key (PKCS#8 DER,
# `ca.key`) and certificate (`ca.cert`), the host certificate Rust issued for the
# key of tests/fixtures/v1/p256-csr.der (host id web-1, serial 7, 604800 seconds,
# `host-web-1.cert`) and the server certificate for the same key (coordinator.
# example and hostkeeper.example, serial 8, 7776000 seconds, `server.cert`).
#
# The Mojo CA issues the same two certificates from the Rust CA's key. Every field
# is held equal to the Rust-issued certificate's but the signature (ECDSA is
# randomised, and the Mojo certificate's is checked under the CA's key instead)
# and the two key identifier extensions that rcgen adds on its own,
# subjectKeyIdentifier (id-ce 14) and authorityKeyIdentifier (id-ce 35), which
# the certificates of this package do not carry: they are the only difference
# (nothing of this repository reads either). Extensions are compared by OID,
# criticality and value.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import sha256
from crypto.cert import (
    DnAttribute,
    DerTime,
    X509Certificate,
    chain_verify,
    csr_parse,
    x509_find_extension,
    x509_parse_certificate,
)

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.bundle import CaBundle
from hostkeeper_enrollment.issue import (
    Ca,
    HOST_VALIDITY_SECS,
    SERVER_VALIDITY_CAP_SECS,
)
from hostkeeper_enrollment.key import CaFiles
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.validity import UnixClock

comptime NOW = UInt64(1_800_000_000)
comptime FIXTURES = "fixtures/ca/"


@fieldwise_init
struct FixedClock(Copyable, Movable, UnixClock):
    """A clock that reads what the test set."""

    var now: UInt64

    def now_unix(self) -> UInt64:
        return self.now


def _read(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        return f.read_bytes()


def _fixture(name: String) raises -> List[UInt8]:
    return _read(String(FIXTURES) + name)


def _rust_ca() raises -> Ca[FixedClock]:
    return Ca[FixedClock].load(
        CaFiles(String("ca.key"), String("ca.cert")),
        _fixture("ca.key"),
        _fixture("ca.cert"),
        FixedClock(NOW),
    )


def _csr_key() raises -> P256Key:
    """The key of the request the Rust crate issued its certificates for."""
    var csr = _read("fixtures/v1/p256-csr.der")
    var request = csr_parse(Span(csr))
    return P256Key.from_spki(Span(request.public_key_der))


def _parse(der: List[UInt8]) raises -> X509Certificate:
    return x509_parse_certificate(Span(der))


def _unix(t: DerTime) -> UInt64:
    var y = Int(t.year)
    var m = Int(t.month)
    var d = Int(t.day)
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return UInt64(
        days * 86400 + Int(t.hour) * 3600 + Int(t.minute) * 60 + Int(t.second)
    )


def _same_name(got: List[DnAttribute], want: List[DnAttribute]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_true(got[i].oid == want[i].oid, String(i))
        assert_equal(got[i].value, want[i].value)


def _is_key_identifier(oid: List[UInt32]) -> Bool:
    var subject_key_identifier: List[UInt32] = [2, 5, 29, 14]
    var authority_key_identifier: List[UInt32] = [2, 5, 29, 35]
    return oid == subject_key_identifier or oid == authority_key_identifier


def _same_certificate(got: X509Certificate, want: X509Certificate) raises:
    """Every field equal but the signature and the two key identifier extensions
    Rust's rcgen adds (subjectKeyIdentifier, id-ce 14, and
    authorityKeyIdentifier, id-ce 35), which `want` must carry."""
    assert_equal(got.version, want.version)
    assert_true(got.serial_number == want.serial_number)
    assert_true(got.signature_algo_oid == want.signature_algo_oid)
    _same_name(got.issuer, want.issuer)
    _same_name(got.subject, want.subject)
    assert_equal(_unix(got.not_before), _unix(want.not_before))
    assert_equal(_unix(got.not_after), _unix(want.not_after))
    assert_true(got.subject_pubkey_algo_oid == want.subject_pubkey_algo_oid)
    assert_true(got.subject_pubkey == want.subject_pubkey)
    var subject_key_identifier: List[UInt32] = [2, 5, 29, 14]
    var authority_key_identifier: List[UInt32] = [2, 5, 29, 35]
    assert_true(x509_find_extension(want, subject_key_identifier) >= 0)
    assert_true(x509_find_extension(want, authority_key_identifier) >= 0)
    var compared = 0
    for i in range(len(want.extensions)):
        if _is_key_identifier(want.extensions[i].oid):
            continue
        var at = x509_find_extension(got, want.extensions[i].oid)
        assert_true(at >= 0, "an extension of the Rust certificate is missing")
        assert_equal(
            got.extensions[at].critical, want.extensions[i].critical
        )
        assert_true(got.extensions[at].value == want.extensions[i].value)
        compared += 1
    var others = 0
    for i in range(len(got.extensions)):
        if not _is_key_identifier(got.extensions[i].oid):
            others += 1
    assert_equal(others, compared)


# Proves the CA key and certificate the Rust crate wrote load: the bundle's
# SHA-256 is that of the certificate file, and the loaded CA issues a host
# certificate that its bundle reads back as the host it names, and a server
# certificate that chains to the Rust CA's certificate and names the
# coordinator. Catches a PKCS#8 key or a certificate of the Rust crate this
# package does not read, or a loaded CA that signs under another key.
def test_a_ca_key_and_certificate_written_by_rust_load() raises:
    var ca = _rust_ca()
    var certificate = _fixture("ca.cert")
    var digest = sha256(Span(certificate))
    var bundle = ca.bundle()
    assert_true(bundle.certificate_der() == certificate)
    var sha = bundle.sha256()
    for i in range(32):
        assert_equal(sha[i], digest[i])
    assert_equal(bundle.sha256_hex().byte_length(), 64)

    var key = _csr_key()
    var host = ca.issue_host(HostId.parse("web-1"), key, HOST_VALIDITY_SECS, 20)
    var read = bundle.host_certificate(Span(host.der))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")
    assert_true(read.value().key == key)

    var names = List[String]()
    names.append("coordinator.example")
    var server = ca.issue_server(key, names, List[IpAddr](), SERVER_VALIDITY_CAP_SECS, 21)
    var chain = List[X509Certificate]()
    chain.append(_parse(server.der))
    var anchors = List[X509Certificate]()
    anchors.append(_parse(certificate))
    var inside = (UInt16(2027), UInt8(1), UInt8(15), UInt8(8), UInt8(1), UInt8(0))
    assert_true(chain_verify(chain, anchors, inside))


# Proves the host certificate this package issues for the key of the Rust
# fixture request (host web-1, serial 7, 7 days, at NOW) is the Rust-issued one
# in every field (subject, issuer, serial, validity, key, extensions with their
# criticality and values) but its signature and the two key identifier
# extensions Rust's rcgen adds (subjectKeyIdentifier, authorityKeyIdentifier);
# and that its signature verifies under the Rust CA's key. Catches a profile
# that drifted from the Rust CA's, which every host and every reader of an
# issued certificate would meet at the first mixed fleet.
def test_an_issued_host_certificate_has_the_rust_profile() raises:
    var ca = _rust_ca()
    var issued = ca.issue_host(
        HostId.parse("web-1"), _csr_key(), HOST_VALIDITY_SECS, 7
    )
    assert_equal(issued.serial, UInt64(7))
    assert_equal(issued.not_before, NOW)
    assert_equal(issued.not_after, NOW + HOST_VALIDITY_SECS)
    var want = _parse(_fixture("host-web-1.cert"))
    var got = _parse(issued.der)
    _same_certificate(got, want)
    var ca_certificate = _parse(_fixture("ca.cert"))
    var ca_spki = _spki_of_point(ca_certificate.subject_pubkey)
    var ca_key = P256Key.from_spki(Span(ca_spki))
    assert_true(ca_key.verify(Span(got.tbs_raw), Span(got.signature_value)))


# Proves the same for the coordinator's server certificate (dns names
# coordinator.example and hostkeeper.example, serial 8, 90 days, at NOW).
# Catches a server profile that drifted from the Rust CA's.
def test_an_issued_server_certificate_has_the_rust_profile() raises:
    var ca = _rust_ca()
    var names = List[String]()
    names.append("coordinator.example")
    names.append("hostkeeper.example")
    var issued = ca.issue_server(_csr_key(), names, List[IpAddr](), SERVER_VALIDITY_CAP_SECS, 8)
    assert_equal(issued.serial, UInt64(8))
    assert_equal(issued.not_after, NOW + SERVER_VALIDITY_CAP_SECS)
    var want = _parse(_fixture("server.cert"))
    var got = _parse(issued.der)
    _same_certificate(got, want)
    var ca_certificate = _parse(_fixture("ca.cert"))
    var ca_spki = _spki_of_point(ca_certificate.subject_pubkey)
    var ca_key = P256Key.from_spki(Span(ca_spki))
    assert_true(ca_key.verify(Span(got.tbs_raw), Span(got.signature_value)))


# Proves a host certificate the Rust CA issued is read back by the bundle of the
# CA certificate as host web-1 and the key of the request it was issued for, and
# that the Rust-issued server certificate is no host's. Catches a reader that
# cannot read what the Rust coordinator issued, which every host still holding
# such a certificate would meet when the coordinator is replaced.
def test_a_host_certificate_issued_by_rust_is_read_back() raises:
    var bundle = CaBundle.of(_fixture("ca.cert"))
    var host = _fixture("host-web-1.cert")
    var read = bundle.host_certificate(Span(host))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")
    var key = _csr_key()
    assert_true(read.value().key == key)
    var server = _fixture("server.cert")
    assert_false(Bool(bundle.host_certificate(Span(server))))


def _spki_of_point(point: List[UInt8]) -> List[UInt8]:
    """The DER SubjectPublicKeyInfo of an uncompressed P-256 `point` (0x04, x, y)."""
    var out: List[UInt8] = [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D,
        0x02, 0x01, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01,
        0x07, 0x03, 0x42, 0x00,
    ]
    for i in range(len(point)):
        out.append(point[i])
    return out^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
