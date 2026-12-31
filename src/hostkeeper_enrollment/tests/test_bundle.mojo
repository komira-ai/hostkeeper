# =============================================================================
# test_bundle.mojo -- the CA certificate as the hosts see it, and a host
# certificate read back as the host it names.
# =============================================================================
#
# The port of `a_host_certificate_without_a_host_role_is_still_read`
# (crates/hostkeeper-enrollment/tests/ca.rs) and of the rules of
# `CaBundle::host_certificate` that the coordinator's reads depend on: a
# certificate is read as a host's only when this CA signed it and its subject is
# exactly `host:<id>`. The certificate "from before the host role" is signed
# here with komira's `certificate_sign` under the CA's key, with the subject and
# client purpose of that release and no subjectAltName.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    CertificateTemplate,
    P256PrivateKey,
    certificate_sign,
)

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.bundle import CaBundle
from hostkeeper_enrollment.issue import Ca, HOST_VALIDITY_SECS
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.validity import UnixClock

comptime NOW = UInt64(1_800_000_000)


@fieldwise_init
struct FixedClock(Copyable, Movable, UnixClock):
    """A clock that reads what the test set."""

    var now: UInt64

    def now_unix(self) -> UInt64:
        return self.now


def _make() raises -> Ca[FixedClock]:
    return Ca[FixedClock].make(FixedClock(NOW))


def _spki() raises -> List[UInt8]:
    return P256PrivateKey.generate().public_key_der()


def _signed(
    ca: Ca[FixedClock],
    common_name: String,
    spki: List[UInt8],
    client_auth: Bool,
) raises -> List[UInt8]:
    """A certificate for `spki` signed under `ca`'s key, in the form of a release before the host role: only a subject and a purpose."""
    var template = CertificateTemplate(
        UInt64(2), Int64(NOW), Int64(NOW + HOST_VALIDITY_SECS), common_name
    )
    template.client_auth = client_auth
    var pkcs8 = ca.key_pkcs8_der()
    var key = P256PrivateKey.from_pkcs8_der(Span(pkcs8))
    var issuer = ca.bundle().certificate_der()
    return certificate_sign(template, Span(spki), key, Span(issuer))


# Proves a host certificate this CA issued is read back as the host it names and
# the key it certifies, and as nothing by another CA, by a bundle that is no
# certificate, or when the certificate is no certificate or has been changed
# after signing. Catches a certificate read as a host's when another CA signed
# it, or when its signature does not verify.
def test_a_host_certificate_is_read_back_only_when_this_ca_signed_it() raises:
    var ca = _make()
    var other = _make()
    var spki = _spki()
    var key = P256Key.from_spki(Span(spki))
    var issued = ca.issue_host(
        HostId.parse("web-1"), key, HOST_VALIDITY_SECS, 7
    )
    var read = ca.bundle().host_certificate(Span(issued.der))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")
    assert_true(read.value().key == key)
    assert_true(read.value().key.point() == key.point())

    assert_false(Bool(other.bundle().host_certificate(Span(issued.der))))
    var garbage: List[UInt8] = [1, 2, 3]
    assert_false(Bool(ca.bundle().host_certificate(Span(garbage))))
    var empty = List[UInt8]()
    assert_false(Bool(ca.bundle().host_certificate(Span(empty))))
    assert_false(Bool(CaBundle.of(garbage.copy()).host_certificate(Span(issued.der))))
    var changed_signature = issued.der.copy()
    changed_signature[len(changed_signature) - 1] ^= 0x01
    assert_false(Bool(ca.bundle().host_certificate(Span(changed_signature))))
    # A byte of the signed part changed (the end of the validity), signature kept.
    var changed_body = issued.der.copy()
    changed_body[90] ^= 0x01
    assert_false(Bool(ca.bundle().host_certificate(Span(changed_body))))


# Proves a certificate of this CA that is not a host's client certificate is no
# host's: the coordinator's server certificate (its subject names no host), the
# CA's own certificate, and certificates whose subject is `host:` with a bad id
# or has no `host:` prefix. Catches the coordinator's server certificate, or any
# certificate this CA signed, taken as a host's.
def test_only_a_subject_host_id_is_a_host_certificate() raises:
    var ca = _make()
    var spki = _spki()
    var key = P256Key.from_spki(Span(spki))
    var dns = List[String]()
    dns.append("coordinator.example")
    var server = ca.issue_server(key, dns, List[IpAddr](), 60, 3)
    assert_false(Bool(ca.bundle().host_certificate(Span(server.der))))
    var own = ca.bundle().certificate_der()
    assert_false(Bool(ca.bundle().host_certificate(Span(own))))
    var bad_id = _signed(ca, "host:Web_1", spki, True)
    var no_prefix = _signed(ca, "web-1", spki, True)
    var empty_id = _signed(ca, "host:", spki, True)
    assert_false(Bool(ca.bundle().host_certificate(Span(bad_id))))
    assert_false(Bool(ca.bundle().host_certificate(Span(no_prefix))))
    assert_false(Bool(ca.bundle().host_certificate(Span(empty_id))))
    var fine = _signed(ca, "host:web-1", spki, True)
    assert_true(Bool(ca.bundle().host_certificate(Span(fine))))


# Proves a host certificate in the form a release before this one issued
# (`CN=host:<id>` and no subjectAltName), signed by the CA's key, is still read
# as its host and its key. Catches a reader that came to require the fixed host
# role and so refuses every host still on a certificate issued before it, until
# that host renews.
def test_a_host_certificate_without_a_host_role_is_still_read() raises:
    var ca = _make()
    var spki = _spki()
    var key = P256Key.from_spki(Span(spki))
    var der = _signed(ca, "host:web-1", spki, True)
    var read = ca.bundle().host_certificate(Span(der))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")
    assert_true(read.value().key.point() == key.point())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
