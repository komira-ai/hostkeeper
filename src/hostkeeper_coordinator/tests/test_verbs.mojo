# =============================================================================
# test_verbs.mojo -- the offline verbs `ssh-ca init`, `ssh-ca sign`, `check-ca enrollment` and `check-ca ssh`: the exit and the text
# each prints.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/tests/verbs.rs
# - a_ca_copy_check_exits_0_for_the_pinned_ca_and_1_for_another
# - an_ssh_ca_copy_check_exits_0_for_a_trusted_key_and_1_for_another
# and of the refusals of crates/hostkeeper-coordinator/src/ca_check_tests.rs that the Rust texts fix. The enrollment CA is the Rust
# crate's fixture (crates/hostkeeper-enrollment/tests/fixtures/ca, staged at `fixtures/ca`); it is copied to a scratch directory at
# mode 0600, where the key file rule of this program asks for it. The SSH keys are made by `ssh-ca init` over a counting random
# source, so every run makes the same keys.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_ssh.ssh_ca import KEY_FILE, SignArgs
from hostkeeper_coordinator_ssh.ssh_cert import parse_secret
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY, TestRandom, scratch, write_bytes, write_file
from hostkeeper_enrollment.bundle import CaBundle
from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.validity import UnixClock

from hostkeeper_coordinator.verbs import (
    check_enrollment,
    check_enrollment_verb,
    check_ssh,
    check_ssh_verb,
    ssh_ca_init_verb,
    ssh_ca_sign_verb,
)

comptime NOW: UInt64 = 1_800_000_000
comptime FIXTURES = "fixtures/ca/"


@fieldwise_init
struct FixedClock(Copyable, Movable, UnixClock):
    """A clock that reads what the test set."""

    var now: UInt64

    def now_unix(self) -> UInt64:
        return self.now


def _read_bytes(path: String) raises -> List[UInt8]:
    with open(path, "r") as file:
        return file.read_bytes()


def _file(path: String) raises -> String:
    with open(path, "r") as file:
        return file.read()


def _fixture(name: String) raises -> List[UInt8]:
    return _read_bytes(String(FIXTURES) + name)


def _pin_of(certificate: List[UInt8]) -> String:
    return CaBundle.of(certificate.copy()).sha256_hex()


def _stage_ca(dir: String, name: String, key: List[UInt8], certificate: List[UInt8]) raises -> String:
    """Writes the key (mode 0600) and the certificate (mode 0644) as `<dir>/<name>.key` and `<name>.key.cert`; answers the key's path."""
    var path = dir + "/" + name + ".key"
    write_bytes(path, key, 0o600)
    write_bytes(path + ".cert", certificate, 0o644)
    return path^


def _another_ca() raises -> Ca[FixedClock]:
    return Ca[FixedClock].make(FixedClock(NOW))


struct Said(Movable):
    """What a verb printed and how it exited."""

    var code: Int
    var printed: String
    var complained: String

    def __init__(out self, code: Int, var out_text: String, var err_text: String):
        self.code = code
        self.printed = out_text^
        self.complained = err_text^


def _enrollment(key: String, certificate: String, pin: String) -> Said:
    var out = String()
    var err = String()
    var code = check_enrollment_verb(key, certificate, pin, out, err)
    return Said(code, out^, err^)


def _ssh(key: String, public: String) -> Said:
    var out = String()
    var err = String()
    var code = check_ssh_verb(key, public, out, err)
    return Said(code, out^, err^)


def _init_ca(dir: String, name: String, start: UInt8) raises -> String:
    """Runs `ssh-ca init --out <dir>/<name>` over a counting random source; answers the key file's path."""
    var out = String()
    var err = String()
    var random = TestRandom.counting(start)
    var code = ssh_ca_init_verb(dir + "/" + name, random, out, err)
    assert_true(code == 0)
    return dir + "/" + name + "/" + String(KEY_FILE)


def _public_line_of(key_file: String) raises -> String:
    return parse_secret(_file(key_file))[0].public_line()


# Proves: a copy of the enrollment CA checked against its own certificate's SHA-256 exits 0 and prints the three lines of the
# report (the key and certificate named, `ca_sha256: <hex>`, the closing line); against another CA's SHA-256 it exits 1, prints
# nothing on stdout and says on stderr what it found and what it was given to pin; the pin is read in either case.
# Catches: `check-ca` not wired to its answer, or a refused copy that still exits 0.
def test_a_ca_copy_check_exits_0_for_the_pinned_ca_and_1_for_another() raises:
    var dir = scratch("verbs_check_ca")
    var certificate = _fixture("ca.cert")
    var key = _stage_ca(dir, "ca", _fixture("ca.key"), certificate)
    var pin = _pin_of(certificate)
    var other = _pin_of(_another_ca().bundle().certificate_der())
    var good = _enrollment(key, key + ".cert", pin)
    assert_equal(good.code, 0)
    assert_equal(good.complained, "")
    assert_equal(
        good.printed,
        "the key "
        + key
        + " is the key of the certificate "
        + key
        + ".cert\nca_sha256: "
        + pin
        + "\nthe certificate is the one --ca-sha256 pins\n",
    )
    var upper = _enrollment(key, key + ".cert", pin.upper())
    assert_equal(upper.code, 0)
    var refused = _enrollment(key, key + ".cert", other)
    assert_equal(refused.code, 1)
    assert_equal(refused.printed, "")
    assert_equal(
        refused.complained,
        "hostkeeper-coordinator: the certificate's SHA-256 is "
        + pin
        + ", not the --ca-sha256 the daemons pin, "
        + other
        + "\n",
    )


# Proves: a pin that is not 64 hex digits is refused before any file is read, with the Rust text; a key file open to others is
# refused naming `--key-file`; a certificate file that is not there is refused as not made; a certificate that is not DER is
# refused naming the file; a certificate of another key is refused naming the certificate.
# Catches: a copy of a CA whose key and certificate are not a pair passing the check.
def test_an_enrollment_copy_that_is_not_one_ca_is_refused_with_the_reason() raises:
    var dir = scratch("verbs_check_ca_refused")
    var certificate = _fixture("ca.cert")
    var key = _stage_ca(dir, "ca", _fixture("ca.key"), certificate)
    var pin = _pin_of(certificate)
    var bads = List[String]()
    bads.append(String(""))
    bads.append(String("abc"))
    bads.append(String("zz") * 32)
    bads.append(pin + "0")
    for i in range(len(bads)):
        var said = _enrollment(key, key + ".cert", bads[i])
        assert_equal(said.code, 1)
        assert_equal(said.complained, "hostkeeper-coordinator: --ca-sha256: not a SHA-256 of 64 hex digits\n")
    var loose = dir + "/loose.key"
    write_bytes(loose, _fixture("ca.key"), 0o644)
    var open_key = _enrollment(loose, key + ".cert", pin)
    assert_equal(open_key.code, 1)
    assert_equal(open_key.complained, "hostkeeper-coordinator: --key-file: its mode must be 0600 or 0400\n")
    var absent = _enrollment(key, dir + "/none.cert", pin)
    assert_equal(absent.code, 1)
    assert_equal(absent.complained, "hostkeeper-coordinator: " + dir + "/none.cert does not exist; make the CA first\n")
    var junk = dir + "/junk.cert"
    write_bytes(junk, [UInt8(1), UInt8(2), UInt8(3)], 0o644)
    var not_der = _enrollment(key, junk, pin)
    assert_equal(not_der.code, 1)
    assert_true(
        not_der.complained.startswith("hostkeeper-coordinator: the CA certificate file " + junk + " is not a DER certificate: ")
    )
    var foreign = _another_ca()
    var foreign_cert = dir + "/foreign.cert"
    write_bytes(foreign_cert, foreign.bundle().certificate_der(), 0o644)
    var not_of_key = _enrollment(key, foreign_cert, _pin_of(foreign.bundle().certificate_der()))
    assert_equal(not_of_key.code, 1)
    assert_equal(
        not_of_key.complained,
        "hostkeeper-coordinator: the CA certificate "
        + foreign_cert
        + " does not carry the CA key's public key\n",
    )


# Proves: `check_enrollment` answers the report lines and raises the text of a refusal, for a caller that prints neither.
def test_check_enrollment_answers_its_lines_and_raises_its_reason() raises:
    var dir = scratch("verbs_check_ca_lines")
    var certificate = _fixture("ca.cert")
    var key = _stage_ca(dir, "ca", _fixture("ca.key"), certificate)
    var lines = check_enrollment(key, key + ".cert", _pin_of(certificate))
    assert_equal(len(lines), 3)
    assert_equal(lines[1], "ca_sha256: " + _pin_of(certificate))
    var refused = False
    try:
        _ = check_enrollment(key, key + ".cert", String("0") * 64)
    except why:
        refused = String(why).startswith("the certificate's SHA-256 is ")
    assert_true(refused)


# Proves: a key `ssh-ca init` made, checked against a hosts' file holding its line, exits 0 and prints its fingerprint and the
# closing line; checked against a file holding another CA's line only, it exits 1 naming the key's fingerprint; a file of the
# fleet's and another line trusts the key.
# Catches: `check-ca ssh` or its flags not wired to the program, or an untrusted key that still exits 0.
def test_an_ssh_ca_copy_check_exits_0_for_a_trusted_key_and_1_for_another() raises:
    var dir = scratch("verbs_check_ssh")
    var fleet = _init_ca(dir, "fleet", 1)
    var other = _init_ca(dir, "other", 100)
    var public = dir + "/user_ca.pub"
    var fingerprint = parse_secret(_file(fleet))[0].fingerprint()
    write_file(public, _public_line_of(fleet) + "\n", 0o644)
    var good = _ssh(fleet, public)
    assert_equal(good.code, 0)
    assert_equal(good.complained, "")
    assert_equal(good.printed, "fingerprint: " + fingerprint + "\nevery key of " + fleet + " is a line of " + public + "\n")
    write_file(public, _public_line_of(other) + "\n", 0o644)
    var refused = _ssh(fleet, public)
    assert_equal(refused.code, 1)
    assert_equal(refused.printed, "")
    assert_equal(refused.complained, "hostkeeper-coordinator: the key " + fingerprint + " is not a line of --public-file\n")
    write_file(public, _public_line_of(other) + "\n" + _public_line_of(fleet) + " some comment\n", 0o644)
    assert_equal(_ssh(fleet, public).code, 0)


# Proves: a key file that holds two keys (a rotation) is trusted only when every key is a line of the public file: each is
# printed, and the first that is not trusted is the one named.
# Catches: a rotation whose next key the hosts do not trust passing the check.
def test_a_key_file_of_two_keys_is_trusted_only_when_both_are() raises:
    var dir = scratch("verbs_check_ssh_two")
    var first = _init_ca(dir, "first", 1)
    var second = _init_ca(dir, "second", 100)
    var both = dir + "/both"
    write_file(both, _file(first) + _file(second), 0o600)
    var keys = parse_secret(_file(both))
    assert_equal(len(keys), 2)
    var public = dir + "/user_ca.pub"
    write_file(public, _public_line_of(first) + "\n", 0o644)
    var refused = _ssh(both, public)
    assert_equal(refused.code, 1)
    assert_equal(
        refused.complained, "hostkeeper-coordinator: the key " + keys[1].fingerprint() + " is not a line of --public-file\n"
    )
    write_file(public, "# the hosts' CAs\n\n" + _public_line_of(second) + "\n" + _public_line_of(first) + "\n", 0o644)
    var good = _ssh(both, public)
    assert_equal(good.code, 0)
    assert_equal(
        good.printed,
        "fingerprint: "
        + keys[0].fingerprint()
        + "\nfingerprint: "
        + keys[1].fingerprint()
        + "\nevery key of "
        + both
        + " is a line of "
        + public
        + "\n",
    )


# Proves: `check-ca ssh` refuses, with the Rust text, a key file open to others, one that is not a key, one above two keys'
# size, a public file that is missing, too long, empty of keys (blank lines and comments only) or with a line that is not a
# key (named by its line number, counting the blank and comment lines).
def test_an_ssh_check_names_what_it_could_not_read() raises:
    var dir = scratch("verbs_check_ssh_refused")
    var fleet = _init_ca(dir, "fleet", 1)
    var public = dir + "/user_ca.pub"
    write_file(public, _public_line_of(fleet) + "\n", 0o644)
    var loose = dir + "/loose"
    write_file(loose, _file(fleet), 0o644)
    var open_key = _ssh(loose, public)
    assert_equal(open_key.code, 1)
    assert_equal(open_key.complained, "hostkeeper-coordinator: --key-file: its mode must be 0600 or 0400\n")
    var junk = dir + "/junk"
    write_file(junk, "not a key", 0o600)
    var not_a_key = _ssh(junk, public)
    assert_equal(not_a_key.code, 1)
    assert_equal(not_a_key.complained, "hostkeeper-coordinator: --key-file: not an unencrypted Ed25519 OpenSSH private key\n")
    var big = dir + "/big"
    write_file(big, String("#") * (16 * 1024 + 2), 0o600)
    var too_large = _ssh(big, public)
    assert_equal(too_large.complained, "hostkeeper-coordinator: --key-file: larger than 16384 bytes\n")
    var missing = _ssh(fleet, dir + "/none.pub")
    assert_equal(missing.code, 1)
    assert_equal(
        missing.complained,
        "hostkeeper-coordinator: --public-file: " + dir + "/none.pub: No such file or directory (os error 2)\n",
    )
    var long = dir + "/long.pub"
    write_file(long, String("#") * (8 * 1024 + 1), 0o644)
    assert_equal(
        _ssh(fleet, long).complained, "hostkeeper-coordinator: --public-file: " + long + ": too long for a public key file\n"
    )
    var none = dir + "/empty.pub"
    write_file(none, "# nothing\n\n   \n", 0o644)
    assert_equal(_ssh(fleet, none).complained, "hostkeeper-coordinator: --public-file: holds no public key\n")
    var broken = dir + "/broken.pub"
    write_file(broken, "# one\n\nssh-ed25519 AAAA\n", 0o644)
    assert_equal(
        _ssh(fleet, broken).complained,
        "hostkeeper-coordinator: --public-file: line 3: not a public key of a type the CA signs\n",
    )
    var refused = False
    try:
        _ = check_ssh(fleet, broken)
    except why:
        refused = String(why) == "--public-file: line 3: not a public key of a type the CA signs"
    assert_true(refused)


# Proves: `ssh-ca init` prints the three lines of the key it made on stdout and exits 0; a second run into the same directory
# exits 1 naming the key file on stderr and prints nothing on stdout; with no random bytes it exits 1 with the Rust text.
def test_ssh_ca_init_prints_its_report_and_a_second_run_is_refused() raises:
    var dir = scratch("verbs_ssh_ca_init")
    var out = String()
    var err = String()
    var random = TestRandom.counting(1)
    var code = ssh_ca_init_verb(dir + "/ca", random, out, err)
    var key = dir + "/ca/" + String(KEY_FILE)
    var keys = parse_secret(_file(key))
    assert_equal(code, 0)
    assert_equal(err, "")
    assert_equal(
        out,
        "wrote the private key "
        + key
        + "\npublic key: "
        + keys[0].public_line()
        + " hostkeeper-ssh-user-ca\nfingerprint: "
        + keys[0].fingerprint()
        + "\n",
    )
    var again_out = String()
    var again_err = String()
    assert_equal(ssh_ca_init_verb(dir + "/ca", random, again_out, again_err), 1)
    assert_equal(again_out, "")
    assert_true(again_err.startswith("hostkeeper-coordinator: " + key + ": "))
    assert_true(again_err.endswith("\n"))
    var silent_out = String()
    var silent_err = String()
    var never = TestRandom.never()
    assert_equal(ssh_ca_init_verb(dir + "/silent", never, silent_out, silent_err), 1)
    assert_equal(silent_err, "hostkeeper-coordinator: the system gave no random bytes\n")


# Proves: `ssh-ca sign` prints one line, the certificate, and exits 0; a host id that is not one exits 1 with the Rust text on
# stderr and nothing on stdout; the certificate names the host.
def test_ssh_ca_sign_prints_the_certificate_and_refuses_a_bad_host() raises:
    var dir = scratch("verbs_ssh_ca_sign")
    var key = _init_ca(dir, "ca", 1)
    var public = dir + "/alice_key"
    write_file(public, String(ED25519_KEY) + "\n", 0o644)
    var args = SignArgs(key, public, "nuc", "carol", 600)
    var out = String()
    var err = String()
    var random = TestRandom.counting(1)
    assert_equal(ssh_ca_sign_verb(args, NOW, random, out, err), 0)
    assert_equal(err, "")
    assert_true(out.startswith("ssh-ed25519-cert-v01" + chr(64) + "openssh" + ".com "))
    assert_true(out.endswith("\n"))
    assert_equal(len(out.split("\n")), 2)
    var bad = SignArgs(key, public, "Node_7", "carol", 600)
    var bad_out = String()
    var bad_err = String()
    assert_equal(ssh_ca_sign_verb(bad, NOW, random, bad_out, bad_err), 1)
    assert_equal(bad_out, "")
    assert_true(bad_err.startswith("hostkeeper-coordinator: --host-id: "))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
