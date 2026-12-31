# =============================================================================
# test_ca_key.mojo -- the CA's key and certificate: making them, loading them
# again from their bytes, and what is refused.
# =============================================================================
#
# The port of `the_ca_fingerprint_is_the_sha256_of_the_ca_certificate` and of
# the key and certificate half of `the_ca_key_file_must_be_owner_only`
# (crates/hostkeeper-enrollment/tests/ca.rs). The Rust CA reads and writes its
# two files; this package does not (reading the key file with its owner and mode
# check needs komira's trusted open, step K57): `Ca.make` returns a CA whose key
# and certificate bytes the caller writes (0600 and 0644), and `Ca.load` takes
# the bytes the caller read and the two paths, which only the refusal texts
# name. So the tests of the mode, the symbolic link, the missing files, the file
# that exists and the path with no file name are not ported; the store's file port is not
# ported (Decision D5), and the trusted open (step K57) is pending.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from crypto.cert import (
    DnAttribute,
    DerTime,
    P256PrivateKey,
    X509Certificate,
    x509_basic_constraints,
    x509_find_extension,
    x509_parse_certificate,
)

from hostkeeper_enrollment.bundle import CaBundle, PollBundle
from hostkeeper_enrollment.issue import (
    CA_COMMON_NAME,
    CA_SERIAL,
    CA_VALIDITY_SECS,
    Ca,
    HOST_VALIDITY_SECS,
)
from hostkeeper_enrollment.key import CaError, CaFiles
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.validity import UnixClock

comptime NOW = UInt64(1_800_000_000)
comptime KEY_PATH = "ca.key"
comptime CERT_PATH = "ca.cert"


@fieldwise_init
struct FixedClock(Copyable, Movable, UnixClock):
    """A clock that reads what the test set."""

    var now: UInt64

    def now_unix(self) -> UInt64:
        return self.now


def _files() -> CaFiles:
    return CaFiles(String(KEY_PATH), String(CERT_PATH))


def _make(now: UInt64) raises CaError -> Ca[FixedClock]:
    return Ca[FixedClock].make(FixedClock(now))


def _load(
    key: List[UInt8], certificate: List[UInt8], now: UInt64
) raises -> Ca[FixedClock]:
    return Ca[FixedClock].load(_files(), key, certificate, FixedClock(now))


def _refusal(key: List[UInt8], certificate: List[UInt8]) raises -> CaError:
    var caught = Optional[CaError]()
    try:
        _ = Ca[FixedClock].load(_files(), key, certificate, FixedClock(NOW))
    except e:
        caught = Optional[CaError](e)
    if not caught:
        raise Error("the CA loaded")
    return caught.take()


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


def _ed25519_pkcs8() -> List[UInt8]:
    """A PKCS#8 PrivateKeyInfo of an Ed25519 key (RFC 8410): a key of another type."""
    var out: List[UInt8] = [
        0x30, 0x2E, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65,
        0x70, 0x04, 0x22, 0x04, 0x20,
    ]
    for _ in range(32):
        out.append(7)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


# Proves the fingerprint is the SHA-256 of the CA certificate's DER, as 32 bytes
# and as 64 lower-case hex digits (the value a daemon config pins), computed
# here with komira's SHA-256, and is the same when the CA is loaded again from
# its two files; a poll bundle holds the CA's bundle. Catches a fingerprint that
# is not the SHA-256 of the CA certificate's DER, or a CA certificate that
# changes when the CA is loaded again.
def test_the_ca_fingerprint_is_the_sha256_of_the_ca_certificate() raises:
    var ca = _make(NOW)
    var bundle = ca.bundle()
    var der = bundle.certificate_der()
    var independent = sha256(Span(der))
    var sha = bundle.sha256()
    assert_equal(len(sha), 32)
    for i in range(32):
        assert_equal(sha[i], independent[i])
    assert_equal(bundle.sha256_hex(), hex_lower(Span(independent)))
    var reloaded = _load(ca.key_pkcs8_der(), der, NOW)
    assert_equal(reloaded.bundle().sha256_hex(), bundle.sha256_hex())
    assert_true(reloaded.bundle().certificate_der() == der)
    var issued: List[UInt8] = [1, 2, 3]
    var poll = PollBundle(issued^, HostId.parse("web-1"), ca.bundle())
    assert_equal(poll.ca.sha256_hex(), bundle.sha256_hex())
    assert_equal(poll.host_id.as_str(), "web-1")
    assert_equal(len(poll.certificate_der), 3)


# Proves the CA certificate is the profile of a CA: self-signed (its issuer is
# its subject, its signature verifies under its own key), serial 1, common name
# `hostkeeper CA`, `CA:TRUE` with a path length of 0, `keyCertSign` and
# `cRLSign` as its only key usages, and valid `CA_VALIDITY_SECS` (20 years of
# 365 days) from the clock. Catches a CA certificate that may sign a CA below
# it, that lacks keyCertSign, that carries the serial of a host certificate, or
# whose window is not the clock's.
def test_the_ca_certificate_is_a_self_signed_ca_of_twenty_years() raises:
    var ca = _make(NOW)
    var der = ca.bundle().certificate_der()
    var parsed = _parse(der)
    var subject = _common_names(parsed.subject)
    assert_equal(len(subject), 1)
    assert_equal(subject[0], String(CA_COMMON_NAME))
    assert_equal(subject[0], "hostkeeper CA")
    var issuer = _common_names(parsed.issuer)
    assert_equal(len(issuer), 1)
    assert_equal(issuer[0], "hostkeeper CA")
    assert_equal(len(parsed.serial_number), 1)
    assert_equal(UInt64(parsed.serial_number[0]), CA_SERIAL)
    assert_equal(_unix(parsed.not_before), NOW)
    assert_equal(_unix(parsed.not_after), NOW + CA_VALIDITY_SECS)
    assert_equal(CA_VALIDITY_SECS, UInt64(20 * 365 * 24 * 60 * 60))
    var constraints = x509_basic_constraints(parsed).value().copy()
    assert_true(constraints.ca)
    assert_equal(constraints.path_len.value(), 0)
    var usage: List[UInt32] = [2, 5, 29, 15]
    var at = x509_find_extension(parsed, usage)
    assert_true(at >= 0)
    # keyCertSign (0x04) and cRLSign (0x02), no digitalSignature.
    assert_equal(parsed.extensions[at].value[3], UInt8(0x06))
    var pkcs8 = ca.key_pkcs8_der()
    var key = P256PrivateKey.from_pkcs8_der(Span(pkcs8))
    var spki = key.public_key_der()
    var public = P256Key.from_spki(Span(spki))
    assert_true(public.verify(Span(parsed.tbs_raw), Span(parsed.signature_value)))
    assert_true(parsed.subject_pubkey == public.point())


# Proves two CAs are two keys: their certificates and fingerprints differ.
# Catches a CA made from a fixed key.
def test_each_ca_has_a_key_of_its_own() raises:
    var one = _make(NOW)
    var other = _make(NOW)
    assert_false(one.key_pkcs8_der() == other.key_pkcs8_der())
    assert_false(one.bundle().sha256_hex() == other.bundle().sha256_hex())


# Proves a CA loaded from the bytes of a made CA is that CA (the same
# certificate), issues certificates its certificate's key verifies, and takes
# its time from the clock it is given. Catches a load that makes a new key, or
# keeps the clock of the CA it was made by.
def test_a_made_ca_is_loaded_from_its_key_and_certificate_bytes() raises:
    var made = _make(NOW)
    var loaded = _load(made.key_pkcs8_der(), made.bundle().certificate_der(), NOW + 100)
    assert_true(loaded.bundle().certificate_der() == made.bundle().certificate_der())
    assert_equal(loaded.bundle().sha256_hex(), made.bundle().sha256_hex())
    var spki = P256PrivateKey.generate().public_key_der()
    var cert = loaded.issue_host(
        HostId.parse("web-1"), P256Key.from_spki(Span(spki)), HOST_VALIDITY_SECS, 2
    )
    assert_equal(cert.not_before, NOW + 100)
    var read = made.bundle().host_certificate(Span(cert.der))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")


# Proves a CA made at a time no certificate holds is refused naming the clock.
# Catches a CA made with a validity that wraps or passes the year 9999.
def test_a_ca_is_not_made_where_the_clock_cannot_hold_its_window() raises:
    var caught = Optional[CaError]()
    try:
        _ = _make(UInt64.max)
    except e:
        caught = Optional[CaError](e)
    assert_true(Bool(caught))
    var refused = caught.take()
    assert_equal(refused.kind, CaError.CLOCK_OUT_OF_RANGE)
    assert_equal(
        String(refused),
        "the clock reads 18446744073709551615, whose CA validity window does"
        " not fit a certificate",
    )
    var near = Optional[CaError]()
    try:
        # 20 years from this second is past the year 9999.
        _ = _make(253_402_300_799 - 1000)
    except e:
        near = Optional[CaError](e)
    assert_true(Bool(near))
    assert_equal(near.take().kind, CaError.CLOCK_OUT_OF_RANGE)


# Proves a CA is not loaded from a certificate that is another CA's, with the
# text naming the certificate's path. Catches a CA that signs under a key its
# certificate does not carry, so every certificate it issues fails to verify.
def test_a_certificate_of_another_key_is_refused() raises:
    var made = _make(NOW)
    var other = _make(NOW)
    var refused = _refusal(made.key_pkcs8_der(), other.bundle().certificate_der())
    assert_equal(refused.kind, CaError.CERTIFICATE_NOT_OF_KEY)
    assert_equal(
        String(refused),
        "the CA certificate ca.cert does not carry the CA key's public key",
    )


# Proves a key file that is not a PKCS#8 ECDSA P-256 key is refused with the
# key's path and why: bytes that are no key give komira's reason, and an
# Ed25519 PKCS#8 key (a key of another type) is told as not ECDSA P-256.
# Catches a key of another curve or type loaded as the CA's.
def test_a_key_that_is_not_a_p256_pkcs8_key_is_refused() raises:
    var made = _make(NOW)
    var certificate = made.bundle().certificate_der()
    var other_type = _refusal(_ed25519_pkcs8(), certificate)
    assert_equal(other_type.kind, CaError.BAD_KEY)
    assert_equal(
        String(other_type),
        "the CA key file ca.key is not a PKCS#8 ECDSA P-256 key: the key"
        " is not ECDSA P-256",
    )
    var prefix = String("the CA key file ca.key is not a PKCS#8 ECDSA P-256 key: ")
    var garbage = _refusal(_bytes("not a key"), certificate)
    assert_equal(garbage.kind, CaError.BAD_KEY)
    assert_true(String(garbage).startswith(prefix))
    assert_true(String(garbage) == prefix + garbage.reason)
    assert_true(len(garbage.reason.as_bytes()) > 0)
    var empty = _refusal(List[UInt8](), certificate)
    assert_equal(empty.kind, CaError.BAD_KEY)
    # A key with bytes after it is not one PKCS#8 key.
    var trailing = made.key_pkcs8_der()
    trailing.append(0)
    assert_equal(_refusal(trailing, certificate).kind, CaError.BAD_KEY)


# Proves a certificate that is not a DER certificate is refused with its path
# and komira's reason. Catches a CA loaded from a file that is not a certificate.
def test_a_certificate_that_is_not_der_is_refused() raises:
    var made = _make(NOW)
    var prefix = String(
        "the CA certificate file ca.cert is not a DER certificate: "
    )
    var garbage = _refusal(made.key_pkcs8_der(), _bytes("not a certificate"))
    assert_equal(garbage.kind, CaError.BAD_CERTIFICATE)
    assert_true(String(garbage).startswith(prefix))
    assert_true(String(garbage) == prefix + garbage.reason)
    assert_true(len(garbage.reason.as_bytes()) > 0)
    var empty = _refusal(made.key_pkcs8_der(), List[UInt8]())
    assert_equal(empty.kind, CaError.BAD_CERTIFICATE)


# Proves a CA the signing library failed to make is written "making the CA failed: " and the reason, and equals only the
# same refusal with the same reason.
# Catches a signing failure written as one of the file refusals, or two reasons taken for one.
def test_a_failed_making_of_the_ca_names_its_reason() raises:
    var failed = CaError.signing(String("no entropy"))
    assert_equal(String(failed), "making the CA failed: no entropy")
    assert_true(failed == CaError.signing(String("no entropy")))
    assert_true(failed != CaError.signing(String("no key")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
