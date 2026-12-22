# =============================================================================
# keyring.mojo -- the keys of an OpenPGP keyring and their fingerprints.
# =============================================================================
#
# The port of the keyring half of crates/hostkeeper-release/src/registry.rs:
# `KeyringError`, `Key`, `keys`, `user_ids` and `keyring_sha256`. The binary
# packets `gpg --export` writes (RFC 9580 section 4.2) are read for their primary
# keys and subkeys; the fingerprint of a version 4 key is the SHA-1 and that of a
# version 6 key the SHA-256 of a header and the key's body (RFC 9580 section
# 5.5.4). The hashes are komira's `crypto`: no hash is written in Mojo.
# =============================================================================

from crypto import hex_lower_array_32, hex_upper, sha1, sha256


struct KeyringError(Copyable, ImplicitlyCopyable, Equatable, Movable, Writable):
    """Why a keyring does not parse as OpenPGP public keys: the first rule it breaks."""

    var kind: Int
    """One of the kind constants."""
    var at: Int
    """The byte the refusal names (every kind but `NOT_KEY`)."""
    var number: Int
    """The key's version (`VERSION` only)."""

    comptime HEADER: Int = 0
    """A byte that should start a packet has bit 7 clear."""
    comptime LENGTH: Int = 1
    """A packet's length is indeterminate (old format) or partial (new format)."""
    comptime TRUNCATED: Int = 2
    """The keyring ends inside a packet."""
    comptime SECRET: Int = 3
    """A secret key or subkey."""
    comptime NOT_KEY: Int = 4
    """The first packet is not a public key."""
    comptime EMPTY: Int = 5
    """A public key packet with no body."""
    comptime VERSION: Int = 6
    """A key of a version other than 4 and 6."""
    comptime OVERSIZE: Int = 7
    """A version 4 key longer than a 16 bit length counts."""

    def __init__(out self, kind: Int, at: Int = 0, number: Int = 0):
        self.kind = kind
        self.at = at
        self.number = number

    @staticmethod
    def header(at: Int) -> Self:
        """The byte `at` does not start an OpenPGP packet."""
        return Self(Self.HEADER, at)

    @staticmethod
    def length(at: Int) -> Self:
        """The packet at `at` has an indeterminate or partial length."""
        return Self(Self.LENGTH, at)

    @staticmethod
    def truncated(at: Int) -> Self:
        """The keyring ends inside the packet at `at`."""
        return Self(Self.TRUNCATED, at)

    @staticmethod
    def secret(at: Int) -> Self:
        """The keyring holds a secret key at `at`."""
        return Self(Self.SECRET, at)

    @staticmethod
    def not_key() -> Self:
        """The first packet is not a public key."""
        return Self(Self.NOT_KEY)

    @staticmethod
    def empty(at: Int) -> Self:
        """The key packet at `at` has no body."""
        return Self(Self.EMPTY, at)

    @staticmethod
    def version(at: Int, number: Int) -> Self:
        """The key at `at` has a version other than 4 and 6."""
        return Self(Self.VERSION, at, number)

    @staticmethod
    def oversize(at: Int) -> Self:
        """The version 4 key at `at` is too long for its fingerprint."""
        return Self(Self.OVERSIZE, at)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.HEADER:
            writer.write("byte ", self.at, " does not start an OpenPGP packet")
        elif self.kind == Self.LENGTH:
            writer.write("the packet at byte ", self.at, " has an indeterminate or partial length")
        elif self.kind == Self.TRUNCATED:
            writer.write("the keyring ends inside the packet at byte ", self.at)
        elif self.kind == Self.SECRET:
            writer.write("the keyring holds a secret key at byte ", self.at)
        elif self.kind == Self.NOT_KEY:
            writer.write("the first packet is not a public key")
        elif self.kind == Self.EMPTY:
            writer.write("the key packet at byte ", self.at, " is empty")
        elif self.kind == Self.VERSION:
            writer.write("the key at byte ", self.at, " has version ", self.number, ", not 4 or 6")
        else:
            writer.write("the key at byte ", self.at, " is too long for a version 4 fingerprint")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Key(Copyable, Equatable, Movable):
    """A primary key of a keyring and its subkeys, by fingerprint (upper-case hex)."""

    var fingerprint: String
    """The primary key's fingerprint."""
    var subkeys: List[String]
    """The fingerprints of its subkeys, in the keyring's order."""

    def __eq__(self, other: Self) -> Bool:
        return self.fingerprint == other.fingerprint and self.subkeys == other.subkeys

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct _Packet(Copyable, Movable):
    """A packet: its tag, where its body starts and ends, and where the next packet starts."""

    var tag: Int
    var start: Int
    var end: Int


def _take(data: List[UInt8], at: Int, start: Int, count: Int) raises KeyringError:
    """Checks that `count` bytes are there from `start`, for the packet at `at`."""
    if start + count > len(data):
        raise KeyringError.truncated(at)


def _big_endian(data: List[UInt8], start: Int, count: Int) -> Int:
    """The `count` bytes from `start` as one big-endian number."""
    var value = 0
    for i in range(count):
        value = (value << 8) | Int(data[start + i])
    return value


def _packet(data: List[UInt8], at: Int) raises KeyringError -> _Packet:
    """The packet at `at`: its tag, its body's bounds (the next packet starts at its end)."""
    var head = Int(data[at])
    if head & 0x80 == 0:
        raise KeyringError.header(at)
    var tag: Int
    var start: Int
    var length: Int
    if head & 0x40 == 0:
        var width: Int
        var form = head & 3
        if form == 0:
            width = 1
        elif form == 1:
            width = 2
        elif form == 2:
            width = 4
        else:
            raise KeyringError.length(at)
        _take(data, at, at + 1, width)
        tag = (head >> 2) & 0x0F
        start = at + 1 + width
        length = _big_endian(data, at + 1, width)
    else:
        _take(data, at, at + 1, 1)
        var first = Int(data[at + 1])
        var width: Int
        if first <= 191:
            width = 1
            length = first
        elif first <= 223:
            _take(data, at, at + 2, 1)
            width = 2
            length = ((first - 192) << 8) + Int(data[at + 2]) + 192
        elif first == 255:
            _take(data, at, at + 2, 4)
            width = 5
            length = _big_endian(data, at + 2, 4)
        else:
            raise KeyringError.length(at)
        tag = head & 0x3F
        start = at + 1 + width
    _take(data, at, start, length)
    return _Packet(tag, start, start + length)


def _hex_of(digest: List[UInt8]) -> String:
    """Upper-case hex of `digest`."""
    return hex_upper(Span(digest))


def _fingerprint(data: List[UInt8], packet: _Packet, at: Int) raises KeyringError -> String:
    """The fingerprint of the key packet whose body is `packet`'s, upper-case hex."""
    var length = packet.end - packet.start
    if length == 0:
        raise KeyringError.empty(at)
    var version = Int(data[packet.start])
    var hashed = List[UInt8]()
    if version == 4:
        if length > 0xFFFF:
            raise KeyringError.oversize(at)
        hashed.append(0x99)
        hashed.append(UInt8(length >> 8))
        hashed.append(UInt8(length & 0xFF))
        for i in range(packet.start, packet.end):
            hashed.append(data[i])
        var digest = sha1(Span(hashed))
        var out = List[UInt8]()
        for i in range(20):
            out.append(digest[i])
        return _hex_of(out)
    if version == 6:
        hashed.append(0x9B)
        hashed.append(UInt8((length >> 24) & 0xFF))
        hashed.append(UInt8((length >> 16) & 0xFF))
        hashed.append(UInt8((length >> 8) & 0xFF))
        hashed.append(UInt8(length & 0xFF))
        for i in range(packet.start, packet.end):
            hashed.append(data[i])
        var digest = sha256(Span(hashed))
        var out = List[UInt8]()
        for i in range(32):
            out.append(digest[i])
        return _hex_of(out)
    raise KeyringError.version(at, version)


def keyring_keys(keyring: List[UInt8]) raises KeyringError -> List[Key]:
    """The primary keys of `keyring` (the binary OpenPGP packets `gpg --export` writes, RFC 9580 section 4.2) and
    their subkeys. Every byte must belong to a packet; the first packet must be a public key; secret keys are
    refused; signatures, user ids and every other packet are skipped.
    """
    var found = List[Key]()
    var at = 0
    while at < len(keyring):
        var packet = _packet(keyring, at)
        if packet.tag == 5 or packet.tag == 7:
            raise KeyringError.secret(at)
        elif packet.tag == 6:
            found.append(Key(_fingerprint(keyring, packet, at), List[String]()))
        elif packet.tag == 14:
            var sub = _fingerprint(keyring, packet, at)
            if len(found) == 0:
                raise KeyringError.not_key()
            found[len(found) - 1].subkeys.append(sub^)
        elif len(found) == 0:
            raise KeyringError.not_key()
        at = packet.end
    if len(found) == 0:
        raise KeyringError.not_key()
    return found^


def keyring_user_ids(keyring: List[UInt8]) raises KeyringError -> List[String]:
    """The user ids of `keyring` (the text of each user id packet, tag 13, a lossy UTF-8 reading), in the keyring's
    order. The keyring is read as `keyring_keys` reads it, and is refused as it is.
    """
    _ = keyring_keys(keyring)
    var found = List[String]()
    var at = 0
    while at < len(keyring):
        var packet = _packet(keyring, at)
        if packet.tag == 13:
            found.append(String(from_utf8_lossy=Span(keyring)[packet.start : packet.end]))
        at = packet.end
    return found^


def keyring_sha256(keyring: List[UInt8]) -> String:
    """The SHA-256 of `keyring`, as 64 lower-case hex characters."""
    return hex_lower_array_32(sha256(Span(keyring)))
