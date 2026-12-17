"""Keys and entries built by hand: the fingerprints are computed here, from the packets' bytes, with the hashes of
RFC 9580 section 5.5.4 (komira's `crypto`), not taken from the code under test.

The port of `crates/hostkeeper-release/tests/registry/support.rs` and `real.rs`. The real keyring is what
`gpg --export` wrote for one ed25519 primary key with a cv25519 subkey, made for these tests in a scratch GNUPGHOME
and read back with `gpg --with-colons`.
"""

from crypto import sha1, sha256

from hostkeeper_proto.release import Repository

comptime REAL_PRIMARY = "A6F3B9868560597857453C993544451951CD76B5"
"""The real keyring's primary key fingerprint."""

comptime REAL_SUBKEY = "DB6C3E808B8066B8721E8C6263D5F4D2CC60B367"
"""The real keyring's subkey fingerprint."""

comptime _REAL_HEX = (
    "9833046af2556016092b06010401da470f0101074077a32c6d94964430e379097f14afb41bd536d84fc0516193e1103a"
    "75cc563c6fb41b54657374204b6579203c74657374406578616d706c652e636f6d3e88900413160a0038162104a6f3b9"
    "868560597857453c993544451951cd76b505026af25560021b03050b0908070206150a09080b020416020301021e0102"
    "1780000a09103544451951cd76b5f36100fe3b7dbe1ff05c17e9337e0d6863e7db476429eb63b06100b9ec59cd02aaa8"
    "844e0100c1c3a34a86543f79c7dba00e3f31fe58f7cebad926b6883f387160cfe99fbf0eb838046af25560120a2b0601"
    "04019755010501010740bbf5f929451ed33256de9306391e2c0a34be9166376d9f6e1cd60ae6bcbf2636030108078878"
    "0418160a0020162104a6f3b9868560597857453c993544451951cd76b505026af25560021b0c000a09103544451951cd"
    "76b5aaaf0100e36f278ce962aeae0888d2da0a5b8885ee75466476bcc4e7626dc5c0a8d4740e0100bc659df3a0c1b9c0"
    "6b23a435fe34630aba635e62d3d8e073476e368db89f3505"
)
"""The real keyring, in hex."""

comptime _HEX_UPPER = "0123456789ABCDEF"


def _nibble(c: Int) raises -> Int:
    if c >= 48 and c <= 57:
        return c - 48
    if c >= 97 and c <= 102:
        return c - 87
    if c >= 65 and c <= 70:
        return c - 55
    raise Error(String("not a hex digit: ") + String(c))


def unhex(text: String) raises -> List[UInt8]:
    """The bytes `text` spells in hex (either case); raises on an odd length or a character that is no hex digit."""
    var chars = text.as_bytes()
    if len(chars) % 2 != 0:
        raise Error("hex of an odd length")
    var out = List[UInt8]()
    var i = 0
    while i < len(chars):
        out.append(UInt8(_nibble(Int(chars[i])) * 16 + _nibble(Int(chars[i + 1]))))
        i += 2
    return out^


def upper(bytes: List[UInt8]) -> String:
    """`bytes` as upper-case hex, two digits each."""
    var digits = _HEX_UPPER.as_bytes()
    var out = String()
    for b in bytes:
        var v = Int(b)
        out += chr(Int(digits[v // 16]))
        out += chr(Int(digits[v % 16]))
    return out^


def _padded(head: List[UInt8], seed: UInt8, pad: Int) -> List[UInt8]:
    var body = head.copy()
    for _ in range(pad):
        body.append(seed)
    return body^


def v4_body(seed: UInt8, pad: Int) -> List[UInt8]:
    """A version 4 public key body: version, creation time, algorithm, then `pad` bytes of `seed`."""
    var head = List[UInt8]()
    for b in [4, 0, 0, 0, 1, 22]:
        head.append(UInt8(b))
    return _padded(head, seed, pad)


def v6_body(seed: UInt8, pad: Int) -> List[UInt8]:
    """A version 6 public key body."""
    var head = List[UInt8]()
    for b in [6, 0, 0, 0, 1, 27]:
        head.append(UInt8(b))
    return _padded(head, seed, pad)


def _big_endian(value: Int, width: Int) -> List[UInt8]:
    """`value` in `width` bytes, most significant first."""
    var out = List[UInt8]()
    for i in range(width):
        out.append(UInt8((value >> (8 * (width - 1 - i))) & 0xFF))
    return out^


def v4_print(body: List[UInt8]) raises -> String:
    """The fingerprint of a version 4 key: SHA-1 over 0x99, the body's length in two bytes, and the body."""
    if len(body) > 0xFFFF:
        raise Error("a version 4 body is at most 65535 bytes")
    var message = List[UInt8]()
    message.append(UInt8(0x99))
    message.extend(_big_endian(len(body), 2))
    message.extend(body.copy())
    var hashed = sha1(Span(message))
    var out = List[UInt8]()
    for i in range(20):
        out.append(hashed[i])
    return upper(out)


def v6_print(body: List[UInt8]) -> String:
    """The fingerprint of a version 6 key: SHA-256 over 0x9B, the body's length in four bytes, and the body."""
    var message = List[UInt8]()
    message.append(UInt8(0x9B))
    message.extend(_big_endian(len(body), 4))
    message.extend(body.copy())
    var hashed = sha256(Span(message))
    var out = List[UInt8]()
    for i in range(32):
        out.append(hashed[i])
    return upper(out)


def old(tag: UInt8, width: UInt8, body: List[UInt8]) -> List[UInt8]:
    """An old format packet with a length of `width` bytes (1, 2 or 4; any other width is written as 4)."""
    var kind = 2
    var bytes = 4
    if width == 1:
        kind = 0
        bytes = 1
    elif width == 2:
        kind = 1
        bytes = 2
    var out = List[UInt8]()
    out.append(UInt8(0x80 | (Int(tag) << 2) | kind))
    out.extend(_big_endian(len(body), bytes))
    out.extend(body.copy())
    return out^


def new_packet(tag: UInt8, body: List[UInt8]) -> List[UInt8]:
    """A new format packet, its length as the shortest form allows."""
    var out = List[UInt8]()
    out.append(UInt8(0xC0 | Int(tag)))
    var n = len(body)
    if n < 192:
        out.append(UInt8(n))
    elif n < 8384:
        var m = n - 192
        out.append(UInt8((m >> 8) + 192))
        out.append(UInt8(m & 0xFF))
    else:
        out.append(UInt8(255))
        out.extend(_big_endian(n, 4))
    out.extend(body.copy())
    return out^


def key(body: List[UInt8]) -> List[UInt8]:
    """A primary public key packet (tag 6) of `body`."""
    return new_packet(UInt8(6), body)


def subkey(body: List[UInt8]) -> List[UInt8]:
    """A public subkey packet (tag 14) of `body`."""
    return new_packet(UInt8(14), body)


def real_keyring() raises -> List[UInt8]:
    """The real keyring's bytes."""
    return unhex(String(_REAL_HEX))


def repository(name: String) raises -> Repository:
    """A valid entry: `name` at its uri, suites `testing` and `stable`, component `main`, the real keyring and its
    primary key's fingerprint."""
    var suites = List[String]()
    suites.append("testing")
    suites.append("stable")
    var components = List[String]()
    components.append("main")
    var fingerprints = List[String]()
    fingerprints.append(REAL_PRIMARY)
    return Repository(
        name,
        "apt",
        "https://repo.example.com/debian",
        suites^,
        components^,
        fingerprints^,
        real_keyring(),
        "",
        "",
        List[UInt8](),
        "",
    )


def with_keys(name: String, keyring: List[UInt8], fingerprints: List[String]) raises -> Repository:
    """A valid entry holding `keyring` and listing `fingerprints`."""
    var out = repository(name)
    out.fingerprints = fingerprints.copy()
    out.keyring = keyring.copy()
    return out^
