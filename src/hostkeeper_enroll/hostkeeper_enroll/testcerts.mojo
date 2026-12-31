# =============================================================================
# testcerts.mojo -- certificates written by hand, to be wrong in exactly one way.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/support.rs `Ca`, `leaf`, `proper` and the extension builders. The
# enroller refuses a certificate for many reasons (another subject, another issuer, a critical extension nobody knows,
# a subjectAltName that is not GeneralNames, an extension twice, a window that is not now), and komira's certificate
# template says none of them, so a test names every field: `CertSpec` is the subject, the issuer, the extensions
# (`Extn`, each with its OID, criticality and the DER of its value), the window and the serial, and `TestCa.leaf()`
# writes the certificate and signs it with the test CA's key.
#
# The test CA's key is the P-256 key whose private scalar is 32 bytes of one byte (any byte below 0xFF is a key), as the
# Rust tests make theirs, so two CAs of two bytes are two unrelated CAs and a CA is the same CA in every run.
# =============================================================================

from crypto import zeroize_list
from crypto.cert import P256PrivateKey, der_parse_tlv
from crypto.ecdsa_p256 import ecdsa_p256_sign_deterministic
from encoding import pem_encode

from hostkeeper_enroll._der import ecdsa_der, pkcs8_scalar, sec1_der, tlv
from hostkeeper_enroll._der_write import (
    TAG_SET,
    TAG_UTF8_STRING,
    bit_string,
    boolean,
    integer_of,
    octet_string,
    oid,
    sequence,
    text_element,
    time_element,
)

comptime T0 = UInt64(1_900_000_000)
"""The time the enrollment tests start at, unix seconds."""

comptime WEEK = UInt64(7 * 24 * 3600)
"""Seconds in the seven days of a host certificate."""

comptime HOST_ROLE_URI = "urn:hostkeeper:host-role:host"
"""The host-role URI the coordinator's CA names in every host certificate by default."""

comptime TAMPER_NONE = 0
comptime TAMPER_SIGNATURE_AS_SET = 1
"""The DER SEQUENCE tag of the signature becomes a SET: not an ECDSA signature."""
comptime TAMPER_OUTER_ALGORITHM = 2
"""The outer signature algorithm becomes ECDSA with SHA-384; the signature itself still verifies."""


def oid_common_name() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 4, 3]
    return arcs^


def oid_organisation() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 4, 10]
    return arcs^


def oid_organisational_unit() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 4, 11]
    return arcs^


def oid_subject_alt_name() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 29, 17]
    return arcs^


def oid_key_usage() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 29, 15]
    return arcs^


def oid_basic_constraints() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 29, 19]
    return arcs^


def oid_ext_key_usage() -> List[UInt32]:
    var arcs: List[UInt32] = [2, 5, 29, 37]
    return arcs^


def oid_client_auth() -> List[UInt32]:
    var arcs: List[UInt32] = [1, 3, 6, 1, 5, 5, 7, 3, 2]
    return arcs^


def oid_server_auth() -> List[UInt32]:
    var arcs: List[UInt32] = [1, 3, 6, 1, 5, 5, 7, 3, 1]
    return arcs^


def _ecdsa_sha256() -> List[UInt8]:
    """The AlgorithmIdentifier ecdsa-with-SHA256."""
    var arcs: List[UInt32] = [1, 2, 840, 10045, 4, 3, 2]
    var body = oid(arcs)
    return sequence(Span(body))


@fieldwise_init
struct NameAttr(Copyable, Movable):
    """One attribute of a name: its OID and its value, written as a UTF8String."""

    var oid: List[UInt32]
    var value: String


@fieldwise_init
struct Extn(Copyable, Movable):
    """One extension: its OID, whether it is critical, and the DER of its value (what the OCTET STRING holds)."""

    var oid: List[UInt32]
    var critical: Bool
    var value: List[UInt8]


def critical(var extn: Extn) -> Extn:
    """`extn`, marked critical."""
    extn.critical = True
    return extn^


def eku(usages: List[List[UInt32]]) -> Extn:
    """The extended key usage naming `usages`, in that order."""
    var body = List[UInt8]()
    for i in range(len(usages)):
        body.extend(oid(usages[i]))
    return Extn(oid_ext_key_usage(), False, sequence(Span(body)))


def eku_client() -> Extn:
    """The extended key usage `clientAuth` alone."""
    var usages = List[List[UInt32]]()
    usages.append(oid_client_auth())
    return eku(usages)


def eku_server() -> Extn:
    """The extended key usage `serverAuth` alone."""
    var usages = List[List[UInt32]]()
    usages.append(oid_server_auth())
    return eku(usages)


def basic_constraints(ca: Bool) -> Extn:
    """The basic constraints `CA:<ca>`, with no path length."""
    var body = List[UInt8]()
    if ca:
        body.extend(boolean(True))
    return Extn(oid_basic_constraints(), False, sequence(Span(body)))


def key_usage(first: UInt8, second: UInt8 = 0) -> Extn:
    """The key usage whose named bits are `first` (digitalSignature is 0x80, keyCertSign 0x04) and, when not zero,
    `second`, with the unused bits of the last byte counted as DER wants."""
    var bits = List[UInt8]()
    bits.append(first)
    var last = first
    if second != 0:
        bits.append(second)
        last = second
    var unused = UInt8(0)
    while unused < 7 and ((last >> unused) & UInt8(1)) == 0:
        unused += 1
    return Extn(oid_key_usage(), False, bit_string(unused, Span(bits)))


def san(uris: List[String], dns_names: List[String]) -> Extn:
    """The subject alternative names `uris` then `dns_names`, in that order."""
    var body = List[UInt8]()
    for i in range(len(uris)):
        body.extend(text_element(UInt8(0x86), uris[i]))
    for i in range(len(dns_names)):
        body.extend(text_element(UInt8(0x82), dns_names[i]))
    return Extn(oid_subject_alt_name(), False, sequence(Span(body)))


def host_san(host_id: String) -> Extn:
    """The subject alternative names the CA writes in a host certificate of `host_id`: the host-role URI, then the
    host id as a DNS name."""
    var uris = List[String]()
    uris.append(String(HOST_ROLE_URI))
    var names = List[String]()
    names.append(host_id.copy())
    return san(uris, names)


def name_of(rfc4514: String) -> List[NameAttr]:
    """The attributes of an RFC 4514 name such as `CN=host:web-1,O=extra`, in the order the DER holds them (the text
    lists them last first). Knows `CN`, `O` and `OU`; no escapes."""
    var out = List[NameAttr]()
    var parts = rfc4514.split(",")
    for i in range(len(parts)):
        var part = String(parts[len(parts) - 1 - i])
        var bytes = part.as_bytes()
        var eq = 0
        while eq < len(bytes) and bytes[eq] != UInt8(61):
            eq += 1
        var key = String(part[byte=0:eq])
        var value = String(part[byte = eq + 1 : len(bytes)])
        if key == "CN":
            out.append(NameAttr(oid_common_name(), value^))
        elif key == "O":
            out.append(NameAttr(oid_organisation(), value^))
        else:
            out.append(NameAttr(oid_organisational_unit(), value^))
    return out^


def _name_der(attrs: List[NameAttr]) -> List[UInt8]:
    var rdns = List[UInt8]()
    for i in range(len(attrs)):
        var pair = oid(attrs[i].oid)
        pair.extend(text_element(TAG_UTF8_STRING, attrs[i].value))
        var attribute = sequence(Span(pair))
        rdns.extend(tlv(TAG_SET, Span(attribute)))
    return sequence(Span(rdns))


def _extension_der(extn: Extn) -> List[UInt8]:
    var body = oid(extn.oid)
    if extn.critical:
        body.extend(boolean(True))
    body.extend(octet_string(Span(extn.value)))
    return sequence(Span(body))


struct CertSpec(Copyable, Movable):
    """What a test certificate says: its subject, the issuer it names (the signer's own name when `None`), its
    extensions in order, its window as seconds after and before `now`, its serial, and the outer signature algorithm
    when it is not ecdsa-with-SHA256's (the DER of the whole AlgorithmIdentifier)."""

    var subject: List[NameAttr]
    var issuer: Optional[List[NameAttr]]
    var extensions: List[Extn]
    var now: UInt64
    var not_before_delta: Int64
    var not_after_delta: Int64
    var serial: UInt64
    var sig_alg_outer: Optional[List[UInt8]]

    def __init__(
        out self,
        var subject: List[NameAttr],
        var extensions: List[Extn],
        now: UInt64,
        not_before_delta: Int64 = 0,
        not_after_delta: Int64 = Int64(WEEK),
        serial: UInt64 = 7,
    ):
        """A certificate for `subject` with `extensions`, valid from `now` plus `not_before_delta` through `now` plus
        `not_after_delta`."""
        self.subject = subject^
        self.issuer = Optional[List[NameAttr]]()
        self.extensions = extensions^
        self.now = now
        self.not_before_delta = not_before_delta
        self.not_after_delta = not_after_delta
        self.serial = serial
        self.sig_alg_outer = Optional[List[UInt8]]()

    @staticmethod
    def proper(host_id: String, now: UInt64) -> CertSpec:
        """What a well-behaved coordinator issues (design 4.4): a seven-day certificate from `now`, subject
        `CN=host:<host_id>`, the host-role URI and the host id as a DNS name, client authentication alone."""
        var extensions = List[Extn]()
        extensions.append(host_san(host_id))
        extensions.append(eku_client())
        return CertSpec(name_of("CN=host:" + host_id), extensions^, now)


def _shifted(now: UInt64, delta: Int64) -> UInt64:
    if delta < 0:
        return now - UInt64(-delta)
    return now + UInt64(delta)


def _tbs(spec: CertSpec, signer_name: List[NameAttr], spki: Span[UInt8, _]) -> List[UInt8]:
    var body = List[UInt8]()
    var version = integer_of(2)
    body.extend(tlv(UInt8(0xA0), Span(version)))
    body.extend(integer_of(spec.serial))
    body.extend(_ecdsa_sha256())
    if spec.issuer:
        body.extend(_name_der(spec.issuer.value()))
    else:
        body.extend(_name_der(signer_name))
    var window = time_element(_shifted(spec.now, spec.not_before_delta))
    window.extend(time_element(_shifted(spec.now, spec.not_after_delta)))
    body.extend(sequence(Span(window)))
    body.extend(_name_der(spec.subject))
    for i in range(len(spki)):
        body.append(spki[i])
    if len(spec.extensions) > 0:
        var list = List[UInt8]()
        for i in range(len(spec.extensions)):
            list.extend(_extension_der(spec.extensions[i]))
        var extensions = sequence(Span(list))
        body.extend(tlv(UInt8(0xA3), Span(extensions)))
    return sequence(Span(body))


def repeated_scalar_key(byte: UInt8) raises -> P256PrivateKey:
    """The key of the scalar of 32 bytes `byte` (any byte below 0xFF is a valid scalar): the `signing_key(byte)` of the
    Rust tests."""
    var scalar = List[UInt8](length=32, fill=byte)
    var sec1 = sec1_der(Span(scalar))
    zeroize_list(scalar)
    var pem = pem_encode("EC PRIVATE KEY", Span(sec1))
    zeroize_list(sec1)
    return P256PrivateKey.from_pem(pem)


def sign_p256_der(key_pkcs8_der: Span[UInt8, _], message: Span[UInt8, _]) raises -> List[UInt8]:
    """The ECDSA P-256 / SHA-256 signature of `message` by the key `key_pkcs8_der`, as ASN.1 DER: the signing and the
    DER wrap of the enroller's own poll (`HostKey.sign`)."""
    var scalar = pkcs8_scalar(key_pkcs8_der)
    var raw = ecdsa_p256_sign_deterministic(Span(scalar), message)
    zeroize_list(scalar)
    return ecdsa_der(Span(raw))


def signed_certificate(
    key_pkcs8_der: Span[UInt8, _],
    signer_name: List[NameAttr],
    spec: CertSpec,
    spki: Span[UInt8, _],
) raises -> List[UInt8]:
    """The certificate of `spec` for the public key `spki` (a DER SubjectPublicKeyInfo), signed by the key
    `key_pkcs8_der`, whose own name is `signer_name`."""
    var tbs = _tbs(spec, signer_name, spki)
    var signature = sign_p256_der(key_pkcs8_der, Span(tbs))
    var body = tbs.copy()
    if spec.sig_alg_outer:
        body.extend(spec.sig_alg_outer.value().copy())
    else:
        body.extend(_ecdsa_sha256())
    body.extend(bit_string(UInt8(0), Span(signature)))
    return sequence(Span(body))


def tampered(der: Span[UInt8, _], how: Int) raises -> List[UInt8]:
    """A copy of the certificate `der` broken as `how` says: `TAMPER_SIGNATURE_AS_SET` or `TAMPER_OUTER_ALGORITHM`."""
    var out = List[UInt8]()
    for i in range(len(der)):
        out.append(der[i])
    var top = der_parse_tlv(der, 0)
    var tbs = der_parse_tlv(der, top.value_pos)
    var algorithm = der_parse_tlv(der, tbs.end_pos)
    if how == TAMPER_SIGNATURE_AS_SET:
        var signature = der_parse_tlv(der, algorithm.end_pos)
        # The BIT STRING's first content byte counts unused bits; the signature's own tag is the next.
        out[signature.value_pos + 1] = UInt8(0x31)
    elif how == TAMPER_OUTER_ALGORITHM:
        # The last arc of ecdsa-with-SHA256 (2) becomes ecdsa-with-SHA384's (3).
        out[algorithm.end_pos - 1] = UInt8(0x03)
    return out^


struct TestCa(Copyable, Movable):
    """A test CA: a P-256 key from one repeated byte and its self-signed certificate."""

    var key_pkcs8_der: List[UInt8]
    var spki: List[UInt8]
    var name: List[NameAttr]
    var der: List[UInt8]
    var pem: String

    def __init__(out self, byte: UInt8) raises:
        """The CA of key byte `byte`: CN `hostkeeper test CA <byte>`, valid a week before `T0` until 400 weeks after,
        `CA:TRUE`."""
        var key = repeated_scalar_key(byte)
        var pkcs8 = key.pkcs8_der()
        var spki = key.public_key_der()
        var name = name_of("CN=hostkeeper test CA " + String(Int(byte)))
        var extensions = List[Extn]()
        extensions.append(basic_constraints(True))
        var spec = CertSpec(name.copy(), extensions^, T0, -Int64(WEEK), Int64(400 * WEEK))
        var der = signed_certificate(Span(pkcs8), name, spec, Span(spki))
        self.pem = pem_encode("CERTIFICATE", Span(der))
        self.key_pkcs8_der = pkcs8^
        self.spki = spki^
        self.name = name^
        self.der = der^

    @staticmethod
    def new(byte: UInt8) raises -> TestCa:
        """The CA of key byte `byte` (the same as `TestCa(byte)`)."""
        return TestCa(byte)

    def leaf_der(self, spki: Span[UInt8, _], spec: CertSpec) raises -> List[UInt8]:
        """The certificate of `spec` for `spki`, signed by this CA, DER."""
        return signed_certificate(Span(self.key_pkcs8_der), self.name, spec, spki)

    def leaf(self, spki: Span[UInt8, _], spec: CertSpec) raises -> String:
        """The certificate of `spec` for `spki`, signed by this CA, PEM."""
        var der = self.leaf_der(spki, spec)
        return pem_encode("CERTIFICATE", Span(der))

    def proper(self, spki: Span[UInt8, _], host_id: String, now: UInt64) raises -> String:
        """What a well-behaved coordinator issues for `host_id` at `now` (`CertSpec.proper()`), PEM."""
        return self.leaf(spki, CertSpec.proper(host_id, now))
