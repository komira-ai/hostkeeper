# =============================================================================
# test_keyring.mojo -- the keys of an OpenPGP keyring and their fingerprints.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/registry/keys.rs. The fingerprints
# the tests expect are computed by hostkeeper_testkit from the packets' bytes
# with komira's SHA-1 and SHA-256 (RFC 9580 section 5.5.4), never by the code
# under test. A refusal is checked by its kind constant, the byte it names and
# its full text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_release.keyring import (
    Key,
    KeyringError,
    keyring_keys,
    keyring_user_ids,
)
from hostkeeper_testkit.release_registry import (
    REAL_PRIMARY,
    REAL_SUBKEY,
    key,
    new_packet,
    old,
    real_keyring,
    subkey,
    v4_body,
    v4_print,
    v6_body,
    v6_print,
)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _extend(mut out: List[UInt8], more: List[UInt8]):
    for i in range(len(more)):
        out.append(more[i])


def _prefix(bytes: List[UInt8], count: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for i in range(count):
        out.append(bytes[i])
    return out^


def _refused(bytes: List[UInt8]) raises -> KeyringError:
    """The error `bytes` is refused with; raises when it is a keyring."""
    var caught = Optional[KeyringError]()
    try:
        _ = keyring_keys(bytes)
    except e:
        caught = Optional[KeyringError](e)
    if not caught:
        raise Error("read as a keyring")
    return caught.take()


def _is(error: KeyringError, kind: Int, text: String, label: String = "") raises:
    assert_equal(error.kind, kind, msg=label)
    assert_equal(String(error), text, msg=label)


def _same_keys(found: List[Key], want: List[Key]) raises:
    assert_equal(len(found), len(want))
    for i in range(len(want)):
        assert_true(found[i] == want[i], msg=String("key ") + String(i))


# Proves a keyring that `gpg --export` wrote parses to its primary key and its
# subkey, by the fingerprints `gpg --with-colons` printed. Catches a reader that
# only handles hand-made packets, or lists the subkey as a key.
def test_a_real_keyring_lists_its_primary_key_and_subkey() raises:
    var found = keyring_keys(real_keyring())
    var subkeys = List[String]()
    subkeys.append(String(REAL_SUBKEY))
    var want = List[Key]()
    want.append(Key(String(REAL_PRIMARY), subkeys^))
    _same_keys(found, want)


# Proves a version 4 key's fingerprint is the SHA-1 of 0x99, its 16 bit length
# and its body, whatever packet format and length form carry it. Catches a
# fingerprint taken over the packet instead of the body, or a length form (one
# byte, two bytes, four bytes, new format 1, 2 or 5 bytes) read wrongly.
def test_a_version_4_fingerprint_is_the_sha1_however_the_packet_is_framed() raises:
    var pads = List[Int]()
    pads.append(0)
    pads.append(10)
    pads.append(185)
    pads.append(186)
    pads.append(187)
    pads.append(8000)
    pads.append(8191)
    pads.append(8192)
    pads.append(9000)
    for i in range(len(pads)):
        var pad = pads[i]
        var body = v4_body(7, pad)
        var want = v4_print(body)
        var packets = List[List[UInt8]]()
        packets.append(new_packet(6, body))
        packets.append(old(6, 4, body))
        if pad < 250:
            packets.append(old(6, 1, body))
        else:
            packets.append(old(6, 2, body))
        for j in range(len(packets)):
            var found = keyring_keys(packets[j])
            assert_equal(len(found), 1)
            assert_equal(
                found[0].fingerprint,
                want,
                msg=String("pad ") + String(pad),
            )


# Proves a version 6 key's fingerprint is the SHA-256 of 0x9B, its 32 bit length
# and its body, 64 characters long. Catches a version 6 key hashed as version 4
# (SHA-1, 16 bit length, 0x99).
def test_a_version_6_fingerprint_is_the_sha256_with_a_32_bit_length() raises:
    var body = v6_body(9, 40)
    var found = keyring_keys(key(body))
    assert_equal(len(found), 1)
    assert_equal(found[0].fingerprint, v6_print(body))
    assert_equal(len(found[0].fingerprint.as_bytes()), 64)


# Proves several keys keep their order, each subkey follows the key before it,
# and the packets that are neither (signatures, user ids, attributes, trust) are
# skipped, also between a key and its subkey. Catches subkeys attached to the
# wrong key, a reordering, or a skipped packet read as a key.
def test_keys_and_subkeys_keep_their_order_and_other_packets_are_skipped() raises:
    var a = v4_body(1, 3)
    var b = v6_body(2, 3)
    var s1 = v4_body(3, 3)
    var s2 = v6_body(4, 3)
    var s3 = v4_body(5, 3)
    var ring = List[UInt8]()
    _extend(ring, key(a))
    _extend(ring, new_packet(13, _bytes("id")))
    _extend(ring, old(2, 1, _bytes("sig")))
    _extend(ring, subkey(s1))
    _extend(ring, new_packet(17, _bytes("attr")))
    _extend(ring, old(12, 1, _bytes("trust")))
    _extend(ring, subkey(s2))
    _extend(ring, key(b))
    _extend(ring, old(14, 2, s3))
    var found = keyring_keys(ring)
    var first_subkeys = List[String]()
    first_subkeys.append(v4_print(s1))
    first_subkeys.append(v6_print(s2))
    var second_subkeys = List[String]()
    second_subkeys.append(v4_print(s3))
    var want = List[Key]()
    want.append(Key(v4_print(a), first_subkeys^))
    want.append(Key(v6_print(b), second_subkeys^))
    _same_keys(found, want)


# Proves an empty keyring, and a keyring whose first packet is not a public key,
# is refused. Catches an empty keyring read as no keys, or a leading signature,
# user id or subkey accepted.
def test_a_keyring_must_start_with_a_public_key() raises:
    var text = "the first packet is not a public key"
    _is(_refused(List[UInt8]()), KeyringError.NOT_KEY, text)
    _is(_refused(new_packet(2, _bytes("sig"))), KeyringError.NOT_KEY, text)
    _is(_refused(new_packet(13, _bytes("id"))), KeyringError.NOT_KEY, text)
    _is(_refused(subkey(v4_body(1, 1))), KeyringError.NOT_KEY, text)


# Proves a secret key or secret subkey is refused wherever it stands, with the
# byte its packet starts at. Catches a secret key passed on to the hosts, or a
# wrong offset.
def test_a_secret_key_is_refused() raises:
    var public = key(v4_body(1, 1))
    var at = String(len(public))
    var ring = public.copy()
    _extend(ring, new_packet(5, v4_body(2, 1)))
    _is(
        _refused(ring),
        KeyringError.SECRET,
        String("the keyring holds a secret key at byte ") + at,
    )
    var old_ring = public.copy()
    _extend(old_ring, old(7, 1, v4_body(2, 1)))
    _is(
        _refused(old_ring),
        KeyringError.SECRET,
        String("the keyring holds a secret key at byte ") + at,
    )
    _is(
        _refused(new_packet(5, v4_body(2, 1))),
        KeyringError.SECRET,
        "the keyring holds a secret key at byte 0",
    )


# Proves a byte that is no packet header, an old format indeterminate length and
# a new format partial length are refused, with the byte they start at. Catches
# a stray byte skipped, an indeterminate length run to the end, or a partial
# length read as a whole one.
def test_a_bad_header_or_length_form_is_refused() raises:
    var two = List[UInt8]()
    two.append(0x01)
    two.append(0x02)
    _is(
        _refused(two),
        KeyringError.HEADER,
        "byte 0 does not start an OpenPGP packet",
    )
    var public = key(v4_body(1, 1))
    var ring = public.copy()
    ring.append(0x7F)
    _is(
        _refused(ring),
        KeyringError.HEADER,
        String("byte ") + String(len(public)) + " does not start an OpenPGP packet",
    )
    var indeterminate = List[UInt8]()
    indeterminate.append(UInt8(0x80 | (6 << 2) | 3))
    indeterminate.append(1)
    _is(
        _refused(indeterminate),
        KeyringError.LENGTH,
        "the packet at byte 0 has an indeterminate or partial length",
    )
    var partials = List[UInt8]()
    partials.append(224)
    partials.append(254)
    for i in range(len(partials)):
        var packet = List[UInt8]()
        packet.append(0xC6)
        packet.append(partials[i])
        packet.append(1)
        _is(
            _refused(packet),
            KeyringError.LENGTH,
            "the packet at byte 0 has an indeterminate or partial length",
        )


# Proves a keyring that ends inside a packet's length or body is refused, however
# the length is written, and that the byte named is where the cut packet starts.
# Catches a short read taken for a shorter packet, or a panic on a cut length.
def test_a_truncated_packet_is_refused() raises:
    var body = v4_body(1, 9000)
    var wholes = List[List[UInt8]]()
    wholes.append(new_packet(6, body))
    wholes.append(old(6, 4, body))
    wholes.append(old(6, 1, v4_body(1, 3)))
    var text = "the keyring ends inside the packet at byte 0"
    for w in range(len(wholes)):
        for cut in range(1, len(wholes[w])):
            _is(
                _refused(_prefix(wholes[w], cut)),
                KeyringError.TRUNCATED,
                text,
                String("cut ") + String(cut),
            )
    var two = new_packet(6, v4_body(1, 190))
    assert_equal(two[1] & 0xC0, UInt8(0xC0))
    for cut in range(1, len(two)):
        _is(
            _refused(_prefix(two, cut)),
            KeyringError.TRUNCATED,
            text,
            String("two-byte length cut ") + String(cut),
        )
    var valid = key(v4_body(1, 1))
    var ring = valid.copy()
    _extend(ring, _prefix(valid, 2))
    _is(
        _refused(ring),
        KeyringError.TRUNCATED,
        String("the keyring ends inside the packet at byte ") + String(len(valid)),
    )


# Proves a key packet with no body, with a version other than 4 and 6, and with a
# version 4 body over 65535 bytes (the 16 bit length of its fingerprint) is
# refused, and 65535 is not. Catches an empty key read as a key, a version 3 or
# 5 key fingerprinted as 4, and a length that wraps at 16 bits.
def test_a_key_packet_needs_a_body_of_a_known_version_and_size() raises:
    _is(
        _refused(new_packet(6, List[UInt8]())),
        KeyringError.EMPTY,
        "the key packet at byte 0 is empty",
    )
    var ring = key(v4_body(1, 1))
    var at = len(ring)
    _extend(ring, subkey(List[UInt8]()))
    _is(
        _refused(ring),
        KeyringError.EMPTY,
        String("the key packet at byte ") + String(at) + " is empty",
    )
    var versions = List[UInt8]()
    versions.append(0)
    versions.append(3)
    versions.append(5)
    versions.append(7)
    for i in range(len(versions)):
        var body = v4_body(1, 3)
        body[0] = versions[i]
        var error = _refused(key(body))
        _is(
            error,
            KeyringError.VERSION,
            String("the key at byte 0 has version ")
            + String(Int(versions[i]))
            + ", not 4 or 6",
        )
        assert_equal(error.at, 0)
        assert_equal(error.version, Int(versions[i]))
    var biggest = v4_body(1, 65535 - 6)
    assert_equal(len(biggest), 65535)
    var found = keyring_keys(old(6, 4, biggest))
    assert_equal(found[0].fingerprint, v4_print(biggest))
    var over = v4_body(1, 65536 - 6)
    _is(
        _refused(old(6, 4, over)),
        KeyringError.OVERSIZE,
        "the key at byte 0 is too long for a version 4 fingerprint",
    )


# Proves every error says what is wrong: the text of each of the eight, built
# from its factory, with the byte and version it names. Catches a message that
# omits the offset or names the wrong rule.
def test_keyring_errors_say_where_and_why() raises:
    _is(
        KeyringError.header(3),
        KeyringError.HEADER,
        "byte 3 does not start an OpenPGP packet",
    )
    _is(
        KeyringError.length(4),
        KeyringError.LENGTH,
        "the packet at byte 4 has an indeterminate or partial length",
    )
    _is(
        KeyringError.truncated(5),
        KeyringError.TRUNCATED,
        "the keyring ends inside the packet at byte 5",
    )
    _is(
        KeyringError.secret(6),
        KeyringError.SECRET,
        "the keyring holds a secret key at byte 6",
    )
    _is(
        KeyringError.not_key(),
        KeyringError.NOT_KEY,
        "the first packet is not a public key",
    )
    _is(
        KeyringError.empty(7),
        KeyringError.EMPTY,
        "the key packet at byte 7 is empty",
    )
    _is(
        KeyringError.version(8, 3),
        KeyringError.VERSION,
        "the key at byte 8 has version 3, not 4 or 6",
    )
    _is(
        KeyringError.oversize(9),
        KeyringError.OVERSIZE,
        "the key at byte 9 is too long for a version 4 fingerprint",
    )


# Proves the user ids of a real keyring are read as the text gpg printed, that a
# keyring with two keys lists the ids of both in order, a key without any lists
# none, an id of ill-formed UTF-8 reads with U+FFFD in its place, and bytes that
# are no keyring are refused as `keyring_keys` refuses them. Catches ids read
# from the wrong packet, a lost order, and an id that raises on bad UTF-8.
def test_the_user_ids_of_a_keyring_are_read_in_order() raises:
    var real = keyring_user_ids(real_keyring())
    assert_equal(len(real), 1)
    assert_equal(real[0], "Test Key <test@example.com>")
    var two = key(v4_body(1, 3))
    _extend(two, new_packet(13, _bytes("first <a@example.com>")))
    _extend(two, key(v4_body(2, 3)))
    _extend(two, new_packet(13, _bytes("second <b@example.com>")))
    var lossy = List[UInt8]()
    lossy.append(0xFF)
    lossy.append(UInt8(ord("x")))
    _extend(two, new_packet(13, lossy))
    var ids = keyring_user_ids(two)
    assert_equal(len(ids), 3)
    assert_equal(ids[0], "first <a@example.com>")
    assert_equal(ids[1], "second <b@example.com>")
    assert_equal(ids[2], chr(0xFFFD) + "x")
    assert_equal(len(keyring_user_ids(key(v4_body(1, 3)))), 0)
    var caught = Optional[KeyringError]()
    var one = List[UInt8]()
    one.append(0x00)
    try:
        _ = keyring_user_ids(one)
    except e:
        caught = Optional[KeyringError](e)
    if not caught:
        raise Error("a byte that starts no packet was read as a keyring")
    _is(
        caught.take(),
        KeyringError.HEADER,
        "byte 0 does not start an OpenPGP packet",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
