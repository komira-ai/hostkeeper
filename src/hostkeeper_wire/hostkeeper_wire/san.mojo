# =============================================================================
# san.mojo -- what a certificate's subjectAltNames say: the URIs under a
# prefix, and the DNS and IP names.
# =============================================================================
#
# The port of crates/hostkeeper-wire/src/san.rs, over komira's `crypto.cert`
# (`x509_parse_certificate`, `x509_subject_alt_names`).
#
# The certificate is not verified here: TLS has already verified it against the
# listener's client CA. This module only reads the bytes. The role URIs and the
# common name are never names; a DNS name that looks like a role is not one.
#
# komira's `SubjectAltNames` keeps the names of each form in the order the
# certificate lists them, which is the order each reader here returns. A
# certificate komira refuses (bytes that are no certificate, a subjectAltName
# extension that is malformed or carried twice) is `SanError`, with komira's
# message after the Rust crate's prefix.
# =============================================================================

from crypto.cert import SubjectAltNames, x509_parse_certificate, x509_subject_alt_names

comptime NOT_A_CERTIFICATE_PREFIX: StaticString = "the client certificate does not parse: "
"""The text that starts every `SanError`; komira's message follows it."""


struct SanError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a certificate's names cannot be read: the bytes are not an X.509 certificate."""

    var why: String
    """komira's message for what it refused."""

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return self.why != other.why

    def write_to(self, mut writer: Some[Writer]):
        writer.write(NOT_A_CERTIFICATE_PREFIX, self.why)


struct SanIp(Copyable, Equatable, Movable, Writable):
    """The address an IP subjectAltName holds: the four bytes of an IPv4 address or the sixteen of an IPv6 one."""

    var _octets: List[UInt8]

    def __init__(out self, *, _checked: List[UInt8]):
        """For `names_of` alone, with four or sixteen bytes."""
        self._octets = _checked.copy()

    def octets(self) -> List[UInt8]:
        """The address, as the certificate holds it."""
        return self._octets.copy()

    def is_v4(self) -> Bool:
        """Whether the address is IPv4 (four bytes) and not IPv6 (sixteen)."""
        return len(self._octets) == 4

    def __eq__(self, other: Self) -> Bool:
        return self._octets == other._octets

    def __ne__(self, other: Self) -> Bool:
        return self._octets != other._octets

    def write_to(self, mut writer: Some[Writer]):
        """An IPv4 address in dotted decimal; an IPv6 one as eight groups of hex, none left out."""
        if self.is_v4():
            for i in range(4):
                if i > 0:
                    writer.write(".")
                writer.write(Int(self._octets[i]))
            return
        for i in range(8):
            if i > 0:
                writer.write(":")
            var group = Int(self._octets[2 * i]) * 256 + Int(self._octets[2 * i + 1])
            writer.write(_hex(group))


def _hex(value: Int) -> String:
    """`value` (at least 0) in lower-case hex, without leading zeros."""
    if value == 0:
        return String("0")
    var out = String()
    var rest = value
    while rest > 0:
        var digit = rest % 16
        if digit < 10:
            var prefixed = chr(48 + digit) + out
            out = prefixed^
        else:
            var prefixed = chr(87 + digit) + out
            out = prefixed^
        rest = rest // 16
    return out^


struct SanNames(Copyable, Movable):
    """The hosts a certificate speaks for: its DNS and IP subjectAltNames."""

    var _dns: List[String]
    var _ips: List[SanIp]

    def __init__(out self):
        """No names."""
        self._dns = List[String]()
        self._ips = List[SanIp]()

    def dns(self) -> List[String]:
        """The DNS names as written, in the order the certificate lists them."""
        return self._dns.copy()

    def ips(self) -> List[SanIp]:
        """The IP addresses, in the order the certificate lists them."""
        return self._ips.copy()


def _alt_names(der: List[UInt8]) raises SanError -> Optional[SubjectAltNames]:
    """The certificate's subjectAltNames, none when it has no such extension; `SanError` when komira refuses it."""
    try:
        var cert = x509_parse_certificate(Span(der))
        return x509_subject_alt_names(cert)
    except e:
        raise SanError(String(e))


def uri_values_of(der: List[UInt8], prefix: String) raises SanError -> List[String]:
    """What follows `prefix` in each of the certificate's URI subjectAltNames that starts with it, in the order the
    certificate lists them (byte for byte: the prefix is not matched ignoring case).

    Raises `SanError` when the bytes are not an X.509 certificate.
    """
    var out = List[String]()
    var names = _alt_names(der)
    if not names:
        return out^
    var sans = names.take()
    var cut = len(prefix.as_bytes())
    for uri in sans.uris:
        if uri.startswith(prefix):
            out.append(String(uri[byte=cut:]))
    return out^


def _ip_of(raw: List[UInt8]) -> Optional[SanIp]:
    """The address an IP subjectAltName holds: four bytes (IPv4) or sixteen (IPv6); none for any other length."""
    if len(raw) == 4 or len(raw) == 16:
        return Optional[SanIp](SanIp(_checked=raw))
    return Optional[SanIp]()


def names_of(der: List[UInt8]) raises SanError -> SanNames:
    """The DNS and IP names a DER certificate carries in its subjectAltName extensions; an IP name that is neither
    four nor sixteen bytes is skipped.

    Raises `SanError` when the bytes are not an X.509 certificate.
    """
    var out = SanNames()
    var names = _alt_names(der)
    if not names:
        return out^
    var sans = names.take()
    for dns in sans.dns_names:
        out._dns.append(dns.copy())
    for raw in sans.ip_addresses:
        var ip = _ip_of(raw)
        if ip:
            out._ips.append(ip.take())
    return out^
