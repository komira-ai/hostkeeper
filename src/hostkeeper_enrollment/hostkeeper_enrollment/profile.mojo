# =============================================================================
# profile.mojo -- the profile a certificate request is held to (design 4.4 and
# 5.7).
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/ca/profile.rs. A request is
# accepted only when all of these hold, and the first it breaks is the refusal:
#
# - it is at most `MAX_CSR_BYTES`;
# - it is one DER PKCS#10 request, with nothing after it;
# - its key is an ECDSA P-256 key in uncompressed form (the raw bytes of its
#   SubjectPublicKeyInfo are held to the one 91-byte form): any other key type
#   or curve is `key_not_p256`;
# - its self-signature verifies as ECDSA P-256 with SHA-256 under that key;
# - its subject is one attribute, a common name `host:<id>` where `<id>` matches
#   the host-id grammar. The id is assigned at approval, so a daemon sends the
#   placeholder `host:pending`; the CA never takes the id from the request.
#
# Requested extensions are allowed in a request and ignored: the CA never copies
# one into a certificate. No clock is read here. komira's `csr_parse` reads the
# request and checks its signature; the raw key bytes are walked out of the DER
# (`_der.mojo`) because komira re-encodes the key.
# =============================================================================

from crypto.cert import CertificateRequest, csr_parse
from crypto.ecdsa_p256 import ecdsa_p256_verify

from hostkeeper_enrollment._der import ecdsa_signature_rs, request_spki
from hostkeeper_enrollment.names import HostId, KeyHash

comptime MAX_CSR_BYTES = 4096
"""The largest request accepted, in bytes. A P-256 request without extensions is about 250 bytes."""

comptime _P256_SPKI_LEN = 91
"""The length of the SubjectPublicKeyInfo of an uncompressed ECDSA P-256 key."""

comptime _P256_POINT_AT = 26
"""Where the point (`0x04`, x, y) starts in it."""

def _p256_spki_prefix() -> List[UInt8]:
    """The first 27 bytes of every DER SubjectPublicKeyInfo of an uncompressed ECDSA P-256 key: SEQUENCE { SEQUENCE {
    id-ecPublicKey, prime256v1 }, BIT STRING { 0x04, ... } }. The 64 bytes of the point's coordinates follow.
    """
    return [
        0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01, 0x06,
        0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04,
    ]


struct CsrDefect(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What is wrong with a request that is `bad_csr`."""

    comptime TOO_LARGE: Int = 0
    """Larger than `MAX_CSR_BYTES`."""

    comptime NOT_DER: Int = 1
    """Not one DER PKCS#10 request, or bytes after it."""

    comptime SIGNATURE: Int = 2
    """The self-signature does not verify under the request's key."""

    comptime SUBJECT: Int = 3
    """The subject is not exactly one common name `host:<id>` with a valid id."""

    var kind: Int
    """One of the constants."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.TOO_LARGE:
            writer.write("the request is larger than 4096 bytes")
        elif self.kind == Self.NOT_DER:
            writer.write("the request is not one DER PKCS#10 request")
        elif self.kind == Self.SIGNATURE:
            writer.write("the request's self-signature does not verify")
        else:
            writer.write("the subject is not one common name host:<id>")


struct ProfileError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a request does not meet the profile. Closed: every refusal is one of these."""

    comptime BAD_CSR: Int = 0
    """The request is not one the CA reads (`bad_csr`); `defect` says why."""

    comptime KEY_NOT_P256: Int = 1
    """The key is not an uncompressed ECDSA P-256 key (`key_not_p256`)."""

    var kind: Int
    """One of the constants."""
    var defect: CsrDefect
    """What is wrong with a `BAD_CSR` request."""

    def __init__(out self, kind: Int, defect: CsrDefect):
        self.kind = kind
        self.defect = defect

    @staticmethod
    def bad_csr(defect: CsrDefect) -> Self:
        """The refusal of a request that is `defect`."""
        return Self(Self.BAD_CSR, defect)

    @staticmethod
    def key_not_p256() -> Self:
        """The refusal of a key that is not an uncompressed ECDSA P-256 key."""
        return Self(Self.KEY_NOT_P256, CsrDefect(CsrDefect.NOT_DER))

    def token(self) -> String:
        """The refusal token the coordinator answers with."""
        if self.kind == Self.BAD_CSR:
            return String("bad_csr")
        return String("key_not_p256")

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and (self.kind != Self.BAD_CSR or self.defect == other.defect)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.BAD_CSR:
            writer.write("bad_csr: ", self.defect)
        else:
            writer.write("key_not_p256: the key is not an uncompressed ECDSA P-256 key")


struct P256Key(Copyable, Equatable, Movable, Writable):
    """An uncompressed ECDSA P-256 public key, as its DER SubjectPublicKeyInfo."""

    var _spki: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """For `from_spki` alone, with the 91-byte form."""
        self._spki = _checked.copy()

    @staticmethod
    def from_spki(spki_der: Span[UInt8, _]) raises ProfileError -> P256Key:
        """The key whose DER SubjectPublicKeyInfo is `spki_der`, or `ProfileError.KEY_NOT_P256` when it is not an
        uncompressed P-256 key.
        """
        if len(spki_der) == _P256_SPKI_LEN:
            var prefixed = True
            var prefix = _p256_spki_prefix()
            for i in range(len(prefix)):
                if spki_der[i] != prefix[i]:
                    prefixed = False
                    break
            if prefixed:
                var copy = List[UInt8]()
                for i in range(len(spki_der)):
                    copy.append(spki_der[i])
                return P256Key(_checked=copy)
        raise ProfileError.key_not_p256()

    def spki_der(self) -> List[UInt8]:
        """The DER SubjectPublicKeyInfo."""
        return self._spki.copy()

    def key_hash(self) -> KeyHash:
        """The SHA-256 of the SubjectPublicKeyInfo: the id of a request for this key."""
        return KeyHash.of_spki(Span(self._spki))

    def point(self) -> List[UInt8]:
        """The point, `0x04` followed by x and y."""
        var out = List[UInt8]()
        for i in range(_P256_POINT_AT, _P256_SPKI_LEN):
            out.append(self._spki[i])
        return out^

    def verify(self, message: Span[UInt8, _], signature_der: Span[UInt8, _]) -> Bool:
        """Whether `signature_der` is an ECDSA P-256 / SHA-256 signature (ASN.1 DER) of `message` by this key: split
        into r || s and checked by komira's `ecdsa_p256_verify` over the key's 64-byte x || y.
        """
        var rs = ecdsa_signature_rs(signature_der)
        if not rs:
            return False
        var xy = List[UInt8]()
        for i in range(_P256_POINT_AT + 1, _P256_SPKI_LEN):
            xy.append(self._spki[i])
        var signature = rs.take()
        return ecdsa_p256_verify(Span(xy), message, Span(signature))

    def __eq__(self, other: Self) -> Bool:
        return self._spki == other._spki

    def __ne__(self, other: Self) -> Bool:
        return self._spki != other._spki

    def write_to(self, mut writer: Some[Writer]):
        writer.write("P256Key(", self.key_hash(), ")")


struct VerifiedRequest(Copyable, Movable):
    """A request that meets the profile."""

    var _key: P256Key
    var _subject: HostId

    def __init__(out self, var key: P256Key, var subject: HostId):
        self._key = key^
        self._subject = subject^

    def key(self) -> P256Key:
        """The request's key."""
        return self._key.copy()

    def subject_id(self) -> HostId:
        """The id the request's subject names (`pending` for a daemon not yet approved). Never used as the
        certificate's subject.
        """
        return self._subject.copy()


def _bad_csr(defect: Int) -> ProfileError:
    return ProfileError.bad_csr(CsrDefect(defect))


def _subject_id(request: CertificateRequest) raises ProfileError -> HostId:
    """The id of a subject that is exactly one common name `host:<id>`."""
    if request.subject_attribute_count != 1 or not request.subject_common_name:
        raise _bad_csr(CsrDefect.SUBJECT)
    var text = request.subject_common_name.value()
    if not text.startswith("host:"):
        raise _bad_csr(CsrDefect.SUBJECT)
    try:
        return HostId.parse(String(text[byte=5 : len(text.as_bytes())]))
    except:
        raise _bad_csr(CsrDefect.SUBJECT)


def check_request(csr_der: Span[UInt8, _]) raises ProfileError -> VerifiedRequest:
    """Holds `csr_der` to the profile; the first rule the request breaks, in the order the module lists them, is the
    `ProfileError`.
    """
    if len(csr_der) > MAX_CSR_BYTES:
        raise _bad_csr(CsrDefect.TOO_LARGE)
    var parsed = Optional[CertificateRequest]()
    var failure = String()
    try:
        parsed = Optional[CertificateRequest](csr_parse(csr_der))
    except e:
        failure = String(e)
    # komira reads the key before the signature, and says which it refused.
    var not_p256 = failure.startswith("NotP256")
    var bad_signature = failure.startswith("BadSignature")
    if failure.byte_length() > 0 and not not_p256 and not bad_signature:
        raise _bad_csr(CsrDefect.NOT_DER)
    if not_p256:
        raise ProfileError.key_not_p256()
    var raw_key = request_spki(csr_der)
    var key = P256Key.from_spki(Span(raw_key))
    if bad_signature:
        raise _bad_csr(CsrDefect.SIGNATURE)
    var subject = _subject_id(parsed.value())
    return VerifiedRequest(key^, subject^)
