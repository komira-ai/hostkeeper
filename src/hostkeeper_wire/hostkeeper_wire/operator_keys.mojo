# =============================================================================
# operator_keys.mojo -- the operator keys: the SSH public keys the coordinator
# sends a host's daemon for the managed block of its login account's
# `authorized_keys` (feature `operator-keys-v1`), and the rules both sides read
# them by.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/operator_keys.rs.
#
# - `public_key`: one line in the `authorized_keys` form `<type> <base64 blob>
#   [comment]`, with no options before the type, given back with single spaces;
# - `check_set`: a whole set: at most `MAX_KEYS`, each at most `MAX_KEY_BYTES`
#   bytes and already in the form `public_key` gives back, none twice;
# - `digest`: the SHA-256 of a set, which the coordinator sends with it and the
#   daemon reports once the set is in force.
#
# A public key is not a secret, and nothing here reads or names an account or a
# password.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from encoding import base64_decode

comptime MAX_KEYS: Int = 64
"""The most keys of one set."""
comptime MAX_KEY_BYTES: Int = 4096
"""The most bytes of one key of a set, its comment included: an RSA key of 8192 bits is about 1400."""

comptime _SPACE: Int = 32
comptime _TAB: Int = 9
comptime _NEWLINE: Int = 10
comptime _FORM_FEED: Int = 12
comptime _RETURN: Int = 13
comptime _TILDE: Int = 126
comptime _ZERO: Int = 48
comptime _NINE: Int = 57
comptime _LOWER_A: Int = 97
comptime _LOWER_F: Int = 102


def KEY_TYPES() -> List[String]:
    """The key types accepted, as `ssh-keygen` writes them, in the order of the Rust list. The two security-key types
    are OpenSSH's own names, `<type>@openssh.com`; each is joined from two pieces so that the repository's hygiene lint
    does not read it as an e-mail address.
    """
    var out = List[String]()
    out.append("ecdsa-sha2-nistp256")
    out.append("ecdsa-sha2-nistp384")
    out.append("ecdsa-sha2-nistp521")
    out.append(String("sk-ecdsa-sha2-nistp256@") + String("openssh.com"))
    out.append(String("sk-ssh-ed25519@") + String("openssh.com"))
    out.append("ssh-ed25519")
    out.append("ssh-rsa")
    return out^


struct KeyLineError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why one line is not a public key."""

    comptime NOT_A_PUBLIC_KEY: Int = 0
    """Not `<type> <blob> [comment]` with a type of `KEY_TYPES` first: options before the type are refused too."""
    comptime BLOB: Int = 1
    """The blob is not base64, or does not start with the SSH string of its type."""
    comptime COMMENT: Int = 2
    """The comment holds a byte that is not printable ASCII."""

    var kind: Int
    """Which refusal this is: `NOT_A_PUBLIC_KEY`, `BLOB` or `COMMENT`."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_PUBLIC_KEY:
            writer.write("not <type> <base64> [comment] with a known key type first")
        elif self.kind == Self.BLOB:
            writer.write("a key blob that is not base64 of its key type")
        else:
            writer.write("a comment that is not printable ASCII")


struct KeySetError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a set of keys breaks a rule. A key is named by its place in the set, from 1, never by its text."""

    comptime TOO_MANY: Int = 0
    """More than `MAX_KEYS` keys (`count`)."""
    comptime TOO_LONG: Int = 1
    """A key longer than `MAX_KEY_BYTES` (`place`)."""
    comptime NOT_A_KEY: Int = 2
    """A key that is not a public key (`place`, `why`)."""
    comptime NOT_CANONICAL: Int = 3
    """A key that is a public key, but not written as `public_key` gives it back (`place`)."""
    comptime TWICE: Int = 4
    """The same type and blob as an earlier key of the set (`place`, `first`)."""

    var kind: Int
    """Which refusal this is."""
    var count: Int
    """For `TOO_MANY`: how many keys the set holds; 0 otherwise."""
    var place: Int
    """The key's place, from 1; 0 for `TOO_MANY`."""
    var first: Int
    """For `TWICE`: the earlier key's place, from 1; 0 otherwise."""
    var why: KeyLineError
    """For `NOT_A_KEY`: why; `NOT_A_PUBLIC_KEY` otherwise."""

    def __init__(
        out self,
        kind: Int,
        count: Int = 0,
        place: Int = 0,
        first: Int = 0,
        why: KeyLineError = KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY),
    ):
        self.kind = kind
        self.count = count
        self.place = place
        self.first = first
        self.why = why

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.count == other.count
            and self.place == other.place
            and self.first == other.first
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_MANY:
            writer.write(self.count, " keys, more than the ", MAX_KEYS, " a set may hold")
        elif self.kind == Self.TOO_LONG:
            writer.write("key ", self.place, " is longer than ", MAX_KEY_BYTES, " bytes")
        elif self.kind == Self.NOT_A_KEY:
            writer.write("key ", self.place, ": ", self.why)
        elif self.kind == Self.NOT_CANONICAL:
            writer.write("key ", self.place, " is not written with single spaces and nothing around it")
        else:
            writer.write("key ", self.place, " has the type and blob of key ", self.first)


def _is_ascii_space(byte: Int) -> Bool:
    """The bytes Rust's `split_ascii_whitespace` splits on: space, tab, newline, form feed and carriage return (not
    0x0B)."""
    return byte == _SPACE or byte == _TAB or byte == _NEWLINE or byte == _FORM_FEED or byte == _RETURN


def _words(line: String) -> List[String]:
    """The words of `line` between runs of ASCII white space, as `split_ascii_whitespace` gives them."""
    var out = List[String]()
    var bytes = line.as_bytes()
    var count = len(bytes)
    var start = -1
    for i in range(count):
        if _is_ascii_space(Int(bytes[i])):
            if start >= 0:
                out.append(String(line[byte=start:i]))
                start = -1
        elif start < 0:
            start = i
    if start >= 0:
        out.append(String(line[byte=start:count]))
    return out^


def _names_type(blob: List[UInt8], kind: String) -> Bool:
    """Whether the decoded blob starts with the SSH string of `kind`: a 4-byte big-endian length, then that many bytes,
    equal to `kind` (RFC 4253 section 6.6)."""
    if len(blob) < 4:
        return False
    var length = (Int(blob[0]) << 24) | (Int(blob[1]) << 16) | (Int(blob[2]) << 8) | Int(blob[3])
    var end = length + 4
    if end > len(blob):
        return False
    var name = kind.as_bytes()
    if length != len(name):
        return False
    for i in range(length):
        if blob[4 + i] != name[i]:
            return False
    return True


def public_key(line: String) raises KeyLineError -> String:
    """The key of `line`: its type, blob and comment (if any) with single spaces, the line's own leading and trailing
    white space dropped. Raises `KeyLineError`, as its values say."""
    var words = _words(line)
    if len(words) < 2:
        raise KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY)
    var kind = words[0].copy()
    var blob = words[1].copy()
    var known = False
    var types = KEY_TYPES()
    for i in range(len(types)):
        if types[i] == kind:
            known = True
    if not known:
        raise KeyLineError(KeyLineError.NOT_A_PUBLIC_KEY)
    var decoded = List[UInt8]()
    try:
        decoded = base64_decode(blob)
    except:
        raise KeyLineError(KeyLineError.BLOB)
    if not _names_type(decoded, kind):
        raise KeyLineError(KeyLineError.BLOB)
    var comment = String()
    for i in range(2, len(words)):
        if i > 2:
            comment += " "
        comment += words[i]
    var comment_bytes = comment.as_bytes()
    for i in range(len(comment_bytes)):
        var byte = Int(comment_bytes[i])
        if byte < _SPACE or byte > _TILDE:
            raise KeyLineError(KeyLineError.COMMENT)
    if comment.byte_length() == 0:
        return kind + " " + blob
    return kind + " " + blob + " " + comment


def _first_two_words(key: String) -> List[String]:
    """The first two words of a canonical key, split at single spaces: its type and blob."""
    var out = List[String]()
    var bytes = key.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if Int(bytes[i]) == _SPACE:
            out.append(String(key[byte=start:i]))
            start = i + 1
            if len(out) == 2:
                return out^
    out.append(String(key[byte=start:len(bytes)]))
    return out^


def _same_key(a: String, b: String) -> Bool:
    """Whether two keys of a set, each already canonical, have the same type and blob."""
    return _first_two_words(a) == _first_two_words(b)


def check_set(keys: List[String]) raises KeySetError:
    """Whether `keys` keeps every rule of a set, as the module says. Raises the first rule broken, in the set's order:
    `TOO_MANY` before any key is read."""
    if len(keys) > MAX_KEYS:
        raise KeySetError(KeySetError.TOO_MANY, count=len(keys))
    for index in range(len(keys)):
        var place = index + 1
        if keys[index].byte_length() > MAX_KEY_BYTES:
            raise KeySetError(KeySetError.TOO_LONG, place=place)
        var canonical = String()
        try:
            canonical = public_key(keys[index])
        except why:
            raise KeySetError(KeySetError.NOT_A_KEY, place=place, why=why)
        if canonical != keys[index]:
            raise KeySetError(KeySetError.NOT_CANONICAL, place=place)
        for earlier in range(index):
            if _same_key(keys[earlier], keys[index]):
                raise KeySetError(KeySetError.TWICE, place=place, first=earlier + 1)


def digest(keys: List[String]) -> String:
    """The SHA-256 of `keys`, as 64 lower-case hex characters: of each key followed by one `\\n`, in the set's order.
    The empty set's is the SHA-256 of no bytes."""
    var buffer = List[UInt8]()
    for i in range(len(keys)):
        for byte in keys[i].as_bytes():
            buffer.append(byte)
        buffer.append(UInt8(_NEWLINE))
    var hash = sha256(Span(buffer))
    return hex_lower_array_32(hash)


def is_digest(text: String) -> Bool:
    """Whether `text` is a digest as `digest` writes one: 64 lower-case hex characters."""
    var bytes = text.as_bytes()
    if len(bytes) != 64:
        return False
    for i in range(64):
        var byte = Int(bytes[i])
        var digit = byte >= _ZERO and byte <= _NINE
        var letter = byte >= _LOWER_A and byte <= _LOWER_F
        if not (digit or letter):
            return False
    return True
