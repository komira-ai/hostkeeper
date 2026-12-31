# =============================================================================
# test_tls_pki.mojo -- the certificates the stand-in servers present and the clients present back, held to
# what the CA of `hostkeeper_enrollment` says about them.
# =============================================================================

from std.os import makedirs
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256
from crypto.cert import (
    P256PrivateKey,
    x509_extended_key_usage,
    x509_oid_kp_client_auth,
    x509_oid_kp_server_auth,
    x509_parse_certificate,
    x509_subject_alt_names,
)
from encoding import pem_encode
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fchmod
from libc.path_calls import lstat
from runtime_paths import test_tmpdir

from hostkeeper_enrollment import P256Key

from hostkeeper_testkit.shared_clock import SharedClock
from hostkeeper_testkit.tls_pki import TestPki


def _names(first: String, second: String = "") -> List[String]:
    var out = List[String]()
    out.append(first.copy())
    if second.byte_length() > 0:
        out.append(second.copy())
    return out^


def _scratch(name: String) raises -> String:
    var dir = test_tmpdir() + "/tls_pki_" + name
    makedirs(dir, exist_ok=True)
    return dir^


# Proves the pin is the SHA-256 of the CA certificate's DER, as 64 hex digits, and the PEM is that certificate. Catches
# a pin of the PEM text, or of another certificate.
def test_the_ca_pin_is_the_sha256_of_its_certificate() raises:
    var pki = TestPki()
    var der = pki.ca_der()
    var digest = sha256(Span(der))
    var expected = hex_lower(Span(digest))
    assert_equal(pki.ca_sha256_hex(), expected)
    assert_equal(pki.ca_sha256_hex().byte_length(), 64)
    assert_true(pki.ca_pem().startswith("-----BEGIN CERTIFICATE-----"))


# Proves two PKIs are two unrelated CAs: their certificates and pins differ, and a host certificate of one is not read
# back as a host by the other. Catches a CA key that is the same in every PKI.
def test_two_pkis_are_two_unrelated_cas() raises:
    var one = TestPki()
    var two = TestPki()
    assert_false(one.ca_sha256_hex() == two.ca_sha256_hex())
    var pair = one.host_pair("web-1")
    assert_true(Bool(one.ca.bundle().host_certificate(Span(pair.cert_der))))
    assert_false(Bool(two.ca.bundle().host_certificate(Span(pair.cert_der))))


# Proves a server identity names exactly the DNS names it was asked for, for server authentication alone, under this
# CA, and that its key and PEM go together. Catches a name dropped or added, a certificate for client authentication,
# or a certificate of another CA.
def test_a_server_identity_names_the_dns_names_it_was_asked_for() raises:
    var pki = TestPki()
    var identity = pki.server_identity(_names("localhost", "other.example.com"))
    var cert = x509_parse_certificate(Span(identity.cert_der))
    var alt = x509_subject_alt_names(cert)
    assert_true(Bool(alt))
    assert_equal(len(alt.value().dns_names), 2)
    assert_equal(alt.value().dns_names[0], "localhost")
    assert_equal(alt.value().dns_names[1], "other.example.com")
    var usage = x509_extended_key_usage(cert)
    assert_true(Bool(usage))
    assert_true(usage.value().has(x509_oid_kp_server_auth()))
    assert_false(usage.value().has(x509_oid_kp_client_auth()))
    var ca_der = pki.ca_der()
    var ca = x509_parse_certificate(Span(ca_der))
    assert_equal(len(cert.issuer), len(ca.subject))
    assert_equal(cert.issuer[0].value, ca.subject[0].value)
    assert_true(identity.cert_pem.startswith("-----BEGIN CERTIFICATE-----"))
    assert_true(identity.key_pem.startswith("-----BEGIN PRIVATE KEY-----"))
    var key = P256PrivateKey.from_pem(identity.key_pem)
    assert_true(key.matches_certificate(Span(identity.cert_der)))


# Proves a chained server identity presents its own leaf and then the CA, byte for byte, with the key of that leaf, and
# names the DNS names it was asked for. Catches a chain that leaves out the CA, puts it first, or carries another CA.
def test_a_chained_server_identity_is_its_leaf_then_the_ca() raises:
    var pki = TestPki()
    var identity = pki.server_chain_identity(_names("localhost"))
    var leaf_pem = pem_encode("CERTIFICATE", Span(identity.cert_der))
    assert_equal(identity.cert_pem, leaf_pem + pki.ca_pem())
    var cert = x509_parse_certificate(Span(identity.cert_der))
    var alt = x509_subject_alt_names(cert)
    assert_true(Bool(alt))
    assert_equal(len(alt.value().dns_names), 1)
    assert_equal(alt.value().dns_names[0], "localhost")
    var key = P256PrivateKey.from_pem(identity.key_pem)
    assert_true(key.matches_certificate(Span(identity.cert_der)))


# Proves a server identity of no DNS name is refused. Catches a certificate with no name for a client to check.
def test_a_server_with_no_dns_name_is_refused() raises:
    var pki = TestPki()
    var refused = False
    try:
        _ = pki.server_identity(List[String]())
    except:
        refused = True
    assert_true(refused)


# Proves a host pair is read back by its CA as the host it was made for, for the key of its key file, and that the
# serials and keys of two pairs differ. Catches a certificate for another key or id, and a serial reused.
def test_a_host_pair_is_read_back_by_the_ca_as_the_host() raises:
    var pki = TestPki()
    var first = pki.host_pair("web-1")
    var second = pki.host_pair("web-2")
    var read = pki.ca.bundle().host_certificate(Span(first.cert_der))
    assert_true(Bool(read))
    assert_equal(read.value().host_id.as_str(), "web-1")
    var key = P256PrivateKey.from_pkcs8_der(Span(first.key_pkcs8_der))
    var spki = key.public_key_der()
    assert_true(read.value().key == P256Key.from_spki(Span(spki)))
    var one = x509_parse_certificate(Span(first.cert_der))
    var two = x509_parse_certificate(Span(second.cert_der))
    assert_false(one.serial_number == two.serial_number)
    assert_false(first.key_pkcs8_der == second.key_pkcs8_der)
    var next = pki.issue_serial()
    assert_true(next > 3)


# Proves serials start at 2 (1 is the CA's own, which the CA refuses) and count up by one. Catches a first serial the
# CA refuses.
def test_serials_start_above_the_cas_own_and_count_up() raises:
    var pki = TestPki()
    assert_equal(Int(pki.issue_serial()), 2)
    assert_equal(Int(pki.issue_serial()), 3)


# Proves a pair written to files is read back equal, the CA file holds the CA certificate, and writing again replaces
# the files. Catches a certificate and key written under swapped names, or a replaced pair that keeps the old bytes.
def test_a_pair_written_to_files_is_read_back_equal() raises:
    var dir = _scratch("pair")
    var pki = TestPki()
    var first = pki.host_pair("web-1")
    var files = pki.write_pair(first, dir, "host")
    assert_equal(files.cert_path, dir + "/host-cert.pem")
    assert_equal(files.key_path, dir + "/host-key.pem")
    assert_equal(Path(files.cert_path).read_text(), first.cert_pem)
    assert_equal(Path(files.key_path).read_text(), first.key_pem)
    var second = pki.host_pair("web-2")
    var again = pki.write_pair(second, dir, "host")
    assert_equal(again.cert_path, files.cert_path)
    assert_equal(Path(files.cert_path).read_text(), second.cert_pem)
    assert_equal(Path(files.key_path).read_text(), second.key_pem)
    var ca_path = pki.write_ca(dir, "ca.pem")
    assert_equal(ca_path, dir + "/ca.pem")
    assert_equal(Path(ca_path).read_text(), pki.ca_pem())


# Proves the key file of a pair is private to its owner: mode 0600. Catches a key readable by others.
def test_the_key_file_is_private() raises:
    var dir = _scratch("mode")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var files = pki.write_pair(pair, dir, "host")
    var stat = lstat(files.key_path)
    assert_true(Bool(stat))
    assert_equal(Int(stat.value().mode), 0o600)


# Proves writing a pair over files that already exist, at mode 0644 for the key and 0600 for the certificate, sets the
# modes to 0600 for the key and 0644 for the certificate and writes the new contents. Catches a mode applied only when
# the file is created, which leaves a replaced key file readable by others.
def test_a_pair_written_over_existing_files_sets_their_modes() raises:
    var dir = _scratch("remode")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var cert_path = dir + "/host-cert.pem"
    var key_path = dir + "/host-key.pem"
    var fd_key = openat(at_cwd(), key_path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o644)
    fchmod(fd_key.raw(), 0o644)
    _ = fd_key^
    var fd_cert = openat(at_cwd(), cert_path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
    fchmod(fd_cert.raw(), 0o600)
    _ = fd_cert^
    var before = lstat(key_path)
    assert_true(Bool(before))
    assert_equal(Int(before.value().mode), 0o644)
    _ = pki.write_pair(pair, dir, "host")
    var key_stat = lstat(key_path)
    assert_true(Bool(key_stat))
    assert_equal(Int(key_stat.value().mode), 0o600)
    var cert_stat = lstat(cert_path)
    assert_true(Bool(cert_stat))
    assert_equal(Int(cert_stat.value().mode), 0o644)
    assert_equal(Path(key_path).read_text(), pair.key_pem)
    assert_equal(Path(cert_path).read_text(), pair.cert_pem)


# Proves a pair cannot be written into a directory that is not there: the write raises. Catches a failed write that
# goes unreported.
def test_a_pair_is_refused_a_missing_directory() raises:
    var dir = _scratch("missing")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var refused = False
    try:
        _ = pki.write_pair(pair, dir + "/nowhere", "host")
    except:
        refused = True
    assert_true(refused)
    # A key file that cannot be opened is named by the testkit's own text.
    var blocked = _scratch("blocked")
    makedirs(blocked + "/host-key.pem", exist_ok=True)
    var text = String()
    try:
        _ = pki.write_pair(pair, blocked, "host")
    except e:
        text = String(e)
    var want = "stand-in: the file " + blocked + "/host-key.pem could not be opened"
    assert_true(text.startswith(want))


# Proves an impostor identity is made for client authentication only, names the DNS names asked for, and is signed by
# this CA. Catches an impostor a client would accept as a server.
def test_an_impostor_server_identity_is_client_auth_only() raises:
    var pki = TestPki()
    var identity = pki.impostor_server_identity(_names("localhost"))
    var cert = x509_parse_certificate(Span(identity.cert_der))
    var usage = x509_extended_key_usage(cert)
    assert_true(Bool(usage))
    assert_true(usage.value().has(x509_oid_kp_client_auth()))
    assert_false(usage.value().has(x509_oid_kp_server_auth()))
    var alt = x509_subject_alt_names(cert)
    assert_equal(alt.value().dns_names[0], "localhost")
    var ca_der = pki.ca_der()
    var ca = x509_parse_certificate(Span(ca_der))
    assert_equal(cert.issuer[0].value, ca.subject[0].value)
    var key = P256PrivateKey.from_pem(identity.key_pem)
    assert_true(key.matches_certificate(Span(identity.cert_der)))


# Proves copies of the shared clock read one time, which only `set` and `advance` move, and that a clock made with a
# time reads it. Catches copies that drift apart, or a clock that moves by itself.
def test_the_shared_clock_is_shared_and_moves_only_when_set() raises:
    var clock = SharedClock(at=1_000)
    var copy = clock.copy()
    assert_equal(Int(copy.now_unix()), 1_000)
    clock.set(5_000)
    assert_equal(Int(copy.now_unix()), 5_000)
    copy.advance(30)
    assert_equal(Int(clock.now_unix()), 5_030)
    assert_equal(Int(clock.now_unix()), 5_030)


# Proves a PKI built on a clock reads that clock for its certificates' windows. Catches a PKI that ignores the clock it
# is given.
def test_a_pki_issues_from_the_clock_it_is_given() raises:
    var clock = SharedClock(at=1_900_000_000)
    var pki = TestPki(clock=clock.copy())
    var pair = pki.host_pair("web-1")
    var cert = x509_parse_certificate(Span(pair.cert_der))
    assert_equal(Int(cert.not_before.year), 2030)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
