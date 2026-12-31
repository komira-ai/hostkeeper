# =============================================================================
# verify.mojo -- the checks a certificate passes before it is stored, or used
# from the pki directory (design section 5.7, step 4).
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/verify.rs. `check`, which reads no
# clock, in order:
#
# - the host id is a host id (and, for a renewal or a return, the host's own);
# - the certificate and the CA bundle are PEM;
# - the bundle holds the CA whose SHA-256 is the pinned `ca_sha256`;
# - the certificate is issued by that CA: its issuer is the CA's subject, both of
#   its signature algorithm fields are ECDSA with SHA-256 without parameters, and
#   its signature verifies under the CA's P-256 key;
# - its key is the key the host holds;
# - its subject is exactly `host:<id>`;
# - it is not a CA, each of the extensions read here decodes and appears once,
#   every extension it marks critical is one checked here (basic constraints,
#   key usage and extended key usage, which are decoded; a critical subject
#   alternative name is refused, because the daemon does not read it), a key usage
#   it carries allows digital signatures, and its extended key usage allows client
#   authentication.
#
# `verify` is `check` and the validity window on the wall clock.
#
# A certificate that passes `check` is also compared with the host client
# certificate the CA issues now (design 4.4): `Verified.as_issued`. Its DNS names
# are exactly one, the host id (a certificate issued before the CA named the host
# by a DNS name has none), and its extended key usage is client authentication
# alone. A difference refuses nothing; the enroller renews such a certificate at
# once. `certifies` is what a stored certificate that fails `check` must still
# pass to be returned with `renewal_of`: its subject names this host and it
# certifies the key the host holds.
#
# Where the port differs from the Rust crate, because komira's parser differs: the
# issuer is compared as the raw bytes of its Name (the same for DER); the checks
# from the subject on read the certificate through komira's `x509_parse_certificate`,
# and a certificate it refuses there is `NOT_PEM`.
# =============================================================================

from crypto import hex_lower
from crypto.cert import (
    X509Certificate,
    x509_basic_constraints,
    x509_extended_key_usage,
    x509_oid_kp_client_auth,
    x509_parse_certificate,
    x509_subject_alt_names,
)
from encoding import PEM_LABEL_CERTIFICATE, pem_decode

from hostkeeper_enrollment.profile import P256Key

from hostkeeper_enroll._certs import (
    RawCert,
    key_usage_digital_signature,
    oid_text,
    pem_certificates,
    raw_cert,
    window,
)
from hostkeeper_enroll.key import HostKey
from hostkeeper_enroll.validity import WallClock, leaf_valid_now
from hostkeeper_enroll.wire import HostId, Issued, sha256_list


struct Refusal(Copyable, Equatable, Movable, Writable):
    """Why a certificate was refused. Nothing is stored for any of them."""

    comptime NO_HOST_ID: Int = 0
    comptime OTHER_HOST: Int = 1
    comptime NOT_PEM: Int = 2
    comptime BUNDLE_NOT_PEM: Int = 3
    comptime NO_PINNED_CA: Int = 4
    comptime ISSUER: Int = 5
    comptime ALGORITHM: Int = 6
    comptime NOT_SIGNED_BY_CA: Int = 7
    comptime OTHER_KEY: Int = 8
    comptime SUBJECT: Int = 9
    comptime CA: Int = 10
    comptime CRITICAL_EXTENSION: Int = 11
    comptime KEY_USAGE: Int = 12
    comptime NO_CLIENT_AUTH: Int = 13
    comptime NOT_VALID_NOW: Int = 14

    var kind: Int
    var held: Optional[HostId]
    """The host this host is, for `OTHER_HOST`."""
    var issued: Optional[HostId]
    """The host the certificate is for, for `OTHER_HOST`."""
    var text: String
    """The subject a certificate must have (`SUBJECT`), or the dotted OID of the critical extension
    (`CRITICAL_EXTENSION`)."""
    var not_before: UInt64
    """The start of the window, for `NOT_VALID_NOW`."""
    var not_after: UInt64
    """The end of the window, for `NOT_VALID_NOW`."""

    def __init__(
        out self,
        kind: Int,
        var held: Optional[HostId],
        var issued: Optional[HostId],
        var text: String,
        not_before: UInt64,
        not_after: UInt64,
    ):
        self.kind = kind
        self.held = held^
        self.issued = issued^
        self.text = text^
        self.not_before = not_before
        self.not_after = not_after

    @staticmethod
    def _plain(kind: Int) -> Self:
        return Self(kind, Optional[HostId](), Optional[HostId](), String(), 0, 0)

    @staticmethod
    def no_host_id() -> Self:
        return Self._plain(Self.NO_HOST_ID)

    @staticmethod
    def other_host(held: HostId, issued: HostId) -> Self:
        return Self(Self.OTHER_HOST, Optional[HostId](held), Optional[HostId](issued), String(), 0, 0)

    @staticmethod
    def not_pem() -> Self:
        return Self._plain(Self.NOT_PEM)

    @staticmethod
    def bundle_not_pem() -> Self:
        return Self._plain(Self.BUNDLE_NOT_PEM)

    @staticmethod
    def no_pinned_ca() -> Self:
        return Self._plain(Self.NO_PINNED_CA)

    @staticmethod
    def issuer() -> Self:
        return Self._plain(Self.ISSUER)

    @staticmethod
    def algorithm() -> Self:
        return Self._plain(Self.ALGORITHM)

    @staticmethod
    def not_signed_by_ca() -> Self:
        return Self._plain(Self.NOT_SIGNED_BY_CA)

    @staticmethod
    def other_key() -> Self:
        return Self._plain(Self.OTHER_KEY)

    @staticmethod
    def subject(text: String) -> Self:
        return Self(Self.SUBJECT, Optional[HostId](), Optional[HostId](), text, 0, 0)

    @staticmethod
    def ca() -> Self:
        return Self._plain(Self.CA)

    @staticmethod
    def critical_extension(oid: String) -> Self:
        return Self(Self.CRITICAL_EXTENSION, Optional[HostId](), Optional[HostId](), oid, 0, 0)

    @staticmethod
    def key_usage() -> Self:
        return Self._plain(Self.KEY_USAGE)

    @staticmethod
    def no_client_auth() -> Self:
        return Self._plain(Self.NO_CLIENT_AUTH)

    @staticmethod
    def not_valid_now(not_before: UInt64, not_after: UInt64) -> Self:
        return Self(Self.NOT_VALID_NOW, Optional[HostId](), Optional[HostId](), String(), not_before, not_after)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.held == other.held
            and self.issued == other.issued
            and self.text == other.text
            and self.not_before == other.not_before
            and self.not_after == other.not_after
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_HOST_ID:
            writer.write("the coordinator named no valid host id")
        elif self.kind == Self.OTHER_HOST:
            writer.write(
                "the certificate is for host ",
                self.issued.value(),
                ", not for this host, ",
                self.held.value(),
            )
        elif self.kind == Self.NOT_PEM:
            writer.write("the certificate is not one PEM certificate")
        elif self.kind == Self.BUNDLE_NOT_PEM:
            writer.write("the CA bundle is not PEM certificates")
        elif self.kind == Self.NO_PINNED_CA:
            writer.write("the CA bundle does not hold the CA whose SHA-256 is the pinned ca_sha256")
        elif self.kind == Self.ISSUER:
            writer.write("the certificate's issuer is not the pinned CA")
        elif self.kind == Self.ALGORITHM:
            writer.write("the certificate's signature algorithm is not ECDSA with SHA-256 in both its fields")
        elif self.kind == Self.NOT_SIGNED_BY_CA:
            writer.write("the certificate is not signed by the pinned CA")
        elif self.kind == Self.OTHER_KEY:
            writer.write("the certificate is for another key than the one this host holds")
        elif self.kind == Self.SUBJECT:
            writer.write("the certificate's subject is not exactly ", self.text)
        elif self.kind == Self.CA:
            writer.write("the certificate is a CA certificate")
        elif self.kind == Self.CRITICAL_EXTENSION:
            writer.write(
                "the certificate marks the extension ", self.text, " critical, which this daemon does not check"
            )
        elif self.kind == Self.KEY_USAGE:
            writer.write("the certificate's key usage does not allow digital signatures")
        elif self.kind == Self.NO_CLIENT_AUTH:
            writer.write("the certificate does not allow client authentication")
        else:
            writer.write(
                "the certificate is not valid now: it is valid from ",
                self.not_before,
                " through ",
                self.not_after,
            )


struct Verified(Copyable, Equatable, Movable):
    """A certificate that passed every check."""

    var host_id: HostId
    var not_before: UInt64
    var not_after: UInt64
    var as_issued: Bool
    """It is as the CA issues a host certificate now; see the module header."""

    def __init__(out self, host_id: HostId, not_before: UInt64, not_after: UInt64, as_issued: Bool):
        self.host_id = host_id
        self.not_before = not_before
        self.not_after = not_after
        self.as_issued = as_issued

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.not_before == other.not_before
            and self.not_after == other.not_after
            and self.as_issued == other.as_issued
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Certified(Copyable, Equatable, Movable):
    """What `certifies` finds: the host a certificate names, and its validity window."""

    var host_id: HostId
    var not_before: UInt64
    var not_after: UInt64

    def __init__(out self, host_id: HostId, not_before: UInt64, not_after: UInt64):
        self.host_id = host_id
        self.not_before = not_before
        self.not_after = not_after

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.not_before == other.not_before
            and self.not_after == other.not_after
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def sha256_hex(bytes: Span[UInt8, _]) -> String:
    """The lower-case hex SHA-256 of `bytes`."""
    var digest = sha256_list(bytes)
    return hex_lower(Span(digest))


def _ecdsa_with_sha256() -> List[UInt8]:
    """The DER of the AlgorithmIdentifier ecdsa-with-SHA256, without parameters."""
    return [0x30, 0x0A, 0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]


def _common_name_oid() -> List[UInt32]:
    var oid: List[UInt32] = [2, 5, 4, 3]
    return oid^


def _known_critical(oid: List[UInt32]) -> Bool:
    """Whether `oid` is basic constraints (id-ce 19), key usage (id-ce 15) or extended key usage (id-ce 37)."""
    var basic: List[UInt32] = [2, 5, 29, 19]
    var usage: List[UInt32] = [2, 5, 29, 15]
    var extended: List[UInt32] = [2, 5, 29, 37]
    return oid == basic or oid == usage or oid == extended


def _common_name(cert: X509Certificate) -> Optional[String]:
    """The subject's common name when the subject is that one attribute and nothing else."""
    if len(cert.subject) != 1:
        return Optional[String]()
    if cert.subject[0].oid != _common_name_oid():
        return Optional[String]()
    return Optional[String](cert.subject[0].value.copy())


def _signed_by(leaf: RawCert, ca: RawCert) -> Bool:
    """The certificate's signature verifies under `ca`'s P-256 key."""
    try:
        var key = P256Key.from_spki(Span(ca.spki))
        return key.verify(Span(leaf.tbs), Span(leaf.signature))
    except:
        return False


def _first_certificate(cert_pem: String) raises -> List[UInt8]:
    """The DER of the first PEM block of `cert_pem`, which must be a certificate."""
    return pem_decode(cert_pem, PEM_LABEL_CERTIFICATE)


def _as_issued(cert: X509Certificate, host_id: HostId, purposes: List[List[UInt32]]) -> Bool:
    """`cert`, a certificate of `host_id` whose extended key usage is `purposes`, is as the CA issues it now: its DNS
    names are exactly the host id, and `purposes` is client authentication alone. A subject alternative name that does
    not decode names no DNS name.
    """
    var dns = List[String]()
    try:
        var names = x509_subject_alt_names(cert)
        if names:
            dns = names.value().dns_names.copy()
    except:
        dns = List[String]()
    if len(dns) != 1 or dns[0] != host_id.as_str():
        return False
    return len(purposes) == 1 and purposes[0] == x509_oid_kp_client_auth()


def _check_usage(cert: X509Certificate) raises Refusal -> List[List[UInt32]]:
    """The certificate is an end entity for client authentication (see the module header); the purposes of its extended
    key usage.
    """
    # An extension that does not decode, or appears twice, refuses as its check would.
    var is_ca = False
    try:
        var constraints = x509_basic_constraints(cert)
        if constraints:
            is_ca = constraints.value().ca
    except:
        raise Refusal.ca()
    if is_ca:
        raise Refusal.ca()
    for i in range(len(cert.extensions)):
        if cert.extensions[i].critical and not _known_critical(cert.extensions[i].oid):
            raise Refusal.critical_extension(oid_text(cert.extensions[i].oid))
    var has_usage = False
    var signs = False
    try:
        var found = key_usage_digital_signature(cert)
        if found:
            has_usage = True
            signs = found.value()
    except:
        raise Refusal.key_usage()
    if has_usage and not signs:
        raise Refusal.key_usage()
    var purposes = List[List[UInt32]]()
    var allowed = False
    try:
        var usage = x509_extended_key_usage(cert)
        if usage:
            allowed = usage.value().has(x509_oid_kp_client_auth())
            purposes = usage.value().purposes.copy()
    except:
        raise Refusal.no_client_auth()
    if not allowed:
        raise Refusal.no_client_auth()
    return purposes^


def check(
    issued: Issued, key: HostKey, pin: String, held: Optional[HostId]
) raises Refusal -> Verified:
    """Every check but the validity window; see the module header. `held` is the host's own id when it renews or
    returns.
    """
    var parsed_id = HostId.new(issued.host_id)
    if not parsed_id:
        raise Refusal.no_host_id()
    var host_id = parsed_id.value()
    if held and held.value() != host_id:
        raise Refusal.other_host(held.value(), host_id)
    var leaf_der = List[UInt8]()
    var leaf = Optional[RawCert]()
    try:
        leaf_der = _first_certificate(issued.cert_pem)
        leaf = Optional[RawCert](raw_cert(Span(leaf_der)))
    except:
        raise Refusal.not_pem()
    var ca = Optional[RawCert]()
    var found_bundle = False
    try:
        var bundle = pem_certificates(issued.ca_bundle_pem)
        var parsed = List[RawCert]()
        for i in range(len(bundle)):
            parsed.append(raw_cert(Span(bundle[i])))
        found_bundle = True
        for i in range(len(parsed)):
            if sha256_hex(Span(parsed[i].der)) == pin:
                ca = Optional[RawCert](parsed[i].copy())
                break
    except:
        found_bundle = False
    if not found_bundle:
        raise Refusal.bundle_not_pem()
    if not ca:
        raise Refusal.no_pinned_ca()
    ref raw = leaf.value()
    ref pinned = ca.value()
    if raw.issuer != pinned.subject:
        raise Refusal.issuer()
    var sha256_alg = _ecdsa_with_sha256()
    if raw.inner_alg != raw.outer_alg or raw.inner_alg != sha256_alg:
        raise Refusal.algorithm()
    if not _signed_by(raw, pinned):
        raise Refusal.not_signed_by_ca()
    if raw.spki != key.spki_der():
        raise Refusal.other_key()
    var cert = Optional[X509Certificate]()
    try:
        cert = Optional[X509Certificate](x509_parse_certificate(Span(leaf_der)))
    except:
        raise Refusal.not_pem()
    var subject = host_id.subject()
    var name = _common_name(cert.value())
    if not name or name.value() != subject:
        raise Refusal.subject(subject)
    var purposes = _check_usage(cert.value())
    var as_issued = _as_issued(cert.value(), host_id, purposes)
    var times = window(cert.value())
    return Verified(host_id, times[0], times[1], as_issued)


def verify[
    W: WallClock
](issued: Issued, key: HostKey, pin: String, held: Optional[HostId], wall: W) raises Refusal -> Verified:
    """`check`, then the validity window on `wall`."""
    var verified = check(issued, key, pin, held)
    if not leaf_valid_now(wall, verified.not_before, verified.not_after):
        raise Refusal.not_valid_now(verified.not_before, verified.not_after)
    return verified^


def certifies(cert_pem: String, key: HostKey) -> Optional[Certified]:
    """The host `cert_pem` names, and its validity window, when it is one PEM certificate whose subject is exactly
    `host:<id>` for a valid host id and it certifies `key`; `None` otherwise. Nothing else is checked: this is what a
    stored certificate that fails `check` for its issuer or its usage must pass to be returned with `renewal_of`.
    """
    try:
        var der = _first_certificate(cert_pem)
        var raw = raw_cert(Span(der))
        var cert = x509_parse_certificate(Span(der))
        var name = _common_name(cert)
        if not name:
            return Optional[Certified]()
        var text = name.value()
        if not text.startswith("host:"):
            return Optional[Certified]()
        var host_id = HostId.new(String(text[byte=5 : len(text.as_bytes())]))
        if not host_id:
            return Optional[Certified]()
        if raw.spki != key.spki_der():
            return Optional[Certified]()
        var times = window(cert)
        return Optional[Certified](Certified(host_id.value(), times[0], times[1]))
    except:
        return Optional[Certified]()
