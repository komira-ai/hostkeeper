# =============================================================================
# issue.mojo -- issuance: the certificates the CA signs, each under its profile
# (design 4.4), and the CA itself.
# =============================================================================
#
# The port of crates/hostkeeper-enrollment/src/ca/issue.rs and of the part of
# ca/key.rs that needs no file (`Ca.make`, `Ca.load`). Certificates are made by
# komira's `crypto.cert` (`certificate_sign` over a `CertificateTemplate`); no
# cryptographic code is written here.
#
#                       host client certificate      coordinator server certificate
#   subject             CN=host:<id>, approved id    CN=hostkeeper coordinator
#   subjectAltName      a URI (the host role under   the DNS names asked for,
#                       the host-role prefix), then  then the IP addresses
#                       one DNS name, the host id    asked for
#   extended key usage  clientAuth only              serverAuth only
#   key usage           digitalSignature             digitalSignature
#   basic constraints   CA:FALSE                     CA:FALSE
#   validity            from now, at most 7 days     from now, at most 90 days
#
# "Now" is the CA's clock, read once per certificate. A validity above the cap is
# refused (`validity_over_cap`), never clamped. The serial number is the
# caller's: 1 is the CA certificate's own and is refused, as is 0. Differences
# from the Rust CA: the certificates carry no subjectKeyIdentifier or
# authorityKeyIdentifier extension (rcgen adds them on its own; nothing of this
# repository reads either, and a chain of one CA needs neither), there is no
# `Signer` trait (one implementation, rule R9), and the server certificate's
# names are two lists, `dns` and `ips`, where the Rust takes them as one
# `ServerNames`.
# =============================================================================

from crypto.cert import (
    CertificateTemplate,
    KeyUsage,
    P256PrivateKey,
    certificate_self_sign,
    certificate_sign,
    x509_parse_certificate,
)

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.ip import IpAddr
from hostkeeper_enrollment._der import certificate_spki
from hostkeeper_enrollment.bundle import CaBundle
from hostkeeper_enrollment.key import CaError, CaFiles
from hostkeeper_enrollment.names import HostId
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.validity import UnixClock, Window

comptime HOST_VALIDITY_SECS = UInt64(7 * 24 * 60 * 60)
"""The validity of a host's client certificate unless the store is given another, and its cap: 7 days."""

comptime SERVER_VALIDITY_CAP_SECS = UInt64(90 * 24 * 60 * 60)
"""The longest validity of the coordinator's server certificate: 90 days."""

comptime CA_VALIDITY_SECS = UInt64(20 * 365 * 24 * 60 * 60)
"""The validity of the CA certificate itself: 20 years of 365 days. Rotating the CA key is not built."""

comptime CA_SERIAL = UInt64(1)
"""The CA certificate's serial number. Every other certificate's is above it."""

comptime CA_COMMON_NAME = "hostkeeper CA"
"""The common name of the CA certificate."""

comptime SERVER_COMMON_NAME = "hostkeeper coordinator"
"""The common name of the coordinator's server certificate."""

comptime HOST_ROLE = "host"
"""The host role every host certificate names: a fixed word that means nothing."""

comptime DEFAULT_HOST_ROLE_URI_PREFIX = "urn:hostkeeper:host-role:"
"""The host-role URI prefix a CA writes before `HOST_ROLE` unless it is given another."""


@fieldwise_init
struct Certificate(Copyable, Equatable, Movable):
    """A signed certificate."""

    var der: List[UInt8]
    """The certificate, DER."""
    var serial: UInt64
    var not_before: UInt64
    """Unix seconds, both ends included."""
    var not_after: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.der == other.der

    def __ne__(self, other: Self) -> Bool:
        return self.der != other.der


struct SignError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the CA did not sign."""

    comptime VALIDITY_OVER_CAP: Int = 0
    """A validity above the cap of its kind of certificate."""

    comptime EMPTY_VALIDITY: Int = 1
    """A validity of 0 seconds."""

    comptime CLOCK_OUT_OF_RANGE: Int = 2
    """The clock reads a time whose window a certificate cannot hold."""

    comptime BAD_SERIAL: Int = 3
    """A serial number of 0, or the CA certificate's own."""

    comptime BAD_HOST_ROLE_URI: Int = 4
    """The host-role URI is not ASCII."""

    comptime NO_DNS_NAME: Int = 5
    """A server certificate with no DNS name."""

    comptime BAD_DNS_NAME: Int = 6
    """A DNS name that is not dot-separated labels of the host-id grammar, 253 bytes at most."""

    comptime SIGNING: Int = 7
    """The signing library failed."""

    var kind: Int
    """One of the constants."""
    var requested: UInt64
    """The validity asked for, for `VALIDITY_OVER_CAP`."""
    var cap: UInt64
    """The cap of the certificate's kind, for `VALIDITY_OVER_CAP`."""
    var number: UInt64
    """The serial refused (`BAD_SERIAL`) or the time the clock read (`CLOCK_OUT_OF_RANGE`)."""
    var text: String
    """The URI, name or library message that is at fault."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.requested = 0
        self.cap = 0
        self.number = 0
        self.text = String()

    @staticmethod
    def validity_over_cap(requested: UInt64, cap: UInt64) -> Self:
        """`requested` seconds asked for, at most `cap` allowed."""
        var e = Self(Self.VALIDITY_OVER_CAP)
        e.requested = requested
        e.cap = cap
        return e^

    @staticmethod
    def empty_validity() -> Self:
        """A validity of 0 seconds."""
        return Self(Self.EMPTY_VALIDITY)

    @staticmethod
    def clock_out_of_range(now: UInt64) -> Self:
        """The clock reads `now`, whose window does not fit a certificate."""
        var e = Self(Self.CLOCK_OUT_OF_RANGE)
        e.number = now
        return e^

    @staticmethod
    def bad_serial(serial: UInt64) -> Self:
        """The serial `serial` is not one a certificate of this CA may carry."""
        var e = Self(Self.BAD_SERIAL)
        e.number = serial
        return e^

    @staticmethod
    def bad_host_role_uri(uri: String) -> Self:
        """The host-role URI `uri` is not one a certificate carries."""
        var e = Self(Self.BAD_HOST_ROLE_URI)
        e.text = uri.copy()
        return e^

    @staticmethod
    def no_dns_name() -> Self:
        """A server certificate needs at least one DNS name."""
        return Self(Self.NO_DNS_NAME)

    @staticmethod
    def bad_dns_name(name: String) -> Self:
        """`name` is not a DNS name the CA signs."""
        var e = Self(Self.BAD_DNS_NAME)
        e.text = name.copy()
        return e^

    @staticmethod
    def signing(reason: String) -> Self:
        """The signing library failed, with `reason`."""
        var e = Self(Self.SIGNING)
        e.text = reason.copy()
        return e^

    def token(self) -> Optional[String]:
        """The refusal token, for the one refusal that has its own."""
        if self.kind == Self.VALIDITY_OVER_CAP:
            return Optional[String](String("validity_over_cap"))
        return Optional[String]()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.VALIDITY_OVER_CAP:
            writer.write("validity_over_cap: ", self.requested, " seconds asked for, at most ", self.cap, " allowed")
        elif k == Self.EMPTY_VALIDITY:
            writer.write("a certificate needs a validity of at least one second")
        elif k == Self.CLOCK_OUT_OF_RANGE:
            writer.write("the clock reads ", self.number, ", whose validity window does not fit a certificate")
        elif k == Self.BAD_SERIAL:
            writer.write("serial ", self.number, " is not one a certificate of this CA may carry")
        elif k == Self.BAD_HOST_ROLE_URI:
            writer.write("the host-role URI ", debug_str(self.text), " is not one a certificate carries")
        elif k == Self.NO_DNS_NAME:
            writer.write("a server certificate needs at least one DNS name")
        elif k == Self.BAD_DNS_NAME:
            writer.write(debug_str(self.text), " is not a DNS name the CA signs")
        else:
            writer.write("signing failed: ", self.text)


def _is_ascii(text: String) -> Bool:
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] >= 128:
            return False
    return True


def _is_label(label: String) -> Bool:
    try:
        _ = HostId.parse(label)
        return True
    except:
        return False


def _is_dns_name(name: String) -> Bool:
    """Whether `name` is at most 253 bytes of dot-separated labels of the host-id grammar."""
    var bytes = name.as_bytes()
    if len(bytes) > 253:
        return False
    var label = String()
    for i in range(len(bytes)):
        if bytes[i] == 46:
            if not _is_label(label):
                return False
            label = String()
        else:
            label += chr(Int(bytes[i]))
    return _is_label(label)


def _host_template(host_id: HostId, host_role_uri: String) raises SignError -> CertificateTemplate:
    """A host's client certificate, naming its host role by `host_role_uri` and the host by its id as a DNS name:
    nothing of the request is copied but its key.
    """
    if not _is_ascii(host_role_uri):
        raise SignError.bad_host_role_uri(host_role_uri)
    var template = CertificateTemplate(UInt64(0), Int64(0), Int64(0), String("host:") + host_id.as_str())
    template.uri_names.append(host_role_uri.copy())
    template.dns_names.append(host_id.as_str())
    template.key_usage = KeyUsage(True, False, False)
    template.client_auth = True
    return template^


def _server_template(dns: List[String], ips: List[IpAddr]) raises SignError -> CertificateTemplate:
    """The coordinator's server certificate: the DNS names, then the IP addresses, each in the order given. An address
    alone is no server certificate: at least one DNS name is needed."""
    if len(dns) == 0:
        raise SignError.no_dns_name()
    var template = CertificateTemplate(UInt64(0), Int64(0), Int64(0), String(SERVER_COMMON_NAME))
    for i in range(len(dns)):
        if not _is_dns_name(dns[i]):
            raise SignError.bad_dns_name(dns[i])
        template.dns_names.append(dns[i].copy())
    for i in range(len(ips)):
        template.ip_addresses.append(ips[i].octets())
    template.key_usage = KeyUsage(True, False, False)
    template.server_auth = True
    return template^


struct Ca[C: UnixClock](Movable):
    """The CA: its key, its certificate, and the clock its certificates start from."""

    var _key: P256PrivateKey
    var _bundle: CaBundle
    var _clock: Self.C
    var _host_role_uri: String
    """The URI a host certificate names its host role by."""

    def __init__(out self, *, var _checked: P256PrivateKey, var bundle: CaBundle, var clock: Self.C):
        """A CA of a key and the bundle of its certificate, which the caller has checked are a pair: only `make`
        and `load` call this."""
        self._key = _checked^
        self._bundle = bundle^
        self._clock = clock^
        self._host_role_uri = String(DEFAULT_HOST_ROLE_URI_PREFIX) + String(HOST_ROLE)

    @staticmethod
    def make(var clock: Self.C) raises CaError -> Self:
        """Makes the CA: a new P-256 key and its self-signed certificate (serial 1, CN `hostkeeper CA`, CA:TRUE with a
        path length of 0, keyCertSign and cRLSign), valid `CA_VALIDITY_SECS` from the clock's now. The caller writes
        `key_pkcs8_der()` (mode 0600) and the bundle's certificate (mode 0644).
        """
        var now = clock.now_unix()
        var window = Window.from_now(now, CA_VALIDITY_SECS)
        if not window:
            raise CaError.clock_out_of_range(now)
        var key: P256PrivateKey
        var certificate: List[UInt8]
        try:
            key = P256PrivateKey.generate()
            var template = CertificateTemplate(
                CA_SERIAL,
                Int64(window.value().not_before),
                Int64(window.value().not_after),
                String(CA_COMMON_NAME),
            )
            template.is_ca = True
            template.path_len = Optional[Int](0)
            template.key_usage = KeyUsage(False, True, True)
            certificate = certificate_self_sign(template, key)
        except e:
            raise CaError.signing(String(e))
        return Self(_checked=key^, bundle=CaBundle.of(certificate^), clock=clock^)

    @staticmethod
    def load(
        files: CaFiles, key_der: List[UInt8], certificate_der: List[UInt8], var clock: Self.C
    ) raises CaError -> Self:
        """Loads the CA made by `make` from the bytes of its two files, which the caller read; `files` only names them
        in a refusal. `CaError.BAD_KEY` for a key that is not a PKCS#8 ECDSA P-256 key, `BAD_CERTIFICATE` for a
        certificate that is not DER and `CERTIFICATE_NOT_OF_KEY` for one that carries another key.
        """
        var key: P256PrivateKey
        try:
            key = P256PrivateKey.from_pkcs8_der(Span(key_der))
        except e:
            var reason = String(e)
            if reason.startswith("NotP256"):
                reason = String("the key is not ECDSA P-256")
            raise CaError.bad_key(files.key, reason)
        try:
            _ = x509_parse_certificate(Span(certificate_der))
        except e:
            raise CaError.bad_certificate(files.certificate, String(e))
        var public_key: List[UInt8]
        try:
            public_key = key.public_key_der()
        except e:
            raise CaError.signing(String(e))
        if certificate_spki(Span(certificate_der)) != public_key:
            raise CaError.certificate_not_of_key(files.certificate)
        return Self(_checked=key^, bundle=CaBundle.of(certificate_der.copy()), clock=clock^)

    def with_host_role_uri_prefix(var self, prefix: String) -> Self:
        """The same CA, naming the host role of each host certificate by `prefix` followed by `HOST_ROLE`: the
        coordinator's `--host-role-uri-prefix`, which is visible ASCII. A prefix that is not ASCII makes every host
        certificate refused (`SignError.BAD_HOST_ROLE_URI`).
        """
        self._host_role_uri = prefix + String(HOST_ROLE)
        return self^

    def bundle(self) -> CaBundle:
        """The CA certificate and its SHA-256."""
        return self._bundle.copy()

    def key_pkcs8_der(self) -> List[UInt8]:
        """The CA's key as PKCS#8 DER: the bytes to write to the key file (mode 0600)."""
        return self._key.pkcs8_der()

    def issue_host(
        self, host_id: HostId, key: P256Key, validity_secs: UInt64, serial: UInt64
    ) raises SignError -> Certificate:
        """A host's client certificate for `host_id`, valid `validity_secs` from now (at most `HOST_VALIDITY_SECS`).
        The checks run in the order of the Rust CA: the names, an empty validity, the cap, the serial, the clock's
        window.
        """
        var template = _host_template(host_id, self._host_role_uri)
        return self._sign(template^, key, HOST_VALIDITY_SECS, validity_secs, serial)

    def issue_server(
        self, key: P256Key, dns: List[String], ips: List[IpAddr], validity_secs: UInt64, serial: UInt64
    ) raises SignError -> Certificate:
        """The coordinator's server certificate for the DNS names `dns` and the IP addresses `ips` (the addresses a
        daemon dials the coordinator by: the LAN listener's), named in that order, valid `validity_secs` from now (at
        most `SERVER_VALIDITY_CAP_SECS`). `SignError.NO_DNS_NAME` when `dns` is empty, whatever `ips` holds.
        """
        var template = _server_template(dns, ips)
        return self._sign(template^, key, SERVER_VALIDITY_CAP_SECS, validity_secs, serial)

    def _sign(
        self, var template: CertificateTemplate, key: P256Key, cap: UInt64, validity_secs: UInt64, serial: UInt64
    ) raises SignError -> Certificate:
        if validity_secs == 0:
            raise SignError.empty_validity()
        if validity_secs > cap:
            raise SignError.validity_over_cap(validity_secs, cap)
        if serial <= CA_SERIAL:
            raise SignError.bad_serial(serial)
        var now = self._clock.now_unix()
        var window = Window.from_now(now, validity_secs)
        if not window:
            raise SignError.clock_out_of_range(now)
        template.serial = serial
        template.not_before = Int64(window.value().not_before)
        template.not_after = Int64(window.value().not_after)
        var spki = key.spki_der()
        var issuer = self._bundle.certificate_der()
        var der: List[UInt8]
        try:
            der = certificate_sign(template, Span(spki), self._key, Span(issuer))
        except e:
            raise SignError.signing(String(e))
        return Certificate(der^, serial, window.value().not_before, window.value().not_after)
