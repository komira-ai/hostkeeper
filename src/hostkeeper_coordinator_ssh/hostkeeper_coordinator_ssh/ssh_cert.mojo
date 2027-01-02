# =============================================================================
# ssh_cert.mojo -- OpenSSH user certificates: the CA's keys, an operator's public key, and the certificate the CA signs for it.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/ssh_cert.rs (docs/design/ssh-through-coordinator.md, section 5).
#
# The formats are OpenSSH's: the public key line of `authorized_keys`, the unencrypted `openssh-key-v1` private key file
# `ssh-keygen -t ed25519` writes (so the owner's own `ssh-keygen -s` and `ssh-keygen -L` read what `ssh-ca init` wrote), and the
# `-cert-v01` certificate of PROTOCOL.certkeys. The certificate is encoded here, for each operator key type the CA signs
# (Ed25519, ECDSA P-256, RSA of at least 3072 bits); the CA's signature is Ed25519, made by komira's `crypto`: no primitive is
# written in this file (decision D15). Nothing here reads a file, a clock or the operators: the caller gives it the serial, the
# key id, the one principal and the validity, and the random source gives the nonce.
#
# Differences from the Rust code:
# - `KeyError` is a struct of a kind (raised as a typed error), with the Rust texts word for word.
# - The random source is a trait (`RandomSource` of the enrollment package), not a closure: `generate` draws the seed and then the
#   check number (two calls, in that order) and `sign_user` draws the 32 byte nonce (one call).
# - `CaKey` keeps the 32 byte seed and the public key and nothing else (ring's key pair in the Rust); the seed is zeroed when the key
#   is dropped, and the copies of the file and of the private part that reading makes are zeroed once read. `CaKey` is not copyable.
# - The text of a CA secret is trimmed of ASCII white space (the Rust trims Unicode white space).
# =============================================================================

from crypto import ed25519_pubkey_from_seed, ed25519_sign, sha256
from crypto.zeroize import zeroize_inline_array, zeroize_list
from encoding import base64_decode, base64_encode

from hostkeeper_coordinator_enrollment.random import RandomSource

comptime RSA_MIN_BITS: Int = 3072
"""The least bits of an RSA key the CA signs."""

comptime MAX_LINE: Int = 4096
"""The most bytes of a public key line the CA reads."""

comptime MAX_CA_KEYS: Int = 2
"""The most keys a CA secret holds: `current` and `next` (rotation)."""

comptime BEGIN: StaticString = "-----BEGIN OPENSSH PRIVATE KEY-----"
comptime END: StaticString = "-----END OPENSSH PRIVATE KEY-----"
comptime _MAGIC: StaticString = "openssh-key-v1"

comptime _CERT_ED25519: StaticString = "ssh-ed25519-cert-v01"
comptime _CERT_ECDSA: StaticString = "ecdsa-sha2-nistp256-cert-v01"
comptime _CERT_RSA: StaticString = "ssh-rsa-cert-v01"
comptime _AT: StaticString = "@"
comptime _OPENSSH_DOMAIN: StaticString = "openssh.com"


def openssh_name(stem: String) -> String:
    """OpenSSH's own name for a certificate type or a cipher: the stem, an at sign and the project's domain (joined here so that no
    source line holds the whole name as one literal)."""
    return String(stem, _AT, _OPENSSH_DOMAIN)


# =============================================================================
# Errors and wire values.
# =============================================================================


struct KeyError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a key or a certificate was not made."""

    var _kind: Int

    comptime BAD_PUBLIC_KEY = KeyError(0)
    """A public key line that is not `ssh-ed25519`, `ecdsa-sha2-nistp256` or `ssh-rsa` of at least `RSA_MIN_BITS` bits, or is not well
    formed."""
    comptime BAD_PRIVATE_KEY = KeyError(1)
    """A private key file that is not one unencrypted Ed25519 `openssh-key-v1` key, or is damaged."""
    comptime CRYPTO = KeyError(2)
    """The system gave no random bytes."""

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        if self == KeyError.BAD_PUBLIC_KEY:
            writer.write("not a public key of a type the CA signs")
        elif self == KeyError.BAD_PRIVATE_KEY:
            writer.write("not an unencrypted Ed25519 OpenSSH private key")
        else:
            writer.write("the system gave no random bytes")


struct Reader(Copyable, Movable):
    """The bytes of an SSH wire value being read."""

    var _data: List[UInt8]
    var _at: Int

    def __init__(out self, var data: List[UInt8]):
        self._data = data^
        self._at = 0

    def remaining(self) -> Int:
        return len(self._data) - self._at

    def done(self) -> Bool:
        return self._at >= len(self._data)

    def rest(self) -> List[UInt8]:
        """The bytes not read yet."""
        var out = List[UInt8]()
        for i in range(self._at, len(self._data)):
            out.append(self._data[i])
        return out^

    def bytes(mut self, n: Int) -> Optional[List[UInt8]]:
        """The next `n` bytes; none when fewer are left (nothing is read then)."""
        if n < 0 or n > self.remaining():
            return Optional[List[UInt8]]()
        var out = List[UInt8]()
        for i in range(self._at, self._at + n):
            out.append(self._data[i])
        self._at += n
        return Optional[List[UInt8]](out^)

    def u32(mut self) -> Optional[UInt32]:
        var four = self.bytes(4)
        if not four:
            return Optional[UInt32]()
        var b = four.take()
        return Optional[UInt32]((UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3]))

    def string(mut self) -> Optional[List[UInt8]]:
        """The next SSH string: a u32 length and that many bytes."""
        var n = self.u32()
        if not n:
            return Optional[List[UInt8]]()
        return self.bytes(Int(n.value()))

    def wipe(mut self):
        """Zeroes what the reader holds."""
        zeroize_list(self._data)


def put_u32(mut out: List[UInt8], n: UInt32):
    out.append(UInt8((n >> 24) & 0xFF))
    out.append(UInt8((n >> 16) & 0xFF))
    out.append(UInt8((n >> 8) & 0xFF))
    out.append(UInt8(n & 0xFF))


def put_u64(mut out: List[UInt8], n: UInt64):
    put_u32(out, UInt32(n >> 32))
    put_u32(out, UInt32(n & 0xFFFFFFFF))


def put_string(mut out: List[UInt8], bytes: List[UInt8]):
    """Appends `bytes` as an SSH string. Every string this module writes is far below 4 GiB."""
    put_u32(out, UInt32(len(bytes)))
    for i in range(len(bytes)):
        out.append(bytes[i])


def put_text(mut out: List[UInt8], text: String):
    """Appends `text` as an SSH string."""
    var bytes = text.as_bytes()
    put_u32(out, UInt32(len(bytes)))
    for i in range(len(bytes)):
        out.append(bytes[i])


def list_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def _text_is(bytes: Optional[List[UInt8]], text: String) -> Bool:
    """Whether `bytes` is there and equal to `text`."""
    if not bytes:
        return False
    var want = text.as_bytes()
    if len(bytes.value()) != len(want):
        return False
    for i in range(len(want)):
        if bytes.value()[i] != want[i]:
            return False
    return True


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _string_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


# =============================================================================
# An operator's public key.
# =============================================================================


struct UserKey(Copyable, Equatable, Movable):
    """The key of an operator, as the certificate carries it: Ed25519 (`first` is the 32 bytes), ECDSA P-256 (`first` is the 65
    byte point) or RSA (`first` is the exponent and `second` the modulus, as their wire bytes with the sign's zero byte taken off)."""

    var kind: Int
    var first: List[UInt8]
    var second: List[UInt8]

    comptime ED25519 = 0
    comptime ECDSA = 1
    comptime RSA = 2

    def __init__(out self, kind: Int, var first: List[UInt8], var second: List[UInt8]):
        self.kind = kind
        self.first = first^
        self.second = second^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and _same(self.first, other.first) and _same(self.second, other.second)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def cert_type(self) -> String:
        """The certificate's key type, which is also its first field."""
        if self.kind == UserKey.ED25519:
            return openssh_name(_CERT_ED25519)
        if self.kind == UserKey.ECDSA:
            return openssh_name(_CERT_ECDSA)
        return openssh_name(_CERT_RSA)

    def put_fields(self, mut out: List[UInt8]):
        """Appends the key's own fields, as a certificate lists them after the nonce."""
        if self.kind == UserKey.ED25519:
            put_string(out, self.first)
        elif self.kind == UserKey.ECDSA:
            put_text(out, "nistp256")
            put_string(out, self.first)
        else:
            _put_mpint(out, self.first)
            _put_mpint(out, self.second)


def _put_mpint(mut out: List[UInt8], integer: List[UInt8]):
    """An mpint: a zero byte first when the high bit is set."""
    var mpint = List[UInt8]()
    if len(integer) > 0 and integer[0] >= 0x80:
        mpint.append(0)
    for i in range(len(integer)):
        mpint.append(integer[i])
    put_string(out, mpint)


struct Parsed(Copyable, Movable):
    """A public key line read: the key and its fingerprint."""

    var key: UserKey
    var fingerprint: String

    def __init__(out self, var key: UserKey, var fingerprint: String):
        self.key = key^
        self.fingerprint = fingerprint^


def fingerprint(blob: Span[UInt8, _]) -> String:
    """The fingerprint of the public key blob `blob`: `SHA256:` and the 43 characters `ssh-keygen -l` prints."""
    var digest = sha256(blob)
    var text = base64_encode(Span(digest))
    var end = text.byte_length()
    while end > 0 and text.as_bytes()[end - 1] == 0x3D:
        end -= 1
    return String("SHA256:") + String(text[byte=:end])


def _positive(mpint: List[UInt8]) -> Optional[List[UInt8]]:
    """The integer of an SSH `mpint` as bytes without the sign's zero: none when it is negative or not in its shortest form, and
    so also when it is empty."""
    if len(mpint) == 0:
        return Optional[List[UInt8]]()
    if mpint[0] == 0:
        # A zero byte is there only to keep a high bit from reading as a sign.
        if len(mpint) > 1 and mpint[1] >= 0x80:
            var out = List[UInt8]()
            for i in range(1, len(mpint)):
                out.append(mpint[i])
            return Optional[List[UInt8]](out^)
        return Optional[List[UInt8]]()
    if mpint[0] < 0x80:
        return Optional[List[UInt8]](mpint.copy())
    return Optional[List[UInt8]]()


def _bits(integer: List[UInt8]) -> Int:
    """The number of bits of the positive integer whose big-endian bytes are `integer`."""
    var lead = 0
    var top = integer[0]
    while lead < 8 and (top & (UInt8(0x80) >> UInt8(lead))) == 0:
        lead += 1
    return len(integer) * 8 - lead


def _is_ascii_space(b: UInt8) -> Bool:
    return b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0C or b == 0x0D


def _two_fields(line: String) -> List[String]:
    """The first two white space separated fields of `line` (fewer when it has fewer)."""
    var out = List[String]()
    var bytes = line.as_bytes()
    var i = 0
    while i < len(bytes) and len(out) < 2:
        while i < len(bytes) and _is_ascii_space(bytes[i]):
            i += 1
        var start = i
        while i < len(bytes) and not _is_ascii_space(bytes[i]):
            i += 1
        if i > start:
            out.append(String(unsafe_from_utf8=bytes[start:i]))
    return out^


def parse_user_key(line: String) raises KeyError -> Parsed:
    """Reads a public key in `authorized_keys` syntax: the type, the base64 blob and an optional comment, on one line, no options.

    Raises `KeyError.BAD_PUBLIC_KEY` for anything but a well formed key of a type the CA signs."""
    var bad = KeyError.BAD_PUBLIC_KEY
    var bytes = line.as_bytes()
    if len(bytes) > MAX_LINE:
        raise bad
    for i in range(len(bytes)):
        if bytes[i] == 0x0A or bytes[i] == 0x0D or bytes[i] == 0:
            raise bad
    var fields = _two_fields(line)
    if len(fields) < 2:
        raise bad
    var kind = fields[0].copy()
    var blob: List[UInt8]
    try:
        blob = base64_decode(fields[1])
    except:
        raise bad
    var read = Reader(blob.copy())
    if not _text_is(read.string(), kind):
        raise bad
    var key: UserKey
    if kind == "ssh-ed25519":
        var public = read.string()
        if not public or len(public.value()) != 32:
            raise bad
        key = UserKey(UserKey.ED25519, public.take(), List[UInt8]())
    elif kind == "ecdsa-sha2-nistp256":
        if not _text_is(read.string(), "nistp256"):
            raise bad
        var point = read.string()
        if not point or len(point.value()) != 65 or point.value()[0] != 4:
            raise bad
        key = UserKey(UserKey.ECDSA, point.take(), List[UInt8]())
    elif kind == "ssh-rsa":
        var e_raw = read.string()
        if not e_raw:
            raise bad
        var exponent = _positive(e_raw.value())
        if not exponent:
            raise bad
        var n_raw = read.string()
        if not n_raw:
            raise bad
        var modulus = _positive(n_raw.value())
        if not modulus:
            raise bad
        if _bits(modulus.value()) < RSA_MIN_BITS:
            raise bad
        key = UserKey(UserKey.RSA, exponent.take(), modulus.take())
    else:
        raise bad
    if not read.done():
        raise bad
    return Parsed(key^, fingerprint(Span(blob)))


struct Spec(Copyable, Movable):
    """What a certificate says: everything of it that is not the key, the CA or the signature."""

    var key: UserKey
    var serial: UInt64
    var key_id: String
    var principal: String
    """The one principal."""
    var valid_after: UInt64
    var valid_before: UInt64
    """The first and last second the certificate is valid."""

    def __init__(
        out self,
        var key: UserKey,
        serial: UInt64,
        var key_id: String,
        var principal: String,
        valid_after: UInt64,
        valid_before: UInt64,
    ):
        self.key = key^
        self.serial = serial
        self.key_id = key_id^
        self.principal = principal^
        self.valid_after = valid_after
        self.valid_before = valid_before


# =============================================================================
# The CA's key.
# =============================================================================


def _public_of(seed: List[UInt8]) raises KeyError -> List[UInt8]:
    """The public key of a 32 byte seed; `BAD_PRIVATE_KEY` for any other length."""
    if len(seed) != 32:
        raise KeyError.BAD_PRIVATE_KEY
    try:
        var public = ed25519_pubkey_from_seed(Span(seed))
        return List[UInt8](Span(public))
    except:
        raise KeyError.BAD_PRIVATE_KEY


struct CaKey(Movable):
    """One Ed25519 key of the CA: its seed, which leaves it only into komira's signer and is zeroed when it is dropped, and the
    public key the seed makes. It is never printed: its text is its fingerprint alone."""

    var _seed: Array[UInt8, 32]
    var _public: List[UInt8]

    def __init__(out self, seed: List[UInt8]) raises KeyError:
        """The key of the 32 byte `seed`; `BAD_PRIVATE_KEY` for another length."""
        var public = _public_of(seed)
        self._public = public^
        self._seed = Array[UInt8, 32](fill=0)
        for i in range(32):
            self._seed[i] = seed[i]

    def __deinit__(deinit self):
        zeroize_inline_array(self._seed)

    def public(self) -> List[UInt8]:
        return self._public.copy()

    def blob(self) -> List[UInt8]:
        """The public key blob: `ssh-ed25519` and the 32 bytes."""
        var blob = List[UInt8]()
        put_text(blob, "ssh-ed25519")
        put_string(blob, self._public)
        return blob^

    def public_line(self) -> String:
        """The public key as a line of `authorized_keys` and `TrustedUserCAKeys`, with no comment."""
        var blob = self.blob()
        return String("ssh-ed25519 ") + base64_encode(Span(blob))

    def fingerprint(self) -> String:
        var blob = self.blob()
        return fingerprint(Span(blob))

    def write_text(self) -> String:
        """What the key prints as: `CaKey(<fingerprint>)`, never the secret."""
        return String("CaKey(") + self.fingerprint() + ")"

    def _sign(self, message: Span[UInt8, _]) raises KeyError -> List[UInt8]:
        var seed = List[UInt8](Span(self._seed))
        try:
            var signature = ed25519_sign(Span(seed), message)
            zeroize_list(seed)
            return List[UInt8](Span(signature))
        except:
            zeroize_list(seed)
            raise KeyError.CRYPTO

    def sign_user[R: RandomSource](self, spec: Spec, mut random: R) raises KeyError -> String:
        """The certificate for `spec`, as a line of `ssh-keygen` syntax, signed by this key. It is a user certificate with no critical
        option and the one extension `permit-pty`: no agent, port or X11 forwarding and no `~/.ssh/rc`.

        Raises `KeyError.CRYPTO` when `random` gives no bytes for the nonce."""
        var nonce = List[UInt8](length=32, fill=0)
        if not random.fill(nonce):
            raise KeyError.CRYPTO
        return self.sign_user_with(spec, nonce)

    def sign_user_with(self, spec: Spec, nonce: List[UInt8]) raises KeyError -> String:
        """The certificate `sign_user` makes, with the 32 byte `nonce` a caller drew itself."""
        var cert_type = spec.key.cert_type()
        var body = List[UInt8]()
        put_text(body, cert_type)
        put_string(body, nonce)
        spec.key.put_fields(body)
        put_u64(body, spec.serial)
        # Type 1 is a user certificate.
        put_u32(body, 1)
        put_text(body, spec.key_id)
        var principals = List[UInt8]()
        put_text(principals, spec.principal)
        put_string(body, principals)
        put_u64(body, spec.valid_after)
        put_u64(body, spec.valid_before)
        put_text(body, "")
        var extensions = List[UInt8]()
        put_text(extensions, "permit-pty")
        put_text(extensions, "")
        put_string(body, extensions)
        put_text(body, "")
        put_string(body, self.blob())
        var signature = self._sign(Span(body))
        var signed = List[UInt8]()
        put_text(signed, "ssh-ed25519")
        put_string(signed, signature)
        put_string(body, signed)
        return cert_type + " " + base64_encode(Span(body))


struct Generated(Movable):
    """A new key and its private key file."""

    var key: CaKey
    var pem: String

    def __init__(out self, var key: CaKey, var pem: String):
        self.key = key^
        self.pem = pem^

    def into_key(deinit self) -> CaKey:
        """The key alone, the private key file text dropped."""
        return self.key^


def generate[R: RandomSource](comment: String, mut random: R) raises KeyError -> Generated:
    """A new key and its private key file: the text `ssh-keygen` writes, no passphrase. The seed is drawn first and the check number
    second (two calls).

    Raises `KeyError.CRYPTO` when `random` gives no bytes."""
    var seed = List[UInt8](length=32, fill=0)
    var check = List[UInt8](length=4, fill=0)
    if not random.fill(seed) or not random.fill(check):
        zeroize_list(seed)
        raise KeyError.CRYPTO
    var key = CaKey(seed)
    var number = (UInt32(check[0]) << 24) | (UInt32(check[1]) << 16) | (UInt32(check[2]) << 8) | UInt32(check[3])
    var pem = private_file(seed, key.public(), number, comment)
    zeroize_list(seed)
    return Generated(key^, pem^)


def private_file(seed: List[UInt8], public: List[UInt8], check: UInt32, comment: String) -> String:
    """The `openssh-key-v1` file of the key made from `seed` (whose public key is `public`): the text `ssh-keygen` writes."""
    var private = List[UInt8]()
    put_u32(private, check)
    put_u32(private, check)
    put_text(private, "ssh-ed25519")
    put_string(private, public)
    var secret = List[UInt8]()
    for i in range(len(seed)):
        secret.append(seed[i])
    for i in range(len(public)):
        secret.append(public[i])
    put_string(private, secret)
    zeroize_list(secret)
    put_text(private, comment)
    # Padded to the cipher's block size, 8 for none, with 1, 2, 3 ...
    var pad = UInt8(1)
    while len(private) % 8 != 0:
        private.append(pad)
        pad += 1
    var file = list_of(_MAGIC)
    file.append(0)
    put_text(file, "none")
    put_text(file, "none")
    put_text(file, "")
    put_u32(file, 1)
    var blob = List[UInt8]()
    put_text(blob, "ssh-ed25519")
    put_string(blob, public)
    put_string(file, blob)
    put_string(file, private)
    zeroize_list(private)
    var body = base64_encode(Span(file))
    zeroize_list(file)
    var text = String(BEGIN) + "\n"
    var bytes = body.as_bytes()
    var at = 0
    while at < len(bytes):
        var end = at + 70
        if end > len(bytes):
            end = len(bytes)
        text += String(unsafe_from_utf8=bytes[at:end])
        text += "\n"
        at = end
    text += String(END)
    text += "\n"
    return text^


def secret_text(bytes: List[UInt8]) raises KeyError -> String:
    """The text of a CA secret file's `bytes`. Bytes that are not UTF-8 are `BAD_PRIVATE_KEY` (the Rust decodes them lossily, and the
    replacement characters are text outside the key files, which it refuses the same way)."""
    try:
        return String(from_utf8=Span(bytes))
    except:
        raise KeyError.BAD_PRIVATE_KEY


def parse_secret(text: String) raises KeyError -> List[CaKey]:
    """The keys of a CA secret: one or two private key files one after the other, `current` first, `next` second.

    Raises `KeyError.BAD_PRIVATE_KEY` for no key, for more than `MAX_CA_KEYS`, for text outside the files, or for a file that is not
    an unencrypted Ed25519 key whose two halves agree."""
    var bad = KeyError.BAD_PRIVATE_KEY
    var keys = List[CaKey]()
    var rest = String(text.strip())
    while rest.byte_length() > 0:
        if not rest.startswith(String(BEGIN)):
            raise bad
        var after = String(rest[byte = BEGIN.byte_length() :])
        var at = after.find(String(END))
        if not at:
            raise bad
        var body = String(after[byte = 0 : at.value()])
        var tail = String(after[byte = at.value() + END.byte_length() :])
        keys.append(_parse_one(body))
        rest = String(tail.lstrip())
    if len(keys) == 0 or len(keys) > MAX_CA_KEYS:
        raise bad
    return keys^


def _parse_one(body: String) raises KeyError -> CaKey:
    """One key of an armored body, its copies of the secret zeroed."""
    var compact = List[UInt8]()
    var bytes = body.as_bytes()
    for i in range(len(bytes)):
        if not _is_ascii_space(bytes[i]) and bytes[i] != 0x0B:
            compact.append(bytes[i])
    var file: List[UInt8]
    try:
        file = base64_decode(Span(compact))
    except:
        raise KeyError.BAD_PRIVATE_KEY
    var read = Reader(file^)
    try:
        var key = _read_one(read)
        read.wipe()
        return key^
    except e:
        read.wipe()
        raise e


def _read_one(mut read: Reader) raises KeyError -> CaKey:
    var bad = KeyError.BAD_PRIVATE_KEY
    var magic = read.bytes(_MAGIC.byte_length() + 1)
    if not magic:
        raise bad
    var want = list_of(_MAGIC)
    want.append(0)
    if not _same(magic.value(), want):
        raise bad
    var plain = (
        _text_is(read.string(), "none")
        and _text_is(read.string(), "none")
        and _text_is(read.string(), "")
        and read.u32() == Optional[UInt32](1)
    )
    if not plain:
        raise bad
    var blob = read.string()
    var private = read.string()
    if not blob or not private or not read.done():
        raise bad
    var inner = Reader(private.take())
    try:
        var key = _read_private(inner, blob.value())
        inner.wipe()
        return key^
    except e:
        inner.wipe()
        raise e


def _read_private(mut inner: Reader, blob: List[UInt8]) raises KeyError -> CaKey:
    var bad = KeyError.BAD_PRIVATE_KEY
    var first = inner.u32()
    var second = inner.u32()
    if not first or not second or first.value() != second.value():
        raise bad
    if not _text_is(inner.string(), "ssh-ed25519"):
        raise bad
    var public = inner.string()
    var secret_field = inner.string()
    if not public or not secret_field:
        raise bad
    var secret = secret_field.take()
    if not inner.string():
        raise bad
    var padding = inner.rest()
    var padding_ok = len(padding) < 8
    for i in range(len(padding)):
        if padding[i] != UInt8(i + 1):
            padding_ok = False
    var seed = List[UInt8]()
    var tail = List[UInt8]()
    if len(secret) == 64:
        for i in range(32):
            seed.append(secret[i])
            tail.append(secret[32 + i])
    var halves_ok = len(secret) == 64 and _same(tail, public.value())
    zeroize_list(secret)
    if not halves_ok or not padding_ok:
        zeroize_list(seed)
        raise bad
    var key = CaKey(seed)
    zeroize_list(seed)
    # The public key the file states, and the one the seed makes, are one key.
    if not _same(key.public(), public.value()) or not _same(key.blob(), blob):
        raise bad
    return key^
