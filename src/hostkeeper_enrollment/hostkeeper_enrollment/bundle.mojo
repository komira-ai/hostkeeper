# =============================================================================
# bundle.mojo -- the CA certificate as the hosts see it.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/ca/bundle.rs. A daemon config
# pins the CA by the SHA-256 of its certificate's DER (`ca_sha256`, design 4.1
# and 5.7): `CaBundle.sha256_hex` is that value. A poll that finds the
# certificate made returns it with the host id and the CA certificate
# (`PollBundle`). A certificate a caller presents is read back as the host it
# names by `CaBundle.host_certificate`.
# =============================================================================

from crypto import hex_lower, sha256
from crypto.cert import DnAttribute, x509_parse_certificate

from hostkeeper_enrollment._der import certificate_spki
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key


def _subject_host_id(subject: List[DnAttribute]) raises -> String:
    """The `<id>` text of a subject that is exactly one common name `host:<id>`; raises for any other subject."""
    var common_name: List[UInt32] = [2, 5, 4, 3]
    if len(subject) != 1 or subject[0].oid != common_name or not subject[0].value.startswith("host:"):
        raise Error("not a host subject")
    return String(subject[0].value[byte=5 : len(subject[0].value.as_bytes())])


@fieldwise_init
struct HostCertificate(Copyable, Equatable, Movable):
    """A host's client certificate this CA signed, as `CaBundle.host_certificate` reads it."""

    var host_id: HostId
    """The host its subject names (`host:<id>`)."""
    var key: P256Key
    """The key it certifies."""

    def __eq__(self, other: Self) -> Bool:
        return self.host_id == other.host_id and self.key == other.key

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct CaBundle(Copyable, Equatable, Movable):
    """The CA certificate and its SHA-256."""

    var _certificate_der: List[UInt8]
    var _sha256: List[UInt8]
    var _key: Optional[P256Key]
    """The CA's public key, when the certificate is one of a P-256 key."""

    def __init__(
        out self, *, var _checked: List[UInt8], var sha256: List[UInt8], var key: Optional[P256Key]
    ):
        """The bundle of a certificate with its SHA-256 and key, computed from it: only `of` calls this."""
        self._certificate_der = _checked^
        self._sha256 = sha256^
        self._key = key^

    @staticmethod
    def of(var certificate_der: List[UInt8]) -> CaBundle:
        """The bundle of the CA certificate `certificate_der`."""
        var digest = sha256(Span(certificate_der))
        var sha = List[UInt8]()
        for i in range(32):
            sha.append(digest[i])
        var key = Optional[P256Key]()
        try:
            key = Optional[P256Key](P256Key.from_spki(Span(certificate_spki(Span(certificate_der)))))
        except:
            pass
        return CaBundle(_checked=certificate_der^, sha256=sha^, key=key^)

    def host_certificate(self, certificate_der: Span[UInt8, _]) -> Optional[HostCertificate]:
        """The host and key of `certificate_der`, when it is a certificate this CA signed whose subject is exactly
        `host:<id>`: a host's client certificate (the coordinator's server certificate names no host). The signature is
        checked under the CA's key; its validity and usage are not looked at, since TLS checked them when the caller
        presented it. `None` for anything else, including a P-256 key it does not certify.
        """
        if not self._key:
            return Optional[HostCertificate]()
        try:
            var certificate = x509_parse_certificate(certificate_der)
            if not self._key.value().verify(Span(certificate.tbs_raw), Span(certificate.signature_value)):
                return Optional[HostCertificate]()
            var host_id = HostId.parse(_subject_host_id(certificate.subject))
            var key = P256Key.from_spki(Span(certificate_spki(certificate_der)))
            return Optional[HostCertificate](HostCertificate(host_id^, key^))
        except:
            return Optional[HostCertificate]()

    def certificate_der(self) -> List[UInt8]:
        """The CA certificate, DER."""
        return self._certificate_der.copy()

    def sha256(self) -> List[UInt8]:
        """The SHA-256 of the CA certificate's DER, 32 bytes."""
        return self._sha256.copy()

    def sha256_hex(self) -> String:
        """The SHA-256 as 64 lower-case hex digits: the `ca_sha256` of a daemon config."""
        return hex_lower(Span(self._sha256))

    def __eq__(self, other: Self) -> Bool:
        return self._certificate_der == other._certificate_der

    def __ne__(self, other: Self) -> Bool:
        return self._certificate_der != other._certificate_der


@fieldwise_init
struct PollBundle(Copyable, Movable):
    """What a poll returns once the host's certificate is made: the certificate, the host id it names, and the CA
    certificate to check the coordinator's with.
    """

    var certificate_der: List[UInt8]
    var host_id: HostId
    var ca: CaBundle
