# =============================================================================
# test_ssh_cert.mojo -- the CA's keys, an operator's public key and the certificate between them (ssh_cert).
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_cert_tests.rs, each under its Rust name:
# - a_made_key_is_a_private_key_file_that_reads_back_as_the_same_key
# - a_ca_secret_is_one_key_or_two_in_order_and_nothing_else
# - a_private_key_file_is_refused_part_by_part
# - a_key_is_not_made_without_random_bytes
# - the_keys_ssh_keygen_makes_read_with_its_fingerprints
# - a_public_key_the_ca_does_not_sign_is_refused
# - a_certificate_says_exactly_what_it_was_given_and_is_signed_by_the_ca: the signature is verified with komira's `ed25519_verify`.
# - a_certificate_has_a_fresh_nonce_and_needs_random_bytes
# Not ported: a_certificate_equals_the_shared_fixture_for_each_key_type is test_cert_rust_fixture's.
# Differences: `CaKey` has no `Debug`; its text is `write_text` (the test reads `CaKey(<fingerprint>)` from it).
# =============================================================================

from crypto import ed25519_verify
from encoding import base64_decode, base64_encode
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_ssh.ssh_cert import (
    BEGIN,
    END,
    MAX_CA_KEYS,
    CaKey,
    KeyError,
    Reader,
    Spec,
    UserKey,
    fingerprint,
    generate,
    list_of,
    openssh_name,
    parse_secret,
    parse_user_key,
    put_string,
    put_text,
    put_u32,
)
from hostkeeper_coordinator_ssh.ssh_testing import (
    ECDSA_384_KEY,
    ECDSA_KEY,
    ECDSA_PRINT,
    ED25519_KEY,
    ED25519_PRINT,
    RSA_2048_KEY,
    RSA_KEY,
    RSA_PRINT,
    TestRandom,
    blob_of,
    bytes_from,
    line_of,
    read_cert,
)


def _bytes(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for value in values:
        out.append(UInt8(value))
    return out^


def _prefix(bytes: List[UInt8], n: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(n):
        out.append(bytes[i])
    return out^


def _generated(start: Int) raises -> CaKey:
    var random = TestRandom.counting(UInt8(start))
    return generate("test-ca", random).into_key()


def _pem_of(start: Int) raises -> String:
    var random = TestRandom.counting(UInt8(start))
    return generate("test-ca", random).pem.copy()


def _refused_private(text: String) -> Bool:
    try:
        _ = parse_secret(text)
    except why:
        return why == KeyError.BAD_PRIVATE_KEY
    return False


def _refused_public(line: String) -> Bool:
    try:
        _ = parse_user_key(line)
    except why:
        return why == KeyError.BAD_PUBLIC_KEY
    return False


# Proves: a key made here is a private key file of the shape `ssh-keygen` writes (the armor lines, the base64 in lines of 70, the
# magic), that reads back as the same key; its public line is `ssh-ed25519` and the blob, with no comment, and its fingerprint is
# `SHA256:` and 43 characters.
# Catches: a file `ssh-keygen -s` would not read, a key that reads back as another, and a public line that carries the comment.
def test_a_made_key_is_a_private_key_file_that_reads_back_as_the_same_key() raises:
    var random = TestRandom.counting(1)
    var made = generate("test-ca", random)
    var pem = made.pem.copy()
    assert_true(pem.startswith(String(BEGIN) + "\n") and pem.endswith(String(END) + "\n"))
    var lines = pem.split("\n")
    var body = String()
    var count = 0
    for i in range(len(lines)):
        var line = String(lines[i])
        if line.byte_length() == 0 or line.startswith("-----"):
            continue
        assert_true(line.byte_length() <= 70)
        count += 1
        body += line
    assert_true(body.byte_length() > 70 and count > 1)
    var file = base64_decode(body)
    assert_equal(String(unsafe_from_utf8=Span(file)[:14]), "openssh-key-v1")
    var read = parse_secret(pem)
    assert_equal(len(read), 1)
    assert_equal(read[0].public_line(), made.key.public_line())
    assert_equal(read[0].fingerprint(), made.key.fingerprint())
    var line = made.key.public_line()
    assert_equal(len(line.split(" ")), 2)
    assert_true(line.startswith("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5"))
    assert_equal(made.key.fingerprint().byte_length(), 7 + 43)
    assert_equal(made.key.fingerprint(), fingerprint(Span(blob_of(line))))
    assert_equal(made.key.write_text(), "CaKey(" + made.key.fingerprint() + ")")
    assert_true(_generated(2).public_line() != line)


# Proves: a CA secret holds one key, or two with `current` first, one after the other, and takes blank lines between them; no key, a
# third, or any text outside the files is refused.
# Catches: a rotation that reads the keys in the wrong order or ignores a third, and a secret whose trailing text is silently dropped.
def test_a_ca_secret_is_one_key_or_two_in_order_and_nothing_else() raises:
    var one = _pem_of(1)
    var two = _pem_of(50)
    var three = _pem_of(90)
    var both = parse_secret(one + "\n\n" + two + "\n")
    assert_equal(len(both), 2)
    assert_equal(both[0].public_line(), _generated(1).public_line())
    assert_equal(both[1].public_line(), _generated(50).public_line())
    assert_equal(MAX_CA_KEYS, 2)
    assert_true(_refused_private(String()))
    assert_true(_refused_private("\n \n"))
    assert_true(_refused_private(one + two + three))
    assert_true(_refused_private("a note\n" + one))
    assert_true(_refused_private(one + "and then\n"))
    assert_true(_refused_private(one.replace(String(END), "")))
    assert_true(_refused_private(String(BEGIN) + "\n!!!\n" + String(END) + "\n"))


struct _File(Copyable, Movable):
    """The private key file with every part a test may break."""

    var cipher: String
    var kdf: String
    var options: String
    var keys: UInt32
    var check_two: UInt32
    var kind: String
    var public: List[UInt8]
    var header_public: List[UInt8]
    var secret: List[UInt8]
    var padding: List[UInt8]
    var extra: String

    def __init__(out self, seed: Int) raises:
        var key = _generated(seed)
        self.public = key.public()
        self.secret = bytes_from(seed, 32)
        self.secret.extend(self.public.copy())
        self.cipher = "none"
        self.kdf = "none"
        self.options = ""
        self.keys = 1
        self.check_two = 7
        self.kind = "ssh-ed25519"
        self.header_public = self.public.copy()
        self.padding = List[UInt8]()
        self.extra = ""

    def pem(self) -> String:
        var blob = List[UInt8]()
        put_text(blob, "ssh-ed25519")
        put_string(blob, self.header_public)
        var private = List[UInt8]()
        put_u32(private, 7)
        put_u32(private, self.check_two)
        put_text(private, self.kind)
        put_string(private, self.public)
        put_string(private, self.secret)
        put_text(private, "c")
        private.extend(self.padding.copy())
        if len(self.padding) == 0:
            var pad = UInt8(1)
            while len(private) % 8 != 0:
                private.append(pad)
                pad += 1
        var file = list_of("openssh-key-v1")
        file.append(0)
        put_text(file, self.cipher)
        put_text(file, self.kdf)
        put_text(file, self.options)
        put_u32(file, self.keys)
        put_string(file, blob)
        put_string(file, private)
        file.extend(list_of(self.extra))
        return String(BEGIN) + "\n" + base64_encode(Span(file)) + "\n" + String(END) + "\n"


# Proves: a private key file that is not one unencrypted Ed25519 key whose parts agree is refused, each part by itself: the magic, the
# cipher, the kdf, the key count, the check numbers, the key type, the public key and the secret's second half, the padding, and
# bytes after the private part; the well formed file made the same way is accepted.
# Catches: an encrypted key read as a plain one, a file whose public half is another key's, and a damaged file that signs.
def test_a_private_key_file_is_refused_part_by_part() raises:
    var good = _File(3)
    var read = parse_secret(good.pem())
    assert_equal(read[0].public_line(), _generated(3).public_line())
    var other = _File(9)
    var cases = List[_File]()
    var names = List[String]()
    var f = _File(3)
    f.cipher = "aes256-ctr"
    cases.append(f.copy())
    names.append("cipher")
    f = _File(3)
    f.kdf = "bcrypt"
    cases.append(f.copy())
    names.append("kdf")
    f = _File(3)
    f.options = "x"
    cases.append(f.copy())
    names.append("kdf options")
    f = _File(3)
    f.keys = 2
    cases.append(f.copy())
    names.append("two keys")
    f = _File(3)
    f.check_two = 8
    cases.append(f.copy())
    names.append("checks")
    f = _File(3)
    f.kind = "ssh-rsa"
    cases.append(f.copy())
    names.append("type")
    f = _File(3)
    f.secret = _prefix(f.secret, 63)
    cases.append(f.copy())
    names.append("short secret")
    f = _File(3)
    f.secret[40] ^= 1
    cases.append(f.copy())
    names.append("tail")
    f = _File(3)
    f.padding = _bytes(1, 2, 4)
    cases.append(f.copy())
    names.append("padding")
    f = _File(3)
    f.padding = bytes_from(1, 8)
    cases.append(f.copy())
    names.append("long padding")
    f = _File(3)
    f.extra = "x"
    cases.append(f.copy())
    names.append("after")
    f = _File(3)
    f.public = other.public.copy()
    cases.append(f.copy())
    names.append("another public key")
    f = _File(3)
    f.public = other.public.copy()
    f.header_public = other.public.copy()
    f.secret = _prefix(f.secret, 32)
    f.secret.extend(other.public.copy())
    cases.append(f.copy())
    names.append("seed of another key")
    f = _File(3)
    f.header_public = other.public.copy()
    cases.append(f.copy())
    names.append("header public key")
    f = _File(3)
    f.header_public = _prefix(f.public, 31)
    cases.append(f.copy())
    names.append("short header public key")
    for i in range(len(cases)):
        assert_true(_refused_private(cases[i].pem()), names[i])
    var magic = list_of("xpenssh-key-v1")
    var wrong = String(BEGIN) + "\n" + base64_encode(Span(magic)) + "\n" + String(END) + "\n"
    assert_true(_refused_private(wrong))
    var refused = False
    try:
        _ = CaKey(List[UInt8](length=31, fill=0))
    except why:
        refused = why == KeyError.BAD_PRIVATE_KEY
    assert_true(refused)


# Proves: a key that cannot be made without random bytes is refused `CRYPTO`, whichever of the two draws (the seed, the check number)
# fails.
# Catches: a key made from zeros when the system gave nothing.
def test_a_key_is_not_made_without_random_bytes() raises:
    var none = TestRandom.never()
    var refused = False
    try:
        _ = generate("c", none)
    except why:
        refused = why == KeyError.CRYPTO
    assert_true(refused)
    var one_draw = TestRandom.draws(1)
    refused = False
    try:
        _ = generate("c", one_draw)
    except why:
        refused = why == KeyError.CRYPTO
    assert_true(refused)


# Proves: the public key lines `ssh-keygen` writes for Ed25519, ECDSA P-256 and RSA 3072 read, with the fingerprint `ssh-keygen -l`
# printed for each; a trailing comment or none is the same key.
# Catches: a fingerprint that is not OpenSSH's (an audit line that matches no `ssh-keygen -l`).
def test_the_keys_ssh_keygen_makes_read_with_its_fingerprints() raises:
    var lines: List[String] = [String(ED25519_KEY), String(ECDSA_KEY), String(RSA_KEY)]
    var prints: List[String] = [String(ED25519_PRINT), String(ECDSA_PRINT), String(RSA_PRINT)]
    for i in range(3):
        var parsed = parse_user_key(lines[i])
        assert_equal(parsed.fingerprint, prints[i])
        var cut = lines[i].rfind(" ")
        var bare = String(lines[i][byte=:cut])
        var again = parse_user_key(bare)
        assert_true(again.key == parsed.key and again.fingerprint == parsed.fingerprint)
        assert_equal(parsed.key.kind, i)


def rsa_with(e: List[UInt8], n: List[UInt8]) -> String:
    var blob = List[UInt8]()
    put_text(blob, "ssh-rsa")
    put_string(blob, e)
    put_string(blob, n)
    return line_of("ssh-rsa", blob)


# Proves: a public key the CA does not sign is `BAD_PUBLIC_KEY`: a curve other than P-256, an RSA key of 2048 bits, a type the CA does
# not know, a line with options before the type or a second line, a type that is not the blob's, a blob with bytes after the key or
# damaged, an Ed25519 key of the wrong length, an uncompressed point that is not one, and an RSA integer that is negative or not in
# its shortest form; and a line over 4 KiB.
# Catches: a certificate for a weak or malformed key, and a line with options that smuggles `command=` in front of a key.
def test_a_public_key_the_ca_does_not_sign_is_refused() raises:
    var ed = blob_of(String(ED25519_KEY))
    var ec = blob_of(String(ECDSA_KEY))
    var rsa = blob_of(String(RSA_KEY))
    var trailing = ed.copy()
    trailing.append(0)
    var short = List[UInt8]()
    put_text(short, "ssh-ed25519")
    put_string(short, List[UInt8](length=31, fill=1))
    var curve = List[UInt8]()
    put_text(curve, "ecdsa-sha2-nistp256")
    put_text(curve, "nistp384")
    put_string(curve, List[UInt8](length=65, fill=4))
    var compressed = List[UInt8]()
    put_text(compressed, "ecdsa-sha2-nistp256")
    put_text(compressed, "nistp256")
    put_string(compressed, List[UInt8](length=65, fill=2))
    var shorter = List[UInt8]()
    put_text(shorter, "ecdsa-sha2-nistp256")
    put_text(shorter, "nistp256")
    put_string(shorter, List[UInt8](length=33, fill=4))
    var big = _bytes(0x7F)
    big.extend(List[UInt8](length=400, fill=1))
    var negative = _bytes(0x80)
    negative.extend(List[UInt8](length=400, fill=1))
    var padded = _bytes(0, 1)
    padded.extend(List[UInt8](length=400, fill=1))
    var lines = List[String]()
    var names = List[String]()

    var exponent = _bytes(1, 0, 1)
    lines.append(String(ECDSA_384_KEY))
    names.append("p-384")
    lines.append(String(RSA_2048_KEY))
    names.append("rsa 2048")
    lines.append(rsa_with(List[UInt8](), negative))
    names.append("rsa e empty")
    lines.append(rsa_with(exponent, negative))
    names.append("rsa negative")
    lines.append(rsa_with(exponent, padded))
    names.append("rsa padded")
    lines.append(rsa_with(exponent, _prefix(big, 380)))
    names.append("rsa too small")
    lines.append(line_of("ssh-dss", ed))
    names.append("dss")
    lines.append('command="x" ' + String(ED25519_KEY))
    names.append("options")
    lines.append(String(ED25519_KEY) + "\n" + String(ED25519_KEY))
    names.append("two lines")
    lines.append(String(ED25519_KEY) + "\r")
    names.append("cr")
    lines.append(line_of("ssh-ed25519", ec))
    names.append("mismatch")
    lines.append(line_of("ecdsa-sha2-nistp256", ed))
    names.append("type of another")
    lines.append(line_of("ssh-ed25519", trailing))
    names.append("trailing")
    lines.append(line_of("ssh-ed25519", short))
    names.append("short ed")
    lines.append(line_of("ecdsa-sha2-nistp256", curve))
    names.append("curve")
    lines.append(line_of("ecdsa-sha2-nistp256", compressed))
    names.append("compressed")
    lines.append(line_of("ecdsa-sha2-nistp256", shorter))
    names.append("short point")
    lines.append(line_of("ssh-rsa", _prefix(rsa, len(rsa) - 1)))
    names.append("rsa cut")
    var only_type = List[UInt8]()
    put_text(only_type, "ssh-rsa")
    lines.append(line_of("ssh-rsa", only_type))
    names.append("rsa with no exponent")
    lines.append("ssh-ed25519 !!!!")
    names.append("not base64")
    lines.append("ssh-ed25519")
    names.append("no blob")
    lines.append(String())
    names.append("empty")
    lines.append(String(ED25519_KEY) + " " + String("c") * 4096)
    names.append("long")
    for i in range(len(lines)):
        assert_true(_refused_public(lines[i]), names[i])


def _spec(key: UserKey, principal: String) -> Spec:
    return Spec(key.copy(), 0x0102_0304_0506_0708, "alice/16", principal.copy(), 1_800_000_000 - 60, 1_800_003_601)


# Proves: a certificate for each key type is, field by field, what the CA was told: the certificate type of the key, a 32 byte nonce, the
# user's key fields as they were, the serial, type 1 (user), the key id, exactly the one principal, the validity, no critical option,
# the one extension `permit-pty` with no data, nothing reserved, the CA's own public key blob, and an Ed25519 signature that
# verifies over everything before it with the CA's public key.
# Catches: an agent, port, X11 or `user-rc` permission in a certificate, a second principal, a signature over other bytes than the
# certificate's, and an RSA or ECDSA key copied wrong into the certificate.
def test_a_certificate_says_exactly_what_it_was_given_and_is_signed_by_the_ca() raises:
    var ca = _generated(5)
    var lines: List[String] = [String(ED25519_KEY), String(ECDSA_KEY), String(RSA_KEY)]
    var kinds: List[String] = [
        openssh_name("ssh-ed25519-cert-v01"),
        openssh_name("ecdsa-sha2-nistp256-cert-v01"),
        openssh_name("ssh-rsa-cert-v01"),
    ]
    var fields: List[Int] = [1, 2, 2]
    for i in range(3):
        var user = parse_user_key(lines[i])
        var random = TestRandom.counting(200)
        var made = ca.sign_user(_spec(user.key, "hk-host-node-07"), random)
        var cert = read_cert(made, fields[i])
        assert_true(cert.well_formed)
        assert_equal(cert.kind, kinds[i])
        assert_true(made.startswith(kinds[i] + " "))
        assert_equal(cert.nonce, bytes_from(200, 32))
        assert_equal(cert.serial, 0x0102_0304_0506_0708)
        assert_equal(cert.cert_type, 1)
        assert_equal(cert.key_id, "alice/16")
        assert_equal(len(cert.principals), 1)
        assert_equal(cert.principals[0], "hk-host-node-07")
        assert_equal(cert.valid_after, 1_799_999_940)
        assert_equal(cert.valid_before, 1_800_003_601)
        assert_true(len(cert.critical) == 0 and len(cert.reserved) == 0)
        assert_equal(len(cert.extensions), 1)
        assert_equal(cert.extensions[0].name, "permit-pty")
        assert_equal(len(cert.extensions[0].data), 0)
        var original = Reader(blob_of(lines[i]))
        _ = original.string()
        for j in range(fields[i]):
            assert_equal(cert.key[j], original.string().value())
        assert_equal(cert.ca, ca.blob())
        assert_true(ed25519_verify(Span(ca.public()), Span(cert.signed), Span(cert.raw_signature)))
        var wrong = cert.signed.copy()
        wrong[40] ^= 1
        assert_false(ed25519_verify(Span(ca.public()), Span(wrong), Span(cert.raw_signature)))


# Proves: no random bytes, no certificate; and two certificates for one key and one spec differ in their nonce only.
# Catches: a certificate with a fixed nonce, and one signed without the system's randomness.
def test_a_certificate_has_a_fresh_nonce_and_needs_random_bytes() raises:
    var ca = _generated(5)
    var user = parse_user_key(String(ED25519_KEY))
    var none = TestRandom.never()
    var refused = False
    try:
        _ = ca.sign_user(_spec(user.key, "p"), none)
    except why:
        refused = why == KeyError.CRYPTO
    assert_true(refused)
    var first = TestRandom.counting(1)
    var second = TestRandom.counting(2)
    var a = read_cert(ca.sign_user(_spec(user.key, "p"), first), 1)
    var b = read_cert(ca.sign_user(_spec(user.key, "p"), second), 1)
    assert_true(a.nonce != b.nonce)
    assert_equal(a.serial, b.serial)
    assert_equal(a.key_id, b.key_id)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
