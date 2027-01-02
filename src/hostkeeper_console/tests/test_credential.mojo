# =============================================================================
# test_credential.mojo -- the BMC credential file: a secret file whose text no error and no printed value holds (credential.mojo).
# =============================================================================
#
# Ports (crates/hostkeeper-console/src/credential_tests.rs): the_credential_formats_redacted,
# a_credential_that_breaks_a_rule_is_refused_with_none_of_its_text, the_credential_is_read_only_from_a_secret_file.
#
# Differences from the Rust: there is no pretty `Debug` apart from the plain one; the redacted text is what `String(credential)`
# and `repr(credential)` print.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_console.credential import BmcCredential, CredentialError, FLAG, MAX_FILE_BYTES
from hostkeeper_console.read_error import ReadError
from hostkeeper_console.testing_files import Scratch

comptime PASSWORD = "Zq9 secret-pass#2026"
comptime USER = "hk-console"


def _text(user: String, password: String) -> String:
    return String('user = "', user, '"\npassword = "', password, '"\n')


def _repeat(c: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += c
    return out^


def _refused(text: String) -> String:
    try:
        _ = BmcCredential.parse(text)
    except e:
        return String(e)
    return String("<accepted>")


def _refused_read(path: String) -> CredentialError:
    try:
        _ = BmcCredential.read(path)
    except e:
        return e^
    return CredentialError(CredentialError.PARSE, String("<read>"))


# Proves: the credential prints as exactly `BmcCredential { user: <redacted>, password: <redacted> }`, as text and as repr, and the
# user and password are what the file holds.
# Catches: a printed form that shows the user or the password (into a log line or an error), and a credential read as other text
# than the file's.
def test_the_credential_formats_redacted() raises:
    var credential = BmcCredential.parse(_text(USER, PASSWORD))
    assert_equal(String(credential), "BmcCredential { user: <redacted>, password: <redacted> }")
    assert_equal(repr(credential), "BmcCredential { user: <redacted>, password: <redacted> }")
    assert_equal(credential.user(), USER)
    assert_equal(credential.password(), PASSWORD)


# Proves: a credential text that breaks a rule is refused with exactly the error text of its rule, which holds none of the file: a
# user or password that is empty, too long or not printable ASCII (a space in the user), a missing or unknown key, a value that is
# not a string, and text that is not TOML; a user of 16 bytes and a password of 20 are taken.
# Catches: a password quoted in an error (a TOML parser's text quotes the line it fails on), a user IPMI would cut, and a file with
# an extra key read without a word.
def test_a_credential_that_breaks_a_rule_is_refused_with_none_of_its_text() raises:
    _ = BmcCredential.parse(_text(_repeat("u", 16), _repeat("p", 20)))
    var user = String("--console-bmc-credential-file: user must be 1 to 16 bytes of printable ASCII with no space")
    var password = String("--console-bmc-credential-file: password must be 1 to 20 bytes of printable ASCII")
    var parse = String("--console-bmc-credential-file: it is not TOML of exactly user and password")
    var texts = List[String]()
    var wanted = List[String]()
    texts.append(_text("", PASSWORD))
    wanted.append(user)
    texts.append(_text(_repeat("u", 17), PASSWORD))
    wanted.append(user)
    texts.append(_text("hk console", PASSWORD))
    wanted.append(user)
    texts.append(_text("hk\\tconsole", PASSWORD))
    wanted.append(user)
    texts.append(_text(String("h", chr(0xE9)), PASSWORD))
    wanted.append(user)
    texts.append(_text(USER, ""))
    wanted.append(password)
    texts.append(_text(USER, _repeat("p", 21)))
    wanted.append(password)
    texts.append(_text(USER, "Zq9\\u0007secret"))
    wanted.append(password)
    texts.append(String('user = "', USER, '"\n'))
    wanted.append(parse)
    texts.append(String('password = "', PASSWORD, '"\n'))
    wanted.append(parse)
    texts.append(String(_text(USER, PASSWORD), 'host = "bmc"\n'))
    wanted.append(parse)
    texts.append(String('user = "', USER, '"\npassword = 20262026\n'))
    wanted.append(parse)
    texts.append(String('user = "', USER, '"\npassword = "', PASSWORD))
    wanted.append(parse)
    texts.append(String('user = "', USER, '"\nuser = "again"\n'))
    wanted.append(parse)
    texts.append(String("user = 5\npassword = 'x'\n"))
    wanted.append(parse)
    for i in range(len(texts)):
        assert_equal(_refused(texts[i]), wanted[i], texts[i])


# Proves: the credential is read from a secret file of mode 0600 or 0400; a file of mode 0644, a directory, a file over the cap and
# one that is not UTF-8 are refused, each naming the flag and holding neither the password nor the path.
# Catches: the shared BMC password read from a file other users can read, and a refusal that prints the password or where the file
# is.
def test_the_credential_is_read_only_from_a_secret_file() raises:
    var dir = Scratch.new("credential-read")
    var modes = List[Int]()
    modes.append(0o600)
    modes.append(0o400)
    for i in range(len(modes)):
        var path = dir.put_text(String("cred-", modes[i]), _text(USER, PASSWORD), modes[i])
        var credential = BmcCredential.read(path)
        assert_equal(credential.password(), PASSWORD)
    var open = dir.put_text("open", _text(USER, PASSWORD), 0o644)
    var big_bytes = List[UInt8]()
    for _ in range(Int(MAX_FILE_BYTES) + 1):
        big_bytes.append(35)
    var big = dir.put("big", Span(big_bytes), 0o600)
    var binary_bytes = List[UInt8]()
    binary_bytes.append(0xFF)
    var binary = dir.put("binary", Span(binary_bytes), 0o600)
    var refusals = List[CredentialError]()
    refusals.append(_refused_read(open))
    refusals.append(_refused_read(dir.path))
    refusals.append(_refused_read(big))
    refusals.append(_refused_read(binary))
    assert_equal(String(refusals[0]), "--console-bmc-credential-file: its mode must be 0600 or 0400")
    assert_equal(refusals[0].kind, CredentialError.SECRET)
    assert_true(refusals[2] == CredentialError.of_read(ReadError.too_long(String(FLAG), MAX_FILE_BYTES)))
    assert_true(refusals[3] == CredentialError.of_read(ReadError.not_text(String(FLAG))))
    assert_true(refusals[1] != refusals[0])
    for i in range(len(refusals)):
        var text = String(refusals[i])
        assert_true(String(FLAG) in text, text)
        assert_false(String(PASSWORD) in text, text)
        assert_false(dir.path in text, text)
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
