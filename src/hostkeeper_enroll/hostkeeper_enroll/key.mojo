# =============================================================================
# key.mojo -- the host's key: a P-256 key made on the host from the operating
# system's random bytes, kept as PKCS#8 DER in the pki directory and never sent
# anywhere.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/key.rs. Its signatures are
# deterministic (RFC 6979), so the PKCS#10 request made from one key is the same
# bytes every time: a daemon that restarts reposts the same request.
#
# Where the port differs from the Rust, because komira differs: the key is
# komira's `P256PrivateKey` (aws-lc), made from the SEC1 form of the drawn
# scalar; the request is komira's `csr_build` (its subject is the one
# commonName `host:pending`, and it carries an empty extensionRequest attribute,
# which the CA's profile ignores); the signature is komira's
# `ecdsa_p256_sign_deterministic` over the scalar read out of the PKCS#8 bytes,
# written as DER by `_der.ecdsa_der`. The text after the colon of a
# `KeyError.unreadable` and of the entropy error is komira's, not RustCrypto's
# and not the `getrandom` crate's.
# =============================================================================

from crypto import system_entropy, zeroize_list
from crypto.cert import P256PrivateKey, csr_build
from crypto.ecdsa_p256 import ecdsa_p256_sign_deterministic
from encoding import pem_encode

from hostkeeper_enroll._der import ecdsa_der, pkcs8_der_with_public, pkcs8_scalar, scalar_is_valid, sec1_der
from hostkeeper_enroll.wire import RequestId

comptime REQUEST_SUBJECT = "host:pending"
"""The common name of every request this key makes. The CA holds a request to a subject of exactly one `CN=host:<id>` and
refuses any other, an empty one included; the host id is assigned at approval, and the CA never takes it from the request:
the certificate's subject is always the approved id."""

comptime KEY_DRAWS = 8
"""How many times random bytes are drawn for a key before giving up. A draw fails only when its 32 bytes are not a P-256
scalar (zero or at least the group order), about once in 2^32 draws."""


struct EntropyError(Copyable, Equatable, Movable, Writable):
    """The operating system had no random bytes to give."""

    var message: String
    """Why, as the source says it (the text after the colon)."""

    def __init__(out self, message: String):
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("the operating system gave no random bytes: ", self.message)


trait Entropy(Deinitable, Movable):
    """Random bytes for the host's key."""

    def fill(mut self, mut buf: List[UInt8]) raises EntropyError:
        """Fills `buf`, whatever it held, with random bytes."""
        ...


struct OsEntropy(Copyable, Entropy, Movable):
    """The operating system's random bytes: komira's `system_entropy` (aws-lc `RAND_bytes`, seeded from the system)."""

    def __init__(out self):
        pass

    def fill(mut self, mut buf: List[UInt8]) raises EntropyError:
        try:
            system_entropy(Span(buf))
        except e:
            raise EntropyError(String(e))


struct KeyError(Copyable, Equatable, Movable, Writable):
    """Why the host key could not be made, read or used."""

    comptime ENTROPY: Int = 0
    """The operating system gave no random bytes: writes as the entropy error does."""
    comptime NO_KEY: Int = 1
    """`KEY_DRAWS` draws gave no P-256 key."""
    comptime UNREADABLE: Int = 2
    """The key on disk is not a P-256 PKCS#8 key."""
    comptime ENCODE: Int = 3
    """The key could not be encoded."""
    var kind: Int
    """One of the constants."""
    var entropy: EntropyError
    """The cause of `ENTROPY`."""
    var message: String
    """The text of `UNREADABLE` and `ENCODE`."""

    def __init__(out self, kind: Int, entropy: EntropyError, message: String):
        self.kind = kind
        self.entropy = entropy.copy()
        self.message = message.copy()

    @staticmethod
    def from_entropy(cause: EntropyError) -> Self:
        """An entropy error, converted as `#[from]` does."""
        return Self(Self.ENTROPY, cause, String())

    @staticmethod
    def no_key() -> Self:
        """`KEY_DRAWS` draws gave no key."""
        return Self(Self.NO_KEY, EntropyError(String()), String())

    @staticmethod
    def unreadable(message: String) -> Self:
        """The key on disk is not a P-256 PKCS#8 key, for the reason `message`."""
        return Self(Self.UNREADABLE, EntropyError(String()), message)

    @staticmethod
    def encode(message: String) -> Self:
        """The key could not be encoded, for the reason `message`."""
        return Self(Self.ENCODE, EntropyError(String()), message)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ENTROPY:
            writer.write(self.entropy)
        elif self.kind == Self.NO_KEY:
            writer.write(String(KEY_DRAWS), " draws of random bytes gave no P-256 key")
        elif self.kind == Self.UNREADABLE:
            writer.write("the key on disk is not a P-256 PKCS#8 key: ", self.message)
        else:
            writer.write("the key could not be encoded: ", self.message)


struct HostKey(Movable):
    """The host's P-256 key. Made public here for the package's fakes and tests; the daemon holds it only through the enroller."""

    var _key: P256PrivateKey
    var _spki: List[UInt8]

    def __init__(out self, var key: P256PrivateKey, var spki: List[UInt8]):
        self._key = key^
        self._spki = spki^

    @staticmethod
    def _of(var key: P256PrivateKey) raises KeyError -> HostKey:
        var spki: List[UInt8]
        try:
            spki = key.public_key_der()
        except e:
            raise KeyError.encode(String(e))
        return HostKey(key^, spki^)

    @staticmethod
    def generate[E: Entropy](mut entropy: E) raises KeyError -> HostKey:
        """A new key from `entropy`: up to `KEY_DRAWS` draws of 32 bytes, the first that is a P-256 scalar is the key. The
        scratch buffer is wiped after each draw."""
        var bytes = List[UInt8](length=32, fill=0)
        for _ in range(KEY_DRAWS):
            try:
                entropy.fill(bytes)
            except cause:
                zeroize_list(bytes)
                raise KeyError.from_entropy(cause)
            var drawn = Optional[P256PrivateKey]()
            if scalar_is_valid(Span(bytes)):
                var sec1 = sec1_der(Span(bytes))
                try:
                    var pem = pem_encode("EC PRIVATE KEY", Span(sec1))
                    drawn = Optional[P256PrivateKey](P256PrivateKey.from_pem(pem))
                except e:
                    zeroize_list(sec1)
                    zeroize_list(bytes)
                    raise KeyError.encode(String(e))
                zeroize_list(sec1)
            zeroize_list(bytes)
            if drawn:
                return Self._of(drawn.take())
        raise KeyError.no_key()

    @staticmethod
    def from_pkcs8(der: Span[UInt8, _]) raises KeyError -> HostKey:
        """The key whose PKCS#8 DER is `der`."""
        var key: P256PrivateKey
        try:
            key = P256PrivateKey.from_pkcs8_der(der)
        except e:
            raise KeyError.unreadable(String(e))
        return Self._of(key^)

    def pkcs8_der(self) -> List[UInt8]:
        """The key as PKCS#8 DER, for the pki directory, in RustCrypto's 138-byte encoding (the public key included) so the
        Rust store reads what this one writes and the reverse. A key whose scalar cannot be read gives komira's own form."""
        var plain = self._key.pkcs8_der()
        try:
            var scalar = pkcs8_scalar(Span(plain))
            var point = Span(self._spki)[len(self._spki) - 65 :]
            var out = pkcs8_der_with_public(Span(scalar), point)
            zeroize_list(scalar)
            zeroize_list(plain)
            return out^
        except:
            return plain^

    def spki_der(self) -> List[UInt8]:
        """The DER SubjectPublicKeyInfo of the key."""
        return self._spki.copy()

    def request_id(self) -> RequestId:
        """The id of an enrollment request for this key."""
        return RequestId.of_spki(Span(self._spki))

    def csr_der(self) raises KeyError -> List[UInt8]:
        """A PKCS#10 request (DER) for this key, with the subject `CN=host:pending`: the CA names the host. The same bytes
        every time."""
        try:
            return csr_build(self._key, REQUEST_SUBJECT)
        except e:
            raise KeyError.encode(String(e))

    def sign(self, message: Span[UInt8, _]) raises KeyError -> List[UInt8]:
        """An ECDSA P-256/SHA-256 signature (DER) over `message`, deterministic. The copy of the scalar made for the
        signature is wiped."""
        var pkcs8 = self._key.pkcs8_der()
        var scalar: List[UInt8]
        try:
            scalar = pkcs8_scalar(Span(pkcs8))
        except e:
            zeroize_list(pkcs8)
            raise KeyError.encode(String(e))
        zeroize_list(pkcs8)
        try:
            var rs = ecdsa_p256_sign_deterministic(Span(scalar), message)
            zeroize_list(scalar)
            return ecdsa_der(Span(rs))
        except e:
            zeroize_list(scalar)
            raise KeyError.encode(String(e))
