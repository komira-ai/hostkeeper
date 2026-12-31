# =============================================================================
# test_host_role.mojo -- what a host certificate names: the fixed host role by
# a URI, and the host by one DNS name.
# =============================================================================
#
# The port of the host-role tests of crates/hostkeeper-enrollment/tests/ca.rs:
# `every_host_certificate_names_the_fixed_host_role`, `a_host_role_prefix_that_
# is_not_ascii_signs_no_host_certificate`, `a_host_certificate_names_the_host_
# by_one_non_critical_dns_name`, `a_host_id_of_63_bytes_is_the_dns_name_whole`
# and `a_renewed_host_certificate_carries_the_dns_name_too`. (`a_host_
# certificate_without_a_host_role_is_still_read` is in test_bundle.mojo.)
# The subjectAltNames are read back in the order the certificate holds them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    P256PrivateKey,
    X509Certificate,
    der_parse_tlv,
    x509_extended_key_usage,
    x509_find_extension,
    x509_oid_kp_client_auth,
    x509_oid_kp_server_auth,
    x509_parse_certificate,
)

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.issue import (
    Ca,
    DEFAULT_HOST_ROLE_URI_PREFIX,
    HOST_ROLE,
    HOST_VALIDITY_SECS,
    SERVER_VALIDITY_CAP_SECS,
    SignError,
)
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


def _key() raises -> P256Key:
    var spki = P256PrivateKey.generate().public_key_der()
    return P256Key.from_spki(Span(spki))


def _id(text: String) raises -> HostId:
    return HostId.parse(text)


def _parse(der: List[UInt8]) raises -> X509Certificate:
    return x509_parse_certificate(Span(der))


def _alt_names(cert: X509Certificate) raises -> List[String]:
    """Every subjectAltName in the order the certificate holds them, as `uri:`, `dns:` or `other:` and its value."""
    var oid: List[UInt32] = [2, 5, 29, 17]
    var out = List[String]()
    var at = x509_find_extension(cert, oid)
    if at < 0:
        return out^
    var value = cert.extensions[at].value.copy()
    var sequence = der_parse_tlv(Span(value), 0)
    var pos = sequence.value_pos
    while pos < sequence.end_pos:
        var name = der_parse_tlv(Span(value), pos)
        var text = String()
        for i in range(name.value_pos, name.value_pos + name.value_len):
            text += chr(Int(value[i]))
        if name.tag.tag_number == UInt32(6):
            out.append(String("uri:") + text)
        elif name.tag.tag_number == UInt32(2):
            out.append(String("dns:") + text)
        else:
            out.append(String("other:") + text)
        pos = name.end_pos
    return out^


def _expect_names(cert: List[UInt8], first: String, second: String) raises:
    var names = _alt_names(_parse(cert))
    assert_equal(len(names), 2)
    assert_equal(names[0], first)
    assert_equal(names[1], second)


# Proves the constants of the profile: the host role is `host`, the default
# prefix is the coordinator's `--host-role-uri-prefix` default. Catches a
# default that moved, which would rename every host certificate's role.
def test_the_host_role_constants_are_the_profile() raises:
    assert_equal(String(HOST_ROLE), "host")
    assert_equal(String(DEFAULT_HOST_ROLE_URI_PREFIX), "urn:hostkeeper:host-role:")
    assert_equal(HOST_VALIDITY_SECS, UInt64(604800))
    assert_equal(SERVER_VALIDITY_CAP_SECS, UInt64(7776000))


# Proves a host certificate names the fixed host role `host` as its first
# subjectAltName, after the default prefix, or after the prefix the CA is given
# (the coordinator's `--host-role-uri-prefix`), whatever the host id, then the
# host id as a DNS name; the server certificate names no URI. Catches a host
# certificate without a host-role URI, which readers that require one refuse,
# or one naming a role of the host, which would go stale at its first move.
def test_every_host_certificate_names_the_fixed_host_role() raises:
    var ca = _make()
    var issued = ca.issue_host(_id("db-7"), _key(), HOST_VALIDITY_SECS, 5)
    _expect_names(issued.der, "uri:urn:hostkeeper:host-role:host", "dns:db-7")
    var dns = List[String]()
    dns.append("coordinator.example")
    var server = ca.issue_server(_key(), dns, List[IpAddr](), SERVER_VALIDITY_CAP_SECS, 6)
    var server_names = _alt_names(_parse(server.der))
    assert_equal(len(server_names), 1)
    assert_equal(server_names[0], "dns:coordinator.example")

    var prefixed = ca^.with_host_role_uri_prefix("urn:kbf:host-role:")
    var again = prefixed.issue_host(_id("web-1"), _key(), HOST_VALIDITY_SECS, 7)
    _expect_names(again.der, "uri:urn:kbf:host-role:host", "dns:web-1")


# Proves a CA given a host-role prefix that is not ASCII signs no host
# certificate, refused naming the URI, and still signs a server certificate.
# Catches a host certificate signed with a host-role URI no reader can parse.
def test_a_host_role_prefix_that_is_not_ascii_signs_no_host_certificate() raises:
    var ca = _make().with_host_role_uri_prefix("urn:rôle:")
    var caught = Optional[SignError]()
    var host = _id("web-1")
    var key = _key()
    try:
        _ = ca.issue_host(host, key, HOST_VALIDITY_SECS, 5)
    except e:
        caught = Optional[SignError](e)
    assert_true(Bool(caught))
    var refused = caught.take()
    assert_equal(refused.kind, SignError.BAD_HOST_ROLE_URI)
    assert_equal(
        String(refused),
        'the host-role URI "urn:rôle:host" is not one a certificate carries',
    )
    var dns = List[String]()
    dns.append("coordinator.example")
    var server = ca.issue_server(_key(), dns, List[IpAddr](), SERVER_VALIDITY_CAP_SECS, 6)
    assert_true(len(server.der) > 0)


# Proves a host certificate's subjectAltNames are exactly the host-role URI and
# the host id as a DNS name, in that order, in one extension that is not
# critical (the subject is not empty, so a verifier that does not know a name
# refuses nothing); the extended key usage is `clientAuth` alone. Catches a
# second DNS name, a critical subjectAltName that a released daemon refuses, or
# a server purpose added with the name.
def test_a_host_certificate_names_the_host_by_one_non_critical_dns_name() raises:
    var ca = _make()
    var issued = ca.issue_host(_id("web-1"), _key(), HOST_VALIDITY_SECS, 5)
    var parsed = _parse(issued.der)
    _expect_names(issued.der, "uri:urn:hostkeeper:host-role:host", "dns:web-1")
    var oid: List[UInt32] = [2, 5, 29, 17]
    var count = 0
    for i in range(len(parsed.extensions)):
        if parsed.extensions[i].oid == oid:
            count += 1
            assert_false(parsed.extensions[i].critical)
    assert_equal(count, 1)
    var eku = x509_extended_key_usage(parsed).value().copy()
    assert_equal(len(eku.purposes), 1)
    assert_true(eku.has(x509_oid_kp_client_auth()))
    assert_false(eku.has(x509_oid_kp_server_auth()))


# Proves a host id of the longest length, 63 bytes, is a host certificate's DNS
# name whole. Catches a DNS name cut or refused at the label limit.
def test_a_host_id_of_63_bytes_is_the_dns_name_whole() raises:
    var ca = _make()
    var id = String("h")
    for _ in range(62):
        id += "a"
    assert_equal(len(id.as_bytes()), 63)
    var issued = ca.issue_host(_id(id), _key(), HOST_VALIDITY_SECS, 5)
    _expect_names(
        issued.der, "uri:urn:hostkeeper:host-role:host", String("dns:") + id
    )


# Proves a certificate issued again for the same host and key, as the
# coordinator's `Renew` issues it (a new serial, the same `issue_host`), carries
# the same DNS name and host role as the first. Catches a renewal that drops the
# host name, so a host loses it at its first renewal.
def test_a_renewed_host_certificate_carries_the_dns_name_too() raises:
    var ca = _make()
    var key = _key()
    var first = ca.issue_host(_id("web-1"), key, HOST_VALIDITY_SECS, 5)
    var renewed = ca.issue_host(_id("web-1"), key, HOST_VALIDITY_SECS, 6)
    assert_false(first.der == renewed.der)
    _expect_names(first.der, "uri:urn:hostkeeper:host-role:host", "dns:web-1")
    _expect_names(renewed.der, "uri:urn:hostkeeper:host-role:host", "dns:web-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
