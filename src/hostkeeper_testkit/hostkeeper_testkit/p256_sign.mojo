# =============================================================================
# p256_sign.mojo -- what a host's side of the enrollment contract signs, made
# independently of the code under test.
# =============================================================================
#
# komira's `P256PrivateKey` has no signing method, so a signature is made from the key's scalar with
# `ecdsa_p256_sign_deterministic` (which hashes the message itself and returns r || s) and written as the ASN.1 DER
# `SEQUENCE { INTEGER r, INTEGER s }` that `P256Key.verify()` reads. Nothing here imports `hostkeeper_enroll`: the poll
# message is written out byte for byte from the contract (the enrollment proto), so a change to the crate's own `poll_message`
# or `HostKey.sign()` is caught by the stand-in and the other way round.
#
# Port of crates/hostkeeper-enroll/tests/enroll/support.rs `contract_poll_message`, `signing_key`, `csr_spki`.
# =============================================================================

from crypto import zeroize_list
from crypto.cert import P256PrivateKey, csr_build, der_parse_tlv
from crypto.ecdsa_p256 import ecdsa_p256_generate_pubkey, ecdsa_p256_sign_deterministic
from encoding import pem_encode


comptime POLL_PREFIX = "hostkeeper-enroll-poll-v1"
"""The words the bytes of a poll start with, before a zero byte."""

comptime _NO_SCALAR = "stand-in: the PKCS#8 key holds no 32-byte scalar"


def tlv(tag: UInt8, body: Span[UInt8, _]) -> List[UInt8]:
    """The DER of one element: `tag`, the length of `body` (short form, or long form up to 65535 bytes), and `body`."""
    var out = List[UInt8]()
    out.append(tag)
    var n = len(body)
    if n < 128:
        out.append(UInt8(n))
    elif n < 256:
        out.append(UInt8(0x81))
        out.append(UInt8(n))
    else:
        out.append(UInt8(0x82))
        out.append(UInt8(n >> 8))
        out.append(UInt8(n & 0xFF))
    out.extend(body)
    return out^


def sequence(body: Span[UInt8, _]) -> List[UInt8]:
    """A SEQUENCE of the elements `body`."""
    return tlv(UInt8(0x30), body)


def integer(value: Span[UInt8, _]) -> List[UInt8]:
    """The INTEGER of the unsigned big-endian `value`: no leading zeros, and one zero byte first when the top bit is
    set."""
    var start = 0
    while start + 1 < len(value) and value[start] == 0:
        start += 1
    var body = List[UInt8]()
    if len(value) == 0 or value[start] >= 0x80:
        body.append(UInt8(0))
    for i in range(start, len(value)):
        body.append(value[i])
    return tlv(UInt8(0x02), Span(body))


def scalar_key(scalar: Span[UInt8, _]) raises -> P256PrivateKey:
    """The key whose private scalar is the 32 bytes `scalar` (any value from 1 up to the group order is a key), made
    through its SEC1 form."""
    if len(scalar) != 32:
        raise Error(_NO_SCALAR)
    var curve: List[UInt8] = [0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07]
    var one: List[UInt8] = [1]
    var body = List[UInt8]()
    body.extend(tlv(UInt8(0x02), Span(one)))
    body.extend(tlv(UInt8(0x04), scalar))
    body.extend(tlv(UInt8(0xA0), Span(curve)))
    var der = sequence(Span(body))
    var pem = pem_encode("EC PRIVATE KEY", Span(der))
    zeroize_list(body)
    zeroize_list(der)
    return P256PrivateKey.from_pem(pem)


def repeated_scalar_key(byte: UInt8) raises -> P256PrivateKey:
    """The key of the scalar of 32 bytes `byte` (any byte below 0xFF is a valid scalar): the `signing_key(byte)` of the
    Rust tests."""
    var scalar = List[UInt8]()
    for _ in range(32):
        scalar.append(byte)
    var key = scalar_key(Span(scalar))
    zeroize_list(scalar)
    return key^


def pkcs8_scalar(pkcs8_der: Span[UInt8, _]) raises -> List[UInt8]:
    """The 32-byte private scalar of the PKCS#8 DER P-256 key `pkcs8_der`: read out of its ECPrivateKey."""
    var top = der_parse_tlv(pkcs8_der, 0)
    var version = der_parse_tlv(pkcs8_der, top.value_pos)
    var algorithm = der_parse_tlv(pkcs8_der, version.end_pos)
    var wrapped = der_parse_tlv(pkcs8_der, algorithm.end_pos)
    var inner = der_parse_tlv(pkcs8_der, wrapped.value_pos)
    var inner_version = der_parse_tlv(pkcs8_der, inner.value_pos)
    var scalar = der_parse_tlv(pkcs8_der, inner_version.end_pos)
    if scalar.value_len != 32:
        raise Error(_NO_SCALAR)
    var out = List[UInt8]()
    for i in range(scalar.value_pos, scalar.value_pos + 32):
        out.append(pkcs8_der[i])
    return out^


def sign_p256_der(pkcs8_der: Span[UInt8, _], message: Span[UInt8, _]) raises -> List[UInt8]:
    """The ECDSA P-256 / SHA-256 signature of `message` by the key `pkcs8_der`, as ASN.1 DER."""
    var scalar = pkcs8_scalar(pkcs8_der)
    var raw = ecdsa_p256_sign_deterministic(Span(scalar), message)
    zeroize_list(scalar)
    var r = List[UInt8]()
    var s = List[UInt8]()
    for i in range(32):
        r.append(raw[i])
        s.append(raw[32 + i])
    var body = integer(Span(r))
    body.extend(integer(Span(s)))
    return sequence(Span(body))


def public_point(pkcs8_der: Span[UInt8, _]) raises -> List[UInt8]:
    """The 64 bytes x || y of the public key of the PKCS#8 DER key `pkcs8_der`."""
    var scalar = pkcs8_scalar(pkcs8_der)
    var point = ecdsa_p256_generate_pubkey(Span(scalar))
    zeroize_list(scalar)
    var out = List[UInt8]()
    for i in range(64):
        out.append(point[i])
    return out^


def poll_message(request_id: String, nonce: Span[UInt8, _]) -> List[UInt8]:
    """The bytes a poll signs, from the contract's literal words: `hostkeeper-enroll-poll-v1`, a zero byte, the request
    id, a zero byte, the nonce."""
    var out = List[UInt8]()
    var prefix = String(POLL_PREFIX)
    out.extend(prefix.as_bytes())
    out.append(UInt8(0))
    out.extend(request_id.as_bytes())
    out.append(UInt8(0))
    for i in range(len(nonce)):
        out.append(nonce[i])
    return out^


def make_csr(pkcs8_der: Span[UInt8, _]) raises -> List[UInt8]:
    """A PKCS#10 request for the key `pkcs8_der`, subject `CN=host:pending`, signed by the key."""
    var key = P256PrivateKey.from_pkcs8_der(pkcs8_der)
    return csr_build(key, "host:pending")
