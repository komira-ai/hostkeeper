# =============================================================================
# jwt.mojo -- a compact JWS taken apart and its RS256 signature checked (RFC 7515, RFC 8725).
# =============================================================================
#
# The port of crates/hostkeeper-oidc/src/jwt.rs. The algorithm is fixed here and never read from the header as a
# choice: a header that names anything but `RS256` is refused, so `none` and an HMAC keyed with the public key have no
# path in. Headers that tell a verifier where to find a key (`jku`, `x5u`, `jwk`, `x5c`) or that carry `crit` or `zip`
# are refused. The signature is checked with komira's `crypto.rsa_pkcs1_sha256_verify` (aws-lc); what ring's
# RSA_PKCS1_2048_8192_SHA256 refuses of a key is refused here before it is called: a modulus under 2048 or over 8192 bits
# and an exponent that is under 3, even or over 33 bits. A JSON object that names a member twice is not JSON here (a
# token's header and payload are one thing to the issuer and the verifier, RFC 7515 section 4), where serde_json takes
# the last.
# =============================================================================

from crypto import rsa_pkcs1_sha256_verify
from encoding import base64_url_decode_nopad
from json import JsonValue, parse_json_bytes, refuse_duplicate_keys

from hostkeeper_oidc.refusal import Refusal

comptime MAX_TOKEN_BYTES: Int = 8192
"""The longest token read."""

comptime _MAX_KID_BYTES = 128
comptime _MIN_MODULUS_BITS = 2048
comptime _MAX_MODULUS_BITS = 8192
comptime _MAX_EXPONENT = 8589934591  # 2^33 - 1


struct Parsed(Copyable, Movable):
    """A token whose shape is valid and whose signature is not yet checked."""

    var kid: String
    """The header's `kid`."""
    var signing_input: String
    """The first two parts of the token and the dot between them: what was signed."""
    var signature: List[UInt8]
    """The decoded signature."""
    var claims: JsonValue
    """The payload, an object."""

    def __init__(out self, var kid: String, var signing_input: String, var signature: List[UInt8], var claims: JsonValue):
        self.kid = kid^
        self.signing_input = signing_input^
        self.signature = signature^
        self.claims = claims^


def _forbidden_headers() -> List[String]:
    """The header members a verifier must not act on."""
    var names: List[String] = ["jku", "x5u", "jwk", "x5c", "crit", "zip"]
    return names^


def _b64(part: String) raises Refusal -> List[UInt8]:
    """`part` as unpadded base64url."""
    try:
        return base64_url_decode_nopad(part)
    except:
        raise Refusal.malformed("a part is not unpadded base64url")


def _json(bytes: List[UInt8]) -> Optional[JsonValue]:
    """`bytes` as one JSON value with no member named twice, or nothing."""
    try:
        var value = parse_json_bytes(bytes)
        refuse_duplicate_keys(value)
        return Optional[JsonValue](value^)
    except:
        return None


def _split_dots(token: String) -> List[String]:
    """The parts of `token` between its dots, empty ones kept."""
    var out = List[String]()
    var bytes = token.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == 46:
            out.append(String(token[byte=start:i]))
            start = i + 1
    out.append(String(token[byte = start : len(bytes)]))
    return out^


def parse(token: String) raises Refusal -> Parsed:
    """Splits `token` into header, payload and signature, and checks the header."""
    if token.byte_length() > MAX_TOKEN_BYTES:
        raise Refusal.malformed("the token is too long")
    var parts = _split_dots(token)
    if len(parts) != 3:
        raise Refusal.malformed("a token has three dot-separated parts")
    var header = _json(_b64(parts[0]))
    if not header:
        raise Refusal.malformed("the header is not JSON")
    if not header.value().is_object():
        raise Refusal.malformed("the header is not an object")
    var alg_is_rs256 = False
    try:
        var alg = header.value().get("alg")
        alg_is_rs256 = alg.is_string() and alg.as_string() == "RS256"
    except:
        pass
    if not alg_is_rs256:
        raise Refusal(Refusal.ALGORITHM)
    var forbidden = _forbidden_headers()
    for i in range(len(forbidden)):
        if header.value().has(forbidden[i]):
            raise Refusal(Refusal.HEADER_PARAMETER)
    var kid = String()
    try:
        var value = header.value().get("kid")
        if value.is_string():
            kid = value.as_string()
    except:
        pass
    if kid.byte_length() == 0 or kid.byte_length() > _MAX_KID_BYTES:
        raise Refusal.malformed("the header has no usable kid")
    var claims = _json(_b64(parts[1]))
    if not claims:
        raise Refusal.malformed("the payload is not JSON")
    if not claims.value().is_object():
        raise Refusal.malformed("the payload is not an object")
    var signing_input = parts[0] + "." + parts[1]
    return Parsed(kid^, signing_input^, _b64(parts[2]), claims.take())


def _bit_length(n: List[UInt8]) -> Int:
    """The number of bits of the big-endian integer `n`, which has no leading zero byte and is not empty."""
    var top = Int(n[0])
    var bits = 0
    while top > 0:
        bits += 1
        top = top >> 1
    return (len(n) - 1) * 8 + bits


def signature_holds(n: List[UInt8], e: List[UInt8], input: String, signature: List[UInt8]) -> Bool:
    """Whether `signature` is `n`/`e`'s RSASSA-PKCS1-v1_5 SHA-256 signature of `input`: `n` and `e` are big-endian with
    no leading zero byte, `n` of 2048 to 8192 bits and `e` odd, at least 3 and at most 33 bits, as ring's
    RSA_PKCS1_2048_8192_SHA256 holds them to."""
    if len(n) == 0 or n[0] == 0:
        return False
    var bits = _bit_length(n)
    if bits < _MIN_MODULUS_BITS or bits > _MAX_MODULUS_BITS:
        return False
    if len(e) == 0 or e[0] == 0 or len(e) > 5:
        return False
    var exponent = UInt64(0)
    for i in range(len(e)):
        exponent = exponent * 256 + UInt64(e[i])
    if exponent < 3 or exponent % 2 == 0 or exponent > UInt64(_MAX_EXPONENT):
        return False
    return rsa_pkcs1_sha256_verify(Span(n), exponent, input.as_bytes(), Span(signature))


def jwk_integer(value: String) -> Optional[List[UInt8]]:
    """A JWK's `n` or `e`: unpadded base64url of a big-endian integer of at least one byte."""
    try:
        var bytes = base64_url_decode_nopad(value)
        if len(bytes) == 0:
            return None
        return Optional[List[UInt8]](bytes^)
    except:
        return None
