# =============================================================================
# test_ssh_ca.mojo -- `ssh-ca init` and `ssh-ca sign` (ssh_ca): the key file the first writes and the certificate the second prints.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_ca_tests.rs, each under its Rust name:
# - init_writes_the_private_key_to_a_file_and_prints_only_the_public_key
# - init_never_replaces_a_key_and_names_what_it_could_not_write: the reasons after the path are the operating system's words as this
#   package reads them; the test holds the path and the kind of the error.
# - sign_prints_the_certificate_the_ca_file_signs_for_the_one_host
# - sign_refuses_what_it_should_not_sign_with_the_reason
# Not ported: none. The random source of the Rust tests is `os_random()`; here every test gives the counting source, so the keys and
# nonces are the same every run.
# =============================================================================

from crypto import ed25519_verify
from std.os import stat
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_ssh.ssh_ca import (
    KEY_FILE,
    OFFLINE_SERIALS,
    SignArgs,
    SshCaError,
    ssh_ca_init,
    ssh_ca_sign,
)
from hostkeeper_coordinator_ssh.ssh_cert import parse_secret
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY, TestRandom, read_cert, scratch, write_bytes, write_file

comptime NOW: UInt64 = 1_800_000_000


def _mode(path: String) raises -> Int:
    return Int(stat(path).st_mode) & 0o777


def _file(path: String) raises -> String:
    with open(path, "r") as file:
        return file.read()


def _init(into: String) raises SshCaError -> List[String]:
    var random = TestRandom.counting(1)
    return ssh_ca_init(into, random)


def _args(dir: String, host: String, operator: String) raises -> SignArgs:
    var out = dir + "/ca"
    _ = _init(out)
    var public = dir + "/alice_key"
    write_file(public, String(ED25519_KEY) + "\n", 0o644)
    return SignArgs(out + "/" + String(KEY_FILE), public, host.copy(), operator.copy(), 600)


def _signs(args: SignArgs, mut random: TestRandom) -> Optional[SshCaError]:
    try:
        _ = ssh_ca_sign(args, NOW, random)
    except why:
        return Optional[SshCaError](why^)
    return Optional[SshCaError]()


# Proves: `init` makes the directory (mode 0700) and the key file in it (mode 0600), and prints the public key line and its
# fingerprint, which are the key file's: reading the file back gives the same public key; what it prints holds none of the private key
# file's text.
# Catches: a private key that is readable by others, and one that is printed.
def test_init_writes_the_private_key_to_a_file_and_prints_only_the_public_key() raises:
    var dir = scratch("ca_init")
    var out = dir + "/ca"
    var report = _init(out)
    var file = out + "/" + String(KEY_FILE)
    assert_equal(_mode(out), 0o700)
    assert_equal(_mode(file), 0o600)
    var text = _file(file)
    var keys = parse_secret(text)
    assert_equal(len(report), 3)
    assert_equal(report[0], "wrote the private key " + file)
    assert_equal(report[1], "public key: " + keys[0].public_line() + " hostkeeper-ssh-user-ca")
    assert_equal(report[2], "fingerprint: " + keys[0].fingerprint())
    var body = String()
    var lines = text.split("\n")
    for i in range(len(lines)):
        if not String(lines[i]).startswith("-----"):
            body += String(lines[i])
    for i in range(len(report)):
        assert_true(String(body[byte=:40]) not in report[i])


# Proves: a directory named with a slash at its end is made, with the directories above it that are missing, and the key file is in it.
# Catches: a path joined with two slashes or a parent that is not made.
def test_init_makes_the_directories_above_a_path_that_ends_in_a_slash() raises:
    var dir = scratch("ca_init_deep")
    var report = _init(dir + "/one/two/")
    assert_equal(report[0], "wrote the private key " + dir + "/one/two/" + String(KEY_FILE))
    assert_equal(_mode(dir + "/one"), 0o700)
    assert_equal(_mode(dir + "/one/two"), 0o700)
    assert_true(exists(dir + "/one/two/" + String(KEY_FILE)))


# Proves: `init` never replaces a key that is there: a second run into the same directory is refused naming the file, and the first
# key is as it was; a directory that cannot be made is refused naming it; and without random bytes no key file is made.
# Catches: a re-run that replaces the CA key, so every host trusts a key that no longer signs.
def test_init_never_replaces_a_key_and_names_what_it_could_not_write() raises:
    var dir = scratch("ca_init_twice")
    var out = dir + "/ca"
    _ = _init(out)
    var key = out + "/" + String(KEY_FILE)
    var before = _file(key)
    var refused = False
    try:
        _ = _init(out)
    except again:
        refused = again.kind == SshCaError.WRITE and String(again).startswith(key + ": ")
    assert_true(refused)
    assert_equal(_file(key), before)
    var blocker = dir + "/a-file"
    write_file(blocker, "x", 0o644)
    refused = False
    try:
        _ = _init(blocker + "/ca")
    except blocked:
        refused = blocked.kind == SshCaError.WRITE and String(blocked).startswith(blocker + "/ca: ")
    assert_true(refused)
    var silent = dir + "/silent"
    var never = TestRandom.never()
    refused = False
    try:
        _ = ssh_ca_init(silent, never)
    except why:
        refused = why == SshCaError(SshCaError.RANDOM, String("the system gave no random bytes"))
    assert_true(refused)
    assert_true(not exists(silent + "/" + String(KEY_FILE)))


# Proves: `sign` prints one line, the certificate: the one principal `hk-host-<host id>`, the key id `<operator>/<serial>` with a
# serial in the high half of the numbers (where the coordinator's sequence does not come), valid from a minute before now to the TTL
# after it, signed by the key of the file (verified with its public key); and nothing else.
# Catches: an offline certificate that the coordinator's serials could collide with, and one that is signed by another key than the
# file's.
def test_sign_prints_the_certificate_the_ca_file_signs_for_the_one_host() raises:
    var dir = scratch("ca_sign")
    var args = _args(dir, "nuc", "carol")
    var key = parse_secret(_file(args.ca_key_file))[0].public()
    var random = TestRandom.counting(1)
    var report = ssh_ca_sign(args, NOW, random)
    assert_equal(len(report), 1)
    var cert = read_cert(report[0], 1)
    assert_true(cert.well_formed)
    assert_equal(len(cert.principals), 1)
    assert_equal(cert.principals[0], "hk-host-nuc")
    assert_true(cert.serial >= OFFLINE_SERIALS)
    assert_equal(cert.key_id, "carol/" + String(cert.serial))
    assert_equal(cert.valid_after, NOW - 60)
    assert_equal(cert.valid_before, NOW + 601)
    assert_equal(len(cert.ca), 51)
    assert_true(ed25519_verify(Span(key), Span(cert.signed), Span(cert.raw_signature)))


# Proves: `sign` refuses, naming the flag, a CA key file that others can read, one that is not a key, a public key file that is
# missing, too long or not a key the CA signs, a host id or an operator that is not one, and a system with no random bytes at either
# of the two places it draws them; and prints nothing then.
# Also: a CA key file of bytes that are not UTF-8 is refused as not a key (the Rust decodes it lossily and refuses it the same way).
# Catches: a CA key read from a file anyone can read, and a certificate for a name the coordinator's own rules would refuse.
def test_sign_refuses_what_it_should_not_sign_with_the_reason() raises:
    var dir = scratch("ca_sign_refused")
    var good = _args(dir, "nuc", "carol")
    var random = TestRandom.counting(1)
    var loose = SignArgs(dir + "/open_key", good.public_key_file, good.host_id, good.operator, 600)
    write_file(loose.ca_key_file, _file(good.ca_key_file), 0o644)
    var refused = _signs(loose, random)
    assert_true(refused and refused.value().kind == SshCaError.SECRET)
    var junk = dir + "/junk"
    write_file(junk, "not a key", 0o600)
    var junk_args = SignArgs(junk, good.public_key_file, good.host_id, good.operator, 600)
    refused = _signs(junk_args, random)
    assert_true(refused and refused.value().kind == SshCaError.CA_KEY)
    assert_equal(refused.value().text, "--ca-key-file: not an unencrypted Ed25519 OpenSSH private key")
    var not_text = dir + "/not_text"
    write_bytes(not_text, [UInt8(0xFF), UInt8(0xFE), UInt8(0x0A)], 0o600)
    var not_text_args = SignArgs(not_text, good.public_key_file, good.host_id, good.operator, 600)
    refused = _signs(not_text_args, random)
    assert_true(refused and refused.value().kind == SshCaError.CA_KEY)
    assert_equal(refused.value().text, "--ca-key-file: not an unencrypted Ed25519 OpenSSH private key")
    var bad = SignArgs(good.ca_key_file, good.public_key_file, "Node_7", good.operator, 600)
    refused = _signs(bad, random)
    assert_true(refused and refused.value().kind == SshCaError.HOST_ID)
    bad = SignArgs(good.ca_key_file, good.public_key_file, good.host_id, "Carol", 600)
    refused = _signs(bad, random)
    assert_true(refused and refused.value().kind == SshCaError.OPERATOR)
    assert_equal(refused.value().text, "--operator: not a token name")
    bad = SignArgs(good.ca_key_file, dir + "/missing_key", good.host_id, good.operator, 600)
    refused = _signs(bad, random)
    assert_true(refused and refused.value().kind == SshCaError.READ)
    assert_true(refused.value().text.startswith(dir + "/missing_key: "))
    var long = dir + "/long_key"
    write_file(long, String("#") * (8 * 1024 + 1), 0o644)
    bad = SignArgs(good.ca_key_file, long, good.host_id, good.operator, 600)
    refused = _signs(bad, random)
    assert_true(refused and refused.value().kind == SshCaError.READ)
    assert_equal(refused.value().text, long + ": too long for a public key")
    write_file(long, "ssh-ed25519 AAAA\n", 0o644)
    refused = _signs(bad, random)
    assert_true(refused and refused.value().kind == SshCaError.PUBLIC_KEY)
    assert_equal(refused.value().text, "--public-key-file: not a public key of a type the CA signs")
    bad = SignArgs(good.ca_key_file, dir, good.host_id, good.operator, 600)
    refused = _signs(bad, random)
    assert_true(refused and refused.value().kind == SshCaError.READ)
    assert_true(refused.value().text.startswith(dir + ": "))
    var none = TestRandom.never()
    refused = _signs(good, none)
    assert_true(refused and refused.value().kind == SshCaError.RANDOM)
    var one = TestRandom.draws(1)
    refused = _signs(good, one)
    assert_true(refused and refused.value().kind == SshCaError.RANDOM)
    var two = TestRandom.draws(2)
    assert_true(not _signs(good, two))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
