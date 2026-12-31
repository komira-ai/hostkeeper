# =============================================================================
# server_file.mojo -- the decision to make the coordinator's server certificate again, over the bytes of its file.
# =============================================================================
#
# The port of the server certificate part of crates/hostkeeper-coordinator/src/enrollment/setup.rs (`server_due`,
# `held_of`, `ServerFile::keep`, `server_pem`, `pem`). The file holds the certificate, the CA certificate and the new
# key, as PEM. `ServerFile.keep` is given the file's current bytes (None when there are none or they cannot be read), the
# DNS names and the IP addresses the certificate is for, the CA, the store (for a serial) and the time, and answers the
# file the coordinator serves from now on: the current one when its first certificate names exactly the DNS names and the
# IP addresses asked for (compared as sets) and is not due (a third of its validity or less left), else a new one, with a
# new key, a serial from the store and the longest validity the CA signs a server certificate for. The file itself is not
# read or written here (the trusted open of komira's step K57 and the atomic write are the listener's, steps H9 and H11):
# the caller reads the bytes and writes `pem`.
#
# Differences from the Rust:
#   * Bytes in, bytes out: no `Fs` port, no temporary file, no mode (the file is the listener's). The Rust `Kept.renewed` is `renewed`.
#   * A held certificate's names are compared as the Rust `BTreeSet<Name>` is: its DNS names with the DNS names asked for and
#     its IP addresses, as their 4 or 16 bytes, with the bytes of the addresses asked for, each as a set; one that names a
#     URI or any other name differs from the names asked for.
#   * `due` is `now >= not_after - (not_after - not_before) / 3`, as the Rust (integer division of the life). The key of
#     the new certificate is a P-256 key of komira's `P256PrivateKey` (the Rust uses rcgen), written PKCS#8 as
#     `PRIVATE KEY`.
#   * A failure is `RpcError.internal()` after the text was logged; the Rust returns the text.
#   * The log lines of the Rust (`renamed`, `renewed`) are logged here with the same texts.
# =============================================================================

from crypto.cert import (
    DerTime,
    P256PrivateKey,
    x509_parse_certificate,
    x509_subject_alt_names,
)
from encoding import pem_decode, pem_encode
from log import ArgStr, Field, error, info

from hostkeeper_config.ip import IpAddr
from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_enrollment.issue import Ca, SERVER_VALIDITY_CAP_SECS
from hostkeeper_enrollment.profile import P256Key
from hostkeeper_enrollment.records import Records
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.store_post import allocate_serial
from hostkeeper_enrollment.validity import UnixClock

comptime _MODULE = "hostkeeper_coordinator_enrollment.server_file"


def pem(label: String, der: Span[UInt8, _]) raises -> String:
    """`der` as one PEM block labelled `label`: base64 in lines of 64 characters."""
    return pem_encode(label, der)


def server_due(not_before: UInt64, not_after: UInt64) -> UInt64:
    """The time a server certificate valid from `not_before` to `not_after` is made again: when a third of its validity is
    left (its end less a third of its life). A window that ends before it starts is due at its end."""
    if not_after <= not_before:
        return not_after
    return not_after - (not_after - not_before) // 3


def _unix(t: DerTime) -> Int64:
    """The unix seconds of a certificate's time (days from civil, after Howard Hinnant)."""
    var y = Int64(Int(t.year))
    var m = Int64(Int(t.month))
    var d = Int64(Int(t.day))
    if m <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var doy = (153 * ((m + 9) % 12) + 2) // 5 + d - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    var days = era * 146097 + doe - 719468
    return days * 86400 + Int64(Int(t.hour)) * 3600 + Int64(Int(t.minute)) * 60 + Int64(Int(t.second))


struct _Held(Copyable, Movable):
    """What the certificate a server certificate file starts with holds that decides whether it is made again: its validity,
    as unix seconds, and its subjectAltNames."""

    var not_before: Int64
    var not_after: Int64
    var dns_names: List[String]
    var ip_addresses: List[List[UInt8]]
    """Its IP addresses, each its 4 or 16 bytes as the certificate holds them."""
    var other_names: Bool
    """Whether it names a URI or any other name than a DNS name or an IP address."""

    def __init__(
        out self,
        not_before: Int64,
        not_after: Int64,
        var dns_names: List[String],
        var ip_addresses: List[List[UInt8]],
        other_names: Bool,
    ):
        self.not_before = not_before
        self.not_after = not_after
        self.dns_names = dns_names^
        self.ip_addresses = ip_addresses^
        self.other_names = other_names

    def names_are(self, names: List[String], ips: List[IpAddr]) -> Bool:
        """Whether the names it holds are exactly the DNS names `names` and the IP addresses `ips`, each as a set (their
        order is not looked at)."""
        if self.other_names:
            return False
        if not _same_names(self.dns_names, names):
            return False
        var wanted = List[List[UInt8]]()
        for i in range(len(ips)):
            wanted.append(ips[i].octets())
        return _same_addresses(self.ip_addresses, wanted)

    def due(self, now: UInt64) -> Bool:
        """Whether less than a third of its validity is left at `now`."""
        var third = (self.not_after - self.not_before) // 3
        if third < 0:
            third = 0
        var shown = Int64(now) if now <= UInt64(0x7FFF_FFFF_FFFF_FFFF) else Int64(0x7FFF_FFFF_FFFF_FFFF)
        return shown >= self.not_after - third


def _has(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def _same_names(a: List[String], b: List[String]) -> Bool:
    """Whether every name of `a` is in `b` and every name of `b` in `a`."""
    for i in range(len(a)):
        if not _has(b, a[i]):
            return False
    for i in range(len(b)):
        if not _has(a, b[i]):
            return False
    return True


def _has_address(addresses: List[List[UInt8]], address: List[UInt8]) -> Bool:
    for i in range(len(addresses)):
        if addresses[i] == address:
            return True
    return False


def _same_addresses(a: List[List[UInt8]], b: List[List[UInt8]]) -> Bool:
    """Whether every address of `a` is in `b` and every address of `b` in `a`, each as its bytes."""
    for i in range(len(a)):
        if not _has_address(b, a[i]):
            return False
    for i in range(len(b)):
        if not _has_address(a, b[i]):
            return False
    return True


def _held_of(file: List[UInt8]) -> Optional[_Held]:
    """What the certificate the server certificate file whose bytes are `file` starts with holds; None when its first PEM
    block is no certificate. A subjectAltName extension that does not parse names nothing."""
    try:
        var der = pem_decode(Span(file), "CERTIFICATE")
        var certificate = x509_parse_certificate(Span(der))
        var dns = List[String]()
        var ips = List[List[UInt8]]()
        var other = False
        try:
            var names = x509_subject_alt_names(certificate)
            if names:
                for i in range(len(names.value().dns_names)):
                    dns.append(names.value().dns_names[i])
                for i in range(len(names.value().ip_addresses)):
                    ips.append(names.value().ip_addresses[i].copy())
                other = len(names.value().uris) > 0 or names.value().other_names > 0
        except:
            dns = List[String]()
            ips = List[List[UInt8]]()
            other = False
        return Optional[_Held](_Held(_unix(certificate.not_before), _unix(certificate.not_after), dns^, ips^, other))
    except:
        return Optional[_Held]()


def _text(names: List[String]) -> String:
    var out = String("[")
    for i in range(len(names)):
        if i > 0:
            out += ", "
        out += String('"') + names[i] + String('"')
    out += "]"
    return out^


def _ips_text(ips: List[IpAddr]) -> String:
    """The addresses as the Rust `Debug` of a `Vec<IpAddr>` writes them: `[192.0.2.7, 2001:db8::7]`."""
    var out = String("[")
    for i in range(len(ips)):
        if i > 0:
            out += ", "
        out += String(ips[i])
    out += "]"
    return out^


def _failed(why: String) -> RpcError:
    error[
        "cannot renew the coordinator's server certificate; the one in use is still served",
        _MODULE,
    ](Field("why", ArgStr(why)))
    return RpcError.internal()


struct ServerFile(Copyable, Movable):
    """The coordinator's server certificate file, as `keep` decides it should be."""

    var names: List[String]
    """The DNS names the certificate is for."""
    var ips: List[IpAddr]
    """The IP addresses the certificate is for."""
    var pem: List[UInt8]
    """The file: the certificate, the CA certificate and the key, as PEM."""
    var not_after: UInt64
    """The end of the validity of the certificate the file starts with, in unix seconds."""
    var renewed: Bool
    """Whether the file was made again by this look."""

    def __init__(
        out self, var names: List[String], var ips: List[IpAddr], var pem: List[UInt8], not_after: UInt64, renewed: Bool
    ):
        self.names = names^
        self.ips = ips^
        self.pem = pem^
        self.not_after = not_after
        self.renewed = renewed

    @staticmethod
    def keep[
        C: UnixClock, R: Records
    ](
        current: Optional[List[UInt8]],
        names: List[String],
        ips: List[IpAddr],
        ca: Ca[C],
        mut store: EnrollmentStore[R],
        now: UInt64,
    ) raises RpcError -> Self:
        """The file for the DNS names `names` and the IP addresses `ips` at `now`, given the bytes of the file there is (None
        when there is none or it cannot be read): `current` itself when its first certificate names exactly `names` and
        `ips` (a DNS name or an address added, removed or changed makes it again; their order is not looked at) and is not
        due ([`server_due`]); else a new file, made with a new key, a serial from `store`, and a certificate `ca` signs for
        `SERVER_VALIDITY_CAP_SECS`, the DNS names and then the addresses in the order given.

        Raises `RpcError.internal()` (logged) when the key, the serial or the certificate cannot be made: the file in use is
        then still the caller's.
        """
        if current:
            var held = _held_of(current.value())
            if held:
                var same = held.value().names_are(names, ips)
                if not same:
                    info["the server certificate names other names than the flags: making it again", _MODULE](
                        Field("names", ArgStr(_text(names))), Field("ips", ArgStr(_ips_text(ips)))
                    )
                elif not held.value().due(now) and held.value().not_after >= 0:
                    return Self(names.copy(), ips.copy(), current.value().copy(), UInt64(held.value().not_after), False)
        return Self._made(names, ips, ca, store)

    @staticmethod
    def _made[
        C: UnixClock, R: Records
    ](names: List[String], ips: List[IpAddr], ca: Ca[C], mut store: EnrollmentStore[R]) raises RpcError -> Self:
        var text: String
        var not_after: UInt64
        try:
            var key = P256PrivateKey.generate()
            var spki = key.public_key_der()
            var pkcs8 = key.pkcs8_der()
            var serial = allocate_serial(store)
            var checked = P256Key.from_spki(Span(spki))
            var certificate = ca.issue_server(checked, names, ips, SERVER_VALIDITY_CAP_SECS, serial)
            not_after = certificate.not_after
            var ca_der = ca.bundle().certificate_der()
            text = (
                pem_encode("CERTIFICATE", Span(certificate.der))
                + pem_encode("CERTIFICATE", Span(ca_der))
                + pem_encode("PRIVATE KEY", Span(pkcs8))
            )
        except e:
            raise _failed(String(e))
        var bytes = List[UInt8]()
        for b in text.as_bytes():
            bytes.append(b)
        info["made the coordinator's server certificate", _MODULE](
            Field("names", ArgStr(_text(names))), Field("ips", ArgStr(_ips_text(ips)))
        )
        return Self(names.copy(), ips.copy(), bytes^, not_after, True)
