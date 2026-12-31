# =============================================================================
# test_operator_keys.mojo -- the operator keys: one line as a public key, a set
# of keys, and the digest of a set.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/operator_keys_tests.rs (all but the
# schema test, which is test_operator_keys_schema.mojo, since it reads a file),
# with the cases the Rust tests leave to the base64 crate and to `str`: the
# white space `split_ascii_whitespace` splits on, a blob whose base64 is not
# canonical, a blob shorter than its own length says.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256
from encoding import base64_encode

from hostkeeper_wire.operator_keys import (
    KEY_TYPES,
    MAX_KEYS,
    MAX_KEY_BYTES,
    KeyLineError,
    KeySetError,
    check_set,
    digest,
    is_digest,
    public_key,
)

comptime EMPTY_DIGEST = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _blob_of(bytes: List[UInt8]) -> String:
    return base64_encode(Span(bytes))


def _ssh_string(kind: String) -> List[UInt8]:
    """The SSH string of `kind`: a 4-byte big-endian length, then the bytes."""
    var bytes = List[UInt8]()
    var name = kind.as_bytes()
    bytes.append(0)
    bytes.append(0)
    bytes.append(UInt8(len(name) >> 8))
    bytes.append(UInt8(len(name) & 255))
    for b in name:
        bytes.append(b)
    return bytes^


def _blob(kind: String, fill: Int) -> String:
    """A blob of `kind` as `ssh-keygen` would write it, with `fill` after the type: the SSH string of the type, then
    bytes the rule does not read."""
    var bytes = _ssh_string(kind)
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(32)
    for _ in range(32):
        bytes.append(UInt8(fill))
    return _blob_of(bytes)


def _key(fill: Int, comment: String) -> String:
    var blob = _blob("ssh-ed25519", fill)
    if comment == "":
        return "ssh-ed25519 " + blob
    return "ssh-ed25519 " + blob + " " + comment


def _line_error(line: String) raises -> KeyLineError:
    """The refusal `line` is read with as a public key; raises when it is one."""
    var caught = Optional[KeyLineError]()
    try:
        _ = public_key(line)
    except e:
        caught = Optional[KeyLineError](e)
    if not caught:
        raise Error(String("read as a public key: ") + line)
    return caught.take()


def _set_error(keys: List[String]) raises -> KeySetError:
    """The refusal `keys` is read with as a set; raises when it is a set."""
    var caught = Optional[KeySetError]()
    try:
        check_set(keys)
    except e:
        caught = Optional[KeySetError](e)
    if not caught:
        raise Error("read as a set of keys")
    return caught.take()


def _set(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def test_every_listed_type_is_read_and_written_with_single_spaces() raises:
    # Every type of the list is read, and a line is given back with single spaces, its comment's words kept in order.
    # Catches a type missing from the list, and a line given back with the spaces it came with.
    var types = KEY_TYPES()
    assert_equal(len(types), 7)
    for i in range(len(types)):
        var kind = types[i].copy()
        var blob = _blob(kind, 7)
        assert_equal(public_key("  " + kind + "\t" + blob + "  ops   laptop \n"), kind + " " + blob + " ops laptop")
        assert_equal(public_key(kind + " " + blob), kind + " " + blob)


def test_the_listed_types_are_the_rust_list() raises:
    # The list holds the seven types in the Rust order, the two security-key types as OpenSSH spells them.
    # Catches a type misspelt in the joined pieces of the security keys.
    var types = KEY_TYPES()
    assert_equal(types[0], "ecdsa-sha2-nistp256")
    assert_equal(types[1], "ecdsa-sha2-nistp384")
    assert_equal(types[2], "ecdsa-sha2-nistp521")
    assert_equal(types[3], String("sk-ecdsa-sha2-nistp256@") + String("openssh.com"))
    assert_equal(types[4], String("sk-ssh-ed25519@") + String("openssh.com"))
    assert_equal(types[5], "ssh-ed25519")
    assert_equal(types[6], "ssh-rsa")


def test_a_line_that_is_not_a_public_key_is_refused_by_its_rule() raises:
    # A line that is not a public key is refused by the rule it breaks: no blob, an unknown type, options before the
    # type, a blob that is not base64, a blob of another type or too short to hold one, and a comment with a byte
    # that is not printable ASCII. Catches a rule checked in the wrong order or reported as another.
    var ed = _blob("ssh-ed25519", 1)
    var lines = List[String]()
    var errors = List[Int]()
    lines.append("")
    errors.append(KeyLineError.NOT_A_PUBLIC_KEY)
    lines.append("ssh-ed25519")
    errors.append(KeyLineError.NOT_A_PUBLIC_KEY)
    lines.append("ssh-dss " + ed)
    errors.append(KeyLineError.NOT_A_PUBLIC_KEY)
    lines.append('command="true" ssh-ed25519 ' + ed)
    errors.append(KeyLineError.NOT_A_PUBLIC_KEY)
    lines.append("ssh-ed25519 not*base64")
    errors.append(KeyLineError.BLOB)
    lines.append("ssh-rsa " + ed)
    errors.append(KeyLineError.BLOB)
    lines.append("ssh-ed25519 AAAA")
    errors.append(KeyLineError.BLOB)
    lines.append("ssh-ed25519 " + ed + " café")
    errors.append(KeyLineError.COMMENT)
    for i in range(len(lines)):
        assert_equal(_line_error(lines[i]), KeyLineError(errors[i]))


def test_the_white_space_of_a_line_is_the_ascii_white_space_of_rust() raises:
    # A line splits at space, tab, newline, form feed and carriage return, and not at a vertical tab (0x0B), which
    # stays in the word and so in the comment, where it is refused. Catches a split on 0x0B, or none on form feed or
    # carriage return.
    var ed = _blob("ssh-ed25519", 3)
    var sep = chr(12) + chr(13) + " " + chr(10) + chr(9)
    assert_equal(public_key(sep + "ssh-ed25519" + chr(12) + ed + chr(13) + "a" + sep + "b" + sep), "ssh-ed25519 " + ed + " a b")
    assert_equal(_line_error("ssh-ed25519 " + ed + " a" + chr(11) + "b"), KeyLineError(KeyLineError.COMMENT))
    assert_equal(_line_error("ssh-ed25519" + chr(11) + ed), KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY))
    assert_equal(_line_error(chr(11)), KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY))
    assert_equal(_line_error(sep), KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY))


def test_a_comment_holds_printable_ascii_only() raises:
    # The comment's bytes run from space to tilde: a tilde is kept, a delete (0x7F) and a control byte are refused.
    # Catches an upper bound one off at either end.
    var ed = _blob("ssh-ed25519", 4)
    var head = "ssh-ed25519 " + ed + " "
    assert_equal(public_key(head + "~!"), head + "~!")
    assert_equal(_line_error(head + chr(127)), KeyLineError(KeyLineError.COMMENT))
    assert_equal(_line_error(head + "a" + chr(1)), KeyLineError(KeyLineError.COMMENT))


def test_a_blob_is_standard_base64_read_strictly() raises:
    # The blob is read as the standard alphabet with canonical padding: unpadded text, a URL-safe character and a
    # last character with unused bits set are not blobs, though a lenient decoder reads each as the key's bytes.
    # Catches a decoder more lenient than base64's STANDARD engine.
    var bytes = _ssh_string("ssh-ed25519")
    bytes.append(0)
    var blob = _blob_of(bytes)
    var bare = String(blob[byte = 0 : blob.byte_length() - 4])
    assert_equal(String(blob[byte = blob.byte_length() - 4 : blob.byte_length()]), "AA==")
    assert_equal(public_key("ssh-ed25519 " + blob), "ssh-ed25519 " + blob)
    assert_equal(_line_error("ssh-ed25519 " + bare + "AA"), KeyLineError(KeyLineError.BLOB))
    assert_equal(_line_error("ssh-ed25519 " + bare + "AB=="), KeyLineError(KeyLineError.BLOB))
    assert_equal(_line_error("ssh-ed25519 " + bare + "A-=="), KeyLineError(KeyLineError.BLOB))
    assert_equal(_line_error("ssh-ed25519 " + bare + "AA="), KeyLineError(KeyLineError.BLOB))


def test_a_blob_shorter_than_its_length_is_refused() raises:
    # A blob whose length prefix is more than the bytes after it, or holds fewer than 4 bytes, does not name its type.
    # Catches a read past the end of the blob.
    var short = List[UInt8]()
    short.append(0)
    short.append(0)
    short.append(0)
    short.append(11)
    var cut = String("ssh-ed2551")
    for b in cut.as_bytes():
        short.append(b)
    assert_equal(_line_error("ssh-ed25519 " + _blob_of(short)), KeyLineError(KeyLineError.BLOB))
    var huge = List[UInt8]()
    for _ in range(4):
        huge.append(255)
    var full = String("ssh-ed25519")
    for b in full.as_bytes():
        huge.append(b)
    assert_equal(_line_error("ssh-ed25519 " + _blob_of(huge)), KeyLineError(KeyLineError.BLOB))
    var three = List[UInt8]()
    three.append(0)
    three.append(0)
    three.append(0)
    assert_equal(_line_error("ssh-ed25519 " + _blob_of(three)), KeyLineError(KeyLineError.BLOB))
    var longer = List[UInt8]()
    longer.append(0)
    longer.append(0)
    longer.append(0)
    longer.append(12)
    var extra = String("ssh-ed25519x")
    for b in extra.as_bytes():
        longer.append(b)
    assert_equal(_line_error("ssh-ed25519 " + _blob_of(longer)), KeyLineError(KeyLineError.BLOB))


def test_a_set_at_its_limits_is_kept() raises:
    # No key, and MAX_KEYS distinct keys, are sets. Catches a bound one off.
    check_set(List[String]())
    var full = List[String]()
    for n in range(MAX_KEYS):
        full.append(_key(n, "ops"))
    check_set(full)


def test_a_set_that_breaks_a_rule_is_refused_naming_the_place() raises:
    # A set that breaks a rule is refused by the first rule it breaks, naming the key's place and never its text: one
    # key too many, a key too long, a key that is not one, a key with a space more, and the same type and blob twice
    # under two comments. Catches a place counted from 0, or a rule reported for the wrong key.
    var over = List[String]()
    for n in range(MAX_KEYS + 1):
        over.append(_key(n, ""))
    assert_equal(_set_error(over), KeySetError(KeySetError.TOO_MANY, count=MAX_KEYS + 1))
    var long = List[String]()
    long.append(_key(2, ""))
    long.append(_key(1, _repeat("c", MAX_KEY_BYTES)))
    assert_equal(_set_error(long), KeySetError(KeySetError.TOO_LONG, place=2))
    assert_equal(
        _set_error(_set("ssh-ed25519")),
        KeySetError(KeySetError.NOT_A_KEY, place=1, why=KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY)),
    )
    var spaced = List[String]()
    spaced.append(_key(1, ""))
    spaced.append("ssh-ed25519  " + _blob("ssh-ed25519", 2))
    assert_equal(_set_error(spaced), KeySetError(KeySetError.NOT_CANONICAL, place=2))
    var twice = List[String]()
    twice.append(_key(1, "a"))
    twice.append(_key(2, "b"))
    twice.append(_key(1, "c"))
    assert_equal(_set_error(twice), KeySetError(KeySetError.TWICE, place=3, first=1))


def test_a_key_of_exactly_the_longest_length_is_kept() raises:
    # A key of MAX_KEY_BYTES bytes is within the bound. Catches a `>=` where the rule is `>`.
    var base = _key(1, "")
    var comment = _repeat("c", MAX_KEY_BYTES - base.byte_length() - 1)
    var key = _key(1, comment)
    assert_equal(key.byte_length(), MAX_KEY_BYTES)
    check_set(_set(key))


def test_a_key_with_a_comment_and_one_without_are_the_same_key() raises:
    # Two keys with one type and blob are the same key whatever their comments (one with none included).
    # Catches a comparison of whole lines.
    var keys = List[String]()
    keys.append(_key(5, ""))
    keys.append(_key(5, "x y"))
    assert_equal(_set_error(keys), KeySetError(KeySetError.TWICE, place=2, first=1))
    var other = List[String]()
    other.append(_key(5, "x y"))
    other.append(_key(5, ""))
    assert_equal(_set_error(other), KeySetError(KeySetError.TWICE, place=2, first=1))


def test_a_refusal_names_the_place_and_never_the_key() raises:
    # The refusal's text names the place and the rule and holds no key text, so a key given by mistake is not
    # repeated into a log. Catches a text that quotes the key, and a text that differs from the Rust crate's.
    assert_equal(
        String(KeySetError(KeySetError.NOT_A_KEY, place=4, why=KeyLineError(KeyLineError.COMMENT))),
        "key 4: a comment that is not printable ASCII",
    )
    assert_equal(String(KeySetError(KeySetError.TWICE, place=3, first=1)), "key 3 has the type and blob of key 1")
    assert_equal(String(KeySetError(KeySetError.TOO_MANY, count=65)), "65 keys, more than the 64 a set may hold")
    assert_equal(String(KeySetError(KeySetError.TOO_LONG, place=2)), "key 2 is longer than 4096 bytes")
    assert_equal(
        String(KeySetError(KeySetError.NOT_CANONICAL, place=2)),
        "key 2 is not written with single spaces and nothing around it",
    )


def test_a_line_refusal_has_the_rust_text() raises:
    # Each refusal of a line has the Rust crate's text word for word. Catches a reworded text.
    assert_equal(
        String(KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY)), "not <type> <base64> [comment] with a known key type first"
    )
    assert_equal(String(KeyLineError(KeyLineError.BLOB)), "a key blob that is not base64 of its key type")
    assert_equal(String(KeyLineError(KeyLineError.COMMENT)), "a comment that is not printable ASCII")
    assert_true(KeyLineError(KeyLineError.BLOB) != KeyLineError(KeyLineError.COMMENT))
    assert_true(KeySetError(KeySetError.TOO_LONG, place=1) != KeySetError(KeySetError.TOO_LONG, place=2))


def _digest_of(text: String) -> String:
    var hash = sha256(text.as_bytes())
    return hex_lower_array_32(hash)


def test_the_digest_is_of_each_key_and_a_newline_in_order() raises:
    # The digest is the SHA-256 of each key and a newline, in order: the empty set's is that of no bytes, and the
    # order of the keys changes it. Catches a digest without the newlines or one that sorts the keys.
    assert_equal(digest(List[String]()), String(EMPTY_DIGEST))
    var ab = List[String]()
    ab.append("a")
    ab.append("b")
    var ba = List[String]()
    ba.append("b")
    ba.append("a")
    assert_equal(digest(ab), _digest_of("a\nb\n"))
    assert_true(digest(ab) != digest(ba))
    assert_true(is_digest(digest(_set(_key(1, "")))))


def test_a_digest_is_sixty_four_lower_case_hex_characters() raises:
    # Only 64 lower-case hex characters are a digest. Catches an upper-case, a short or a non-hex text taken as one.
    assert_true(is_digest(_repeat("0a", 32)))
    assert_false(is_digest(_repeat("0a", 31)))
    assert_false(is_digest(_repeat("0A", 32)))
    assert_false(is_digest(_repeat("0g", 32)))
    assert_false(is_digest(_repeat("0a", 33)))
    assert_false(is_digest(""))
    assert_true(is_digest("0123456789abcdef" + "0123456789abcdef" + "0123456789abcdef" + "0123456789abcdef"))


def main() raises:
    test_every_listed_type_is_read_and_written_with_single_spaces()
    test_the_listed_types_are_the_rust_list()
    test_a_line_that_is_not_a_public_key_is_refused_by_its_rule()
    test_the_white_space_of_a_line_is_the_ascii_white_space_of_rust()
    test_a_comment_holds_printable_ascii_only()
    test_a_blob_is_standard_base64_read_strictly()
    test_a_blob_shorter_than_its_length_is_refused()
    test_a_set_at_its_limits_is_kept()
    test_a_set_that_breaks_a_rule_is_refused_naming_the_place()
    test_a_key_of_exactly_the_longest_length_is_kept()
    test_a_key_with_a_comment_and_one_without_are_the_same_key()
    test_a_refusal_names_the_place_and_never_the_key()
    test_a_line_refusal_has_the_rust_text()
    test_the_digest_is_of_each_key_and_a_newline_in_order()
    test_a_digest_is_sixty_four_lower_case_hex_characters()
    print("test_operator_keys: PASS")
