# =============================================================================
# test_issue.mojo -- the certificates the CA signs: the host's client
# certificate and the coordinator's server certificate, each under its profile,
# and the caps and refusals of issuing.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/tests/ca.rs: `a_p256_request_gets_a_
# seven_day_client_certificate`, `a_host_certificate_is_valid_for_the_time_
# asked_up_to_the_cap`, `requested_extensions_are_never_copied`, `a_validity_
# over_the_cap_is_refused`, `the_server_certificate_is_server_auth_only_and_
# chains_to_the_ca`, `a_server_certificate_names_its_ip_addresses_after_its_dns_
# names` and `the_server_certificate_keeps_its_names_and_purpose`. Certificates
# are parsed back with komira's `crypto.cert` and checked field by field; the
# clock is injected (`FixedClock`), and the same CA is read again at another
# time through `Ca.load`.
#
# rustls is not here: the chain is checked with komira's `chain_verify` and
# `match_hostname`, which refuse a client certificate as a server's, a name or
# an address it does not carry and a certificate past its end.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto.cert import (
    DnAttribute,
    DerTime,
    P256PrivateKey,
    X509Certificate,
    chain_verify,
    csr_build,
    der_parse_tlv,
    match_hostname,
    x509_basic_constraints,
    x509_extended_key_usage,
    x509_find_extension,
    x509_oid_kp_client_auth,
    x509_oid_kp_server_auth,
    x509_parse_certificate,
)

from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment.issue import (
    CA_SERIAL,
    Ca,
    HOST_VALIDITY_SECS,
    SERVER_VALIDITY_CAP_SECS,
    SignError,
)
from hostkeeper_enrollment.key import CaFiles
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key, check_request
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


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _make(now: UInt64) raises -> Ca[FixedClock]:
    return Ca[FixedClock].make(FixedClock(now))


def _at(ca: Ca[FixedClock], now: UInt64) raises -> Ca[FixedClock]:
    """The same CA, its clock reading `now`."""
    return Ca[FixedClock].load(
        CaFiles(String("ca.key"), String("ca.cert")),
        ca.key_pkcs8_der(),
        ca.bundle().certificate_der(),
        FixedClock(now),
    )


def _key() raises -> P256Key:
    var spki = P256PrivateKey.generate().public_key_der()
    return P256Key.from_spki(Span(spki))


def _id(text: String) raises -> HostId:
    return HostId.parse(text)


def _parse(der: List[UInt8]) raises -> X509Certificate:
    return x509_parse_certificate(Span(der))


def _common_names(name: List[DnAttribute]) -> List[String]:
    var common_name: List[UInt32] = [2, 5, 4, 3]
    var out = List[String]()
    for i in range(len(name)):
        if name[i].oid == common_name:
            out.append(name[i].value)
    return out^


def _unix(t: DerTime) -> UInt64:
    """The unix seconds of a certificate's time (days from civil, Howard Hinnant)."""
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


def _purposes(cert: X509Certificate) raises -> String:
    """`server;` and `client;` for the purposes the extended key usage names, `other;` for any more."""
    var eku = x509_extended_key_usage(cert)
    if not eku:
        return "none"
    var named = 0
    var out = String()
    if eku.value().has(x509_oid_kp_server_auth()):
        out += "server;"
        named += 1
    if eku.value().has(x509_oid_kp_client_auth()):
        out += "client;"
        named += 1
    if len(eku.value().purposes) > named:
        out += "other;"
    return out^


def _key_usage(cert: X509Certificate) raises -> UInt8:
    """The first byte of the keyUsage bits: digitalSignature is 0x80, keyCertSign 0x04."""
    var oid: List[UInt32] = [2, 5, 29, 15]
    var at = x509_find_extension(cert, oid)
    assert_true(at >= 0)
    assert_equal(len(cert.extensions[at].value), 4)
    return cert.extensions[at].value[3]


def _alt_names(cert: X509Certificate) raises -> List[String]:
    """Every subjectAltName in the order the certificate holds them, as `uri:`, `dns:` or `other:` and its value, and an
    IP address as `ip:` and its bytes as the Rust `Debug` of a byte slice writes them (`ip:[192, 0, 2, 7]`)."""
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
        elif name.tag.tag_number == UInt32(7):
            var bytes = String("[")
            for i in range(name.value_pos, name.value_pos + name.value_len):
                if i > name.value_pos:
                    bytes += ", "
                bytes += String(Int(value[i]))
            out.append(String("ip:") + bytes + "]")
        else:
            out.append(String("other:") + text)
        pos = name.end_pos
    return out^


def _refusal_host(
    ca: Ca[FixedClock], validity_secs: UInt64, serial: UInt64
) raises -> SignError:
    var caught = Optional[SignError]()
    var host = _id("web-1")
    var key = _key()
    try:
        _ = ca.issue_host(host, key, validity_secs, serial)
    except e:
        caught = Optional[SignError](e)
    if not caught:
        raise Error("a host certificate was issued")
    return caught.take()


def _refusal_server(
    ca: Ca[FixedClock], dns: List[String], validity_secs: UInt64, serial: UInt64
) raises -> SignError:
    return _refusal_server_for(ca, dns, List[IpAddr](), validity_secs, serial)


def _refusal_server_for(
    ca: Ca[FixedClock],
    dns: List[String],
    ips: List[IpAddr],
    validity_secs: UInt64,
    serial: UInt64,
) raises -> SignError:
    var caught = Optional[SignError]()
    var key = _key()
    try:
        _ = ca.issue_server(key, dns, ips, validity_secs, serial)
    except e:
        caught = Optional[SignError](e)
    if not caught:
        raise Error("a server certificate was issued")
    return caught.take()


def _ip(text: String) raises -> IpAddr:
    var ip = IpAddr.parse(text)
    if not ip:
        raise Error("not an address: " + text)
    return ip.value().copy()


def _no_ips() -> List[IpAddr]:
    return List[IpAddr]()


def _server_names() -> List[String]:
    var out = List[String]()
    out.append("coordinator.example")
    out.append("hostkeeper.example")
    return out^


# Proves a host certificate for a P-256 request is valid exactly 7 days from the
# injected clock, names its host as the single subject `host:<id>` of the
# approved id, is issued by the CA, is `clientAuth` alone and `CA:FALSE`, has
# `digitalSignature` and no `keyCertSign`, carries the serial and the request's
# key. Catches a validity that is not exactly 7 days from the injected clock, an
# extended key usage that is not `clientAuth` alone, a certificate that is not
# `CA:FALSE`, and a subject that is the CSR's (the placeholder or another id)
# instead of the approved `host:<id>`.
def test_a_p256_request_gets_a_seven_day_client_certificate() raises:
    var ca = _make(NOW)
    var subjects = List[String]()
    subjects.append("host:pending")
    subjects.append("host:someone-else")
    for i in range(len(subjects)):
        var host = P256PrivateKey.generate()
        var csr = csr_build(host, subjects[i])
        var verified = check_request(Span(csr))
        var cert = ca.issue_host(
            _id("web-1"), verified.key(), HOST_VALIDITY_SECS, 7
        )
        assert_equal(cert.serial, UInt64(7), subjects[i])
        assert_equal(cert.not_before, NOW, subjects[i])
        assert_equal(cert.not_after, NOW + 7 * 24 * 60 * 60, subjects[i])
        var parsed = _parse(cert.der)
        assert_equal(_unix(parsed.not_before), NOW, subjects[i])
        assert_equal(_unix(parsed.not_after), NOW + HOST_VALIDITY_SECS)
        var names = _common_names(parsed.subject)
        assert_equal(len(names), 1)
        assert_equal(names[0], "host:web-1")
        assert_equal(len(parsed.subject), 1)
        var issuer = _common_names(parsed.issuer)
        assert_equal(len(issuer), 1)
        assert_equal(issuer[0], "hostkeeper CA")
        assert_equal(_purposes(parsed), "client;")
        assert_false(x509_basic_constraints(parsed).value().ca)
        var usage = _key_usage(parsed)
        assert_true(usage & 0x80 != 0)
        assert_true(usage & 0x04 == 0)
        assert_equal(len(parsed.serial_number), 1)
        assert_equal(parsed.serial_number[0], UInt8(7))
        assert_true(parsed.subject_pubkey == verified.key().point())


# Proves a host certificate is valid for the time asked, from one second to the
# cap, and a validity of 0 or one second over the 7-day cap is refused.
# Catches `issue_host` signing for another time than the validity it is given,
# and taking a validity of 0 or over the 7-day cap instead of refusing it.
def test_a_host_certificate_is_valid_for_the_time_asked_up_to_the_cap() raises:
    var ca = _make(NOW)
    var key = _key()
    var secs: List[UInt64] = [1, 60, HOST_VALIDITY_SECS]
    var serials: List[UInt64] = [2, 3, 4]
    for i in range(3):
        var cert = ca.issue_host(_id("web-1"), key, secs[i], serials[i])
        assert_equal(cert.not_before, NOW)
        assert_equal(cert.not_after, NOW + secs[i])
        assert_equal(_unix(_parse(cert.der).not_after), NOW + secs[i], String(secs[i]))
    var empty = _refusal_host(ca, 0, 5)
    assert_equal(empty.kind, SignError.EMPTY_VALIDITY)
    var over = _refusal_host(ca, HOST_VALIDITY_SECS + 1, 5)
    assert_equal(over.kind, SignError.VALIDITY_OVER_CAP)
    assert_equal(
        String(over),
        "validity_over_cap: 604801 seconds asked for, at most 604800 allowed",
    )


# Proves a request asking for `serverAuth`, a subjectAltName, `CA:TRUE` and
# `keyCertSign` is accepted and its certificate has none of them: its
# subjectAltNames are the fixed host role and the host id and nothing asked for.
# Catches the CA copying anything the request asked for.
def test_requested_extensions_are_never_copied() raises:
    var ca = _make(NOW)
    var csr = _read(String(FIXTURES) + "csr-asking.der")
    var verified = check_request(Span(csr))
    var cert = ca.issue_host(
        _id("web-2"), verified.key(), HOST_VALIDITY_SECS, 9
    )
    var parsed = _parse(cert.der)
    assert_equal(_purposes(parsed), "client;")
    var names = _alt_names(parsed)
    assert_equal(len(names), 2)
    assert_equal(names[0], "uri:urn:hostkeeper:host-role:host")
    assert_equal(names[1], "dns:web-2")
    assert_false(x509_basic_constraints(parsed).value().ca)
    assert_true(_key_usage(parsed) & 0x04 == 0)
    assert_equal(len(_common_names(parsed.subject)), 1)
    assert_equal(_common_names(parsed.subject)[0], "host:web-2")


# Proves the caps and refusals of issuing: one second over each cap is
# `validity_over_cap` (with its token and text), each cap itself is accepted, an
# empty validity and the serials 0 and 1 (the CA certificate's own) are refused
# with their texts, and a clock whose window does not fit a certificate (past
# u64, or the year 10000) is refused naming the clock. Catches a cap held only
# by callers, a reserved serial signed, and a window past the year 9999 signed.
def test_a_validity_over_the_cap_is_refused() raises:
    var ca = _make(NOW)
    var over = _refusal_host(ca, HOST_VALIDITY_SECS + 1, 2)
    assert_equal(over.kind, SignError.VALIDITY_OVER_CAP)
    assert_equal(over.token().value(), "validity_over_cap")
    assert_equal(
        String(over),
        "validity_over_cap: 604801 seconds asked for, at most 604800 allowed",
    )
    var server_over = _refusal_server(
        ca, _server_names(), SERVER_VALIDITY_CAP_SECS + 1, 2
    )
    assert_equal(server_over.kind, SignError.VALIDITY_OVER_CAP)
    assert_equal(
        String(server_over),
        "validity_over_cap: 7776001 seconds asked for, at most 7776000 allowed",
    )
    var at_cap = ca.issue_server(
        _key(), _server_names(), _no_ips(), SERVER_VALIDITY_CAP_SECS, 3
    )
    assert_equal(at_cap.not_after, NOW + SERVER_VALIDITY_CAP_SECS)
    assert_equal(
        ca.issue_host(_id("web-1"), _key(), HOST_VALIDITY_SECS, 4).not_after,
        NOW + HOST_VALIDITY_SECS,
    )
    assert_equal(ca.issue_host(_id("web-1"), _key(), 1, 5).not_after, NOW + 1)

    var empty = _refusal_host(ca, 0, 2)
    assert_equal(empty.kind, SignError.EMPTY_VALIDITY)
    assert_false(Bool(empty.token()))
    assert_equal(
        String(empty), "a certificate needs a validity of at least one second"
    )
    var zero = _refusal_host(ca, 60, 0)
    assert_equal(zero.kind, SignError.BAD_SERIAL)
    assert_false(Bool(zero.token()))
    assert_equal(
        String(zero), "serial 0 is not one a certificate of this CA may carry"
    )
    var own = _refusal_host(ca, 60, CA_SERIAL)
    assert_equal(own.kind, SignError.BAD_SERIAL)
    assert_equal(
        String(own), "serial 1 is not one a certificate of this CA may carry"
    )

    var past_u64 = _refusal_host(_at(ca, UInt64.max - 10), 60, 2)
    assert_equal(past_u64.kind, SignError.CLOCK_OUT_OF_RANGE)
    assert_equal(
        String(past_u64),
        "the clock reads 18446744073709551605, whose validity window does not"
        " fit a certificate",
    )
    # The year 10000 does not fit a certificate's time.
    var far = _refusal_host(_at(ca, 253_402_300_800), 60, 2)
    assert_equal(far.kind, SignError.CLOCK_OUT_OF_RANGE)
    assert_equal(
        String(far),
        "the clock reads 253402300800, whose validity window does not fit a"
        " certificate",
    )


# Proves the server certificate is `serverAuth` alone, named by the DNS names
# asked for in the order given, subject `hostkeeper coordinator`, `CA:FALSE`,
# chains to the CA for the coordinator's names at a time inside its validity and
# not for another name or after its end, that a host certificate is no server's,
# and that names outside the grammar are refused (none at all, an underscore, a
# non-ASCII letter, 253 bytes and one more), while a 252-byte name is signed and
# named as given. Catches a server certificate a TLS
# client does not accept for the coordinator's name against the CA bundle, one
# that also works as a client certificate, a host certificate that works as a
# server's, and DNS names outside the grammar being signed.
def test_the_server_certificate_is_server_auth_only_and_chains_to_the_ca() raises:
    var ca = _make(NOW)
    var names = _server_names()
    var server = ca.issue_server(_key(), names, _no_ips(), 30 * 24 * 60 * 60, 2)
    var client = ca.issue_host(_id("web-1"), _key(), HOST_VALIDITY_SECS, 3)
    var parsed = _parse(server.der)
    assert_equal(_purposes(parsed), "server;")
    var subject = _common_names(parsed.subject)
    assert_equal(len(subject), 1)
    assert_equal(subject[0], "hostkeeper coordinator")
    assert_false(x509_basic_constraints(parsed).value().ca)
    var listed = _alt_names(parsed)
    assert_equal(len(listed), 2)
    assert_equal(listed[0], "dns:coordinator.example")
    assert_equal(listed[1], "dns:hostkeeper.example")

    var anchors = List[X509Certificate]()
    anchors.append(_parse(ca.bundle().certificate_der()))
    var inside = (UInt16(2027), UInt8(1), UInt8(15), UInt8(8), UInt8(1), UInt8(0))
    var chain = List[X509Certificate]()
    chain.append(parsed.copy())
    assert_true(chain_verify(chain, anchors, inside))
    assert_true(match_hostname(parsed, "coordinator.example"))
    assert_true(match_hostname(parsed, "hostkeeper.example"))
    assert_false(match_hostname(parsed, "other.example"))
    # A host certificate is not a server's, whatever the CA.
    var as_server = List[X509Certificate]()
    as_server.append(_parse(client.der))
    var refused_as_server = False
    try:
        _ = chain_verify(as_server, anchors, inside)
    except:
        refused_as_server = True
    assert_true(refused_as_server)
    # Past its 30 days the server certificate is refused.
    var late = (UInt16(2027), UInt8(2), UInt8(14), UInt8(8), UInt8(0), UInt8(1))
    var refused_late = False
    try:
        _ = chain_verify(chain, anchors, late)
    except:
        refused_late = True
    assert_true(refused_late)

    var long = (
        _repeat("a", 61)
        + "."
        + _repeat(_repeat("a", 60) + ".", 3)
        + "example"
    )
    assert_equal(len(long.as_bytes()), 252)
    var too_long = String("ab") + long
    var bad = List[String]()
    bad.append("Bad_Name.example")
    bad.append("é.example")
    bad.append(too_long)
    for i in range(len(bad)):
        var one = List[String]()
        one.append(bad[i])
        var refused = _refusal_server(ca, one, 60, 9)
        assert_equal(refused.kind, SignError.BAD_DNS_NAME, bad[i])
    var underscore = List[String]()
    underscore.append("Bad_Name.example")
    assert_equal(
        String(_refusal_server(ca, underscore, 60, 9)),
        '"Bad_Name.example" is not a DNS name the CA signs',
    )
    var none = _refusal_server(ca, List[String](), 60, 9)
    assert_equal(none.kind, SignError.NO_DNS_NAME)
    assert_equal(String(none), "a server certificate needs at least one DNS name")
    var whole = List[String]()
    whole.append(long)
    var issued = ca.issue_server(_key(), whole, _no_ips(), 60, 9)
    var listed_long = _alt_names(_parse(issued.der))
    assert_equal(len(listed_long), 1)
    assert_equal(listed_long[0], String("dns:") + long)
    assert_equal(_purposes(_parse(issued.der)), "server;")


# Proves the server certificate names only what it is asked for: its DNS name
# and then its IP address (the Rust expected values: `dns:coordinator.example`,
# then the four bytes of 192.0.2.7), no host-role URI and no host id, and
# `serverAuth` alone.
# Catches the host name added to the server profile with the host profile's,
# and an address left out or named as a DNS name.
def test_the_server_certificate_keeps_its_names_and_purpose() raises:
    var ca = _make(NOW)
    var names = List[String]()
    names.append("coordinator.example")
    var ips = List[IpAddr]()
    ips.append(_ip("192.0.2.7"))
    var server = ca.issue_server(_key(), names, ips, SERVER_VALIDITY_CAP_SECS, 6)
    var parsed = _parse(server.der)
    var listed = _alt_names(parsed)
    assert_equal(len(listed), 2)
    assert_equal(listed[0], "dns:coordinator.example")
    assert_equal(listed[1], "ip:[192, 0, 2, 7]")
    assert_equal(_purposes(parsed), "server;")
    assert_equal(_key_usage(parsed) & 0x80, UInt8(0x80))


# Proves a server certificate asked for two DNS names, an IPv4 and an IPv6
# address names the DNS names in their order and then the addresses as IP
# subjectAltNames, in their order, each its 4 or 16 bytes (the Rust expected
# values); that it chains to the CA and is matched for each address and DNS
# name it names and not for a neighbouring address of either family; and that
# addresses with no DNS name are refused as `NO_DNS_NAME`.
# Catches a server certificate that leaves out the IP addresses asked for, names
# them in another form than an IP subjectAltName (a TLS client dialing the
# address would refuse it), drops or reorders the DNS names beside them, or is
# accepted for an address it does not name; and an address alone signed as a
# server certificate.
def test_a_server_certificate_names_its_ip_addresses_after_its_dns_names() raises:
    var ca = _make(NOW)
    var ips = List[IpAddr]()
    ips.append(_ip("192.0.2.7"))
    ips.append(_ip("2001:db8::7"))
    var server = ca.issue_server(_key(), _server_names(), ips, 3600, 2)
    var parsed = _parse(server.der)
    var listed = _alt_names(parsed)
    assert_equal(len(listed), 4)
    assert_equal(listed[0], "dns:coordinator.example")
    assert_equal(listed[1], "dns:hostkeeper.example")
    assert_equal(listed[2], "ip:[192, 0, 2, 7]")
    assert_equal(
        listed[3], "ip:[32, 1, 13, 184, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7]"
    )

    var anchors = List[X509Certificate]()
    anchors.append(_parse(ca.bundle().certificate_der()))
    var chain = List[X509Certificate]()
    chain.append(parsed.copy())
    var inside = (UInt16(2027), UInt8(1), UInt8(15), UInt8(8), UInt8(0), UInt8(30))
    assert_true(chain_verify(chain, anchors, inside))
    assert_true(match_hostname(parsed, "192.0.2.7"))
    assert_true(match_hostname(parsed, "2001:db8::7"))
    assert_true(match_hostname(parsed, "hostkeeper.example"))
    assert_false(match_hostname(parsed, "192.0.2.8"))
    assert_false(match_hostname(parsed, "2001:db8::8"))

    var only = List[IpAddr]()
    only.append(_ip("192.0.2.7"))
    var no_dns = _refusal_server_for(ca, List[String](), only, 60, 3)
    assert_equal(no_dns.kind, SignError.NO_DNS_NAME)
    assert_equal(
        String(no_dns), "a server certificate needs at least one DNS name"
    )


# Proves a CA whose key is not the key of its certificate signs nothing: a host certificate and a server certificate
# are each refused as `SignError.SIGNING`, the text beginning "signing failed: ".
# Catches a refusal of the signing library answered as a certificate, or as an abort.
def test_a_ca_whose_key_is_not_its_certificates_refuses_to_sign() raises:
    var made = _make(NOW)
    var other = Ca[FixedClock](_checked=P256PrivateKey.generate(), bundle=made.bundle(), clock=FixedClock(NOW))
    var host = _refusal_host(other, HOST_VALIDITY_SECS, 2)
    assert_equal(host.kind, SignError.SIGNING)
    assert_true(String(host).startswith("signing failed: "))
    var server = _refusal_server(other, _server_names(), SERVER_VALIDITY_CAP_SECS, 3)
    assert_equal(server.kind, SignError.SIGNING)
    assert_true(String(server).startswith("signing failed: "))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
