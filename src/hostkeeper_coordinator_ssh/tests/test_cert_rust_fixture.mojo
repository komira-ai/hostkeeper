# =============================================================================
# test_cert_rust_fixture.mojo -- a certificate equals the Rust one for the same inputs.
# =============================================================================
#
# Reads crates/hostkeeper-coordinator/tests/fixtures/ssh_cert (staged as fixtures/ssh_cert by `test_data` in BUCK): the public key
# line of the test CA (its private key is derived from counting bytes by each test and committed nowhere), an operator's public
# key of each type, the inputs (serial, operator, host, time, ttl, nonce) and the certificate line (without its leading type name: see the README)
# the Rust coordinator writes for each. The Rust test `a_certificate_equals_the_shared_fixture_for_each_key_type` (in
# crates/hostkeeper-coordinator/src/ssh_cert_tests.rs) holds the same files to what the Rust code writes; this one holds this package's
# CA key file writer, its reader and its signer to them, byte for byte (design rule B8: each coordinator reads what the other wrote).
#
# Rust tests ported: a_certificate_equals_the_shared_fixture_for_each_key_type, as
# test_a_certificate_equals_the_rust_one_for_the_same_inputs (all three types in one) and one test per key type.
# Not ported: none of this file's Rust test is left out.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_ssh.ssh_cert import CaKey, Spec, generate, parse_secret, parse_user_key
from hostkeeper_coordinator_ssh.ssh_sign import principal
from hostkeeper_coordinator_ssh.ssh_testing import TestRandom
from encoding import hex_decode

comptime DIR: StaticString = "fixtures/ssh_cert/"


def _file(name: String) raises -> String:
    with open(String(DIR) + name, "r") as file:
        return file.read()


def _input(name: String) raises -> String:
    var inputs = _file("inputs.txt").split("\n")
    for i in range(len(inputs)):
        var line = String(inputs[i])
        var prefix = name + "="
        if line.startswith(prefix):
            return String(line[byte = prefix.byte_length() :])
    raise Error("inputs.txt has no " + name)


def _ca() raises -> CaKey:
    """The test CA, read back from the private key file this package writes for the counting random source."""
    var random = TestRandom.counting(1)
    var keys = parse_secret(generate("hostkeeper-ssh-user-ca", random).pem)
    assert_equal(len(keys), 1)
    return keys.pop()


def _made(public_file: String) raises -> String:
    """The certificate the CA signs for the public key file, without its leading type name (as the fixture stores it)."""
    var ca = _ca()
    var operator = _input("operator")
    var serial = UInt64(Int(_input("serial")))
    var issued = UInt64(Int(_input("issued_unix")))
    var ttl = UInt64(Int(_input("ttl_secs")))
    var parsed = parse_user_key(String(_file(public_file).strip()))
    var spec = Spec(
        parsed.key.copy(),
        serial,
        operator + "/" + String(serial),
        principal(_input("host_id")),
        issued - 60,
        issued + ttl + 1,
    )
    var nonce = hex_decode(_input("nonce_hex"))
    var line = ca.sign_user_with(spec, nonce)
    var cut = line.find(" ")
    assert_true(Bool(cut))
    assert_equal(String(line[byte = 0 : cut.value()]), parsed.key.cert_type())
    return String(line[byte = cut.value() + 1 :]) + "\n"


# Proves: the CA key this package draws from the counting random source, read back from the private key file it writes for it, has
# the public line the Rust CA key drawn from the same bytes has (the fixture's `ssh_user_ca.pub`), and the key made and the key read
# back are one key.
# Catches: a key drawn from other bytes than the Rust draws, or a private key file whose reader gives back another key.
def test_the_ca_key_file_equals_the_rust_one_for_the_same_random_bytes() raises:
    var random = TestRandom.counting(1)
    var made = generate("hostkeeper-ssh-user-ca", random)
    assert_equal(made.key.public_line() + "\n", _file("ssh_user_ca.pub"))
    assert_equal(made.key.public_line(), _ca().public_line())
    assert_equal(made.key.fingerprint(), "SHA256:eVkCKHnc5RjanBduU2vmOecbFl3M9wOgHdk24INJytY")


# Proves: the certificate for an Ed25519 operator key, from the fixture's inputs, is the fixture's, byte for byte.
# Catches: a certificate that differs from the Rust one in any field, the nonce, the validity or the signature.
def test_an_ed25519_certificate_equals_the_rust_one() raises:
    assert_equal(_made("operator_ed25519.pub"), _file("expected_ed25519.cert"))


# Proves: the same for an ECDSA P-256 key (the point as `ssh-keygen` writes it after the curve name).
# Catches: a key field order or a curve name the Rust does not write.
def test_an_ecdsa_certificate_equals_the_rust_one() raises:
    assert_equal(_made("operator_ecdsa.pub"), _file("expected_ecdsa.cert"))


# Proves: the same for an RSA key of 3072 bits (the exponent first, then the modulus, each as an mpint).
# Catches: an RSA key written as the modulus first, or with a missing sign byte.
def test_an_rsa_certificate_equals_the_rust_one() raises:
    assert_equal(_made("operator_rsa.pub"), _file("expected_rsa.cert"))


# Proves: the three certificates, from the same inputs, are the three of the fixture.
# Catches: any one of them differing, named by the test above it.
def test_a_certificate_equals_the_rust_one_for_the_same_inputs() raises:
    assert_equal(_made("operator_ed25519.pub"), _file("expected_ed25519.cert"))
    assert_equal(_made("operator_ecdsa.pub"), _file("expected_ecdsa.cert"))
    assert_equal(_made("operator_rsa.pub"), _file("expected_rsa.cert"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
