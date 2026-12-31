# =============================================================================
# tls_pki.mojo -- the certificates the TLS stand-ins present and the clients
# of the tests present back.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/grpc/server.rs `Pki` and of crates/hostkeeper-link/tests/heartbeat/tls.rs
# `Ca`/`Leaf`: a CA made by `hostkeeper_enrollment` (the code the coordinator runs), a server certificate for DNS names
# of the test, and host certificates with their keys, which can be written to files for a client to read. Its clock is
# a `SharedClock` that starts at the real time, because s2n checks a certificate against the real clock; a test that
# moves the clock far from it must not use that CA's certificates in a handshake.
#
# Differences from the Rust: a server certificate of the stand-ins names DNS names only (`server_identity` asks
# `hostkeeper_enrollment` for no IP address), so a test dials `localhost` or a name of example.com, never an address;
# and a host certificate carries the host-role URI and the host id as its DNS name, nothing else (forced by
# `hostkeeper_enrollment`).
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64
from crypto.cert import CertificateTemplate, KeyUsage, P256PrivateKey, certificate_sign
from encoding import pem_encode
from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd

from hostkeeper_config.ip import IpAddr

from hostkeeper_enrollment import (
    Ca,
    HOST_VALIDITY_SECS,
    HostId,
    P256Key,
    SERVER_COMMON_NAME,
    SERVER_VALIDITY_CAP_SECS,
)

from hostkeeper_testkit.shared_clock import SharedClock


struct _SerialCell(Movable):
    var word: AtomicI64

    def __init__(out self):
        # 1 is the CA certificate's own serial, which the CA refuses for any other certificate.
        self.word = AtomicI64(Int64(2))


@fieldwise_init
struct ServerIdentity(Copyable, Movable):
    """What a TLS server takes: its certificate and key as PEM (the key PKCS#8), and the certificate's DER."""

    var cert_pem: String
    var key_pem: String
    var cert_der: List[UInt8]


@fieldwise_init
struct HostPair(Copyable, Movable):
    """A host's client certificate and its key."""

    var host_id: String
    var cert_pem: String
    var key_pem: String
    var cert_der: List[UInt8]
    var key_pkcs8_der: List[UInt8]


@fieldwise_init
struct PairFiles(Copyable, Movable):
    """The two files of a host's pair on disk: the arguments of a client identity."""

    var cert_path: String
    var key_path: String


def _write_file(path: String, text: String, mode: Int) raises:
    """Writes `text` to the file `path`, replacing it, and sets its mode to `mode` with fchmod on the open descriptor, so
    a file that already existed gets `mode` too and the umask does not change it; raises when it cannot be."""
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE
    var fd = _open_file(path, flags, mode)
    try:
        fchmod(fd.raw(), mode)
    except e:
        raise Error("stand-in: the mode of the file " + path + " could not be set: " + String(e))
    try:
        _ = write_all_fd(fd.raw(), text.as_bytes(), "stand-in: the file")
    except e:
        raise Error("stand-in: the file " + path + " could not be written: " + String(e))
    _ = fd^


def _open_file(path: String, flags: OpenFlags, mode: Int) raises -> OwnedFd:
    try:
        return openat(at_cwd(), path, flags, mode)
    except e:
        raise Error("stand-in: the file " + path + " could not be opened: " + String(e))


struct TestPki(Movable):
    """A CA, and what it signs for the tests."""

    var clock: SharedClock
    """The CA's clock: copies share one time."""
    var ca: Ca[SharedClock]
    var _serial: ArcPointer[_SerialCell]

    def __init__(out self) raises:
        """A new CA whose window starts at the real now."""
        var clock = SharedClock()
        self.clock = clock.copy()
        self.ca = Ca[SharedClock].make(clock^)
        self._serial = ArcPointer[_SerialCell](_SerialCell())

    def __init__(out self, *, clock: SharedClock) raises:
        """A new CA that reads `clock`."""
        self.clock = clock.copy()
        self.ca = Ca[SharedClock].make(clock.copy())
        self._serial = ArcPointer[_SerialCell](_SerialCell())

    def ca_der(self) -> List[UInt8]:
        """The CA certificate, DER."""
        return self.ca.bundle().certificate_der()

    def ca_pem(self) raises -> String:
        """The CA certificate, PEM."""
        var der = self.ca_der()
        return pem_encode("CERTIFICATE", Span(der))

    def ca_sha256_hex(self) -> String:
        """The SHA-256 of the CA certificate as 64 hex digits: the `ca_sha256` pin of a daemon config."""
        return self.ca.bundle().sha256_hex()

    def issue_serial(self) -> UInt64:
        """The next serial number: 2, then one more each call."""
        return UInt64(self._serial[].word.fetch_add(Int64(1)))

    def server_identity(self, dns: List[String]) raises -> ServerIdentity:
        """A server certificate for the DNS names `dns`, signed by this CA, with a new key."""
        var key = P256PrivateKey.generate()
        var spki = key.public_key_der()
        var cert = self.ca.issue_server(
            P256Key.from_spki(Span(spki)), dns, List[IpAddr](), SERVER_VALIDITY_CAP_SECS, self.issue_serial()
        )
        return ServerIdentity(pem_encode("CERTIFICATE", Span(cert.der)), key.pkcs8_pem(), cert.der.copy())

    def server_chain_identity(self, dns: List[String]) raises -> ServerIdentity:
        """A server certificate for the DNS names `dns`, signed by this CA, with a new key, presented with the CA after it:
        the chain a coordinator presents (`cert_pem` holds both, leaf first; `cert_der` is the leaf's)."""
        var leaf = self.server_identity(dns)
        return ServerIdentity(leaf.cert_pem + self.ca_pem(), leaf.key_pem.copy(), leaf.cert_der.copy())

    def impostor_server_identity(self, dns: List[String]) raises -> ServerIdentity:
        """A certificate for the DNS names `dns` made for client authentication only, signed by this CA, to be presented
        as a server certificate, which a client must refuse."""
        var ca_pkcs8 = self.ca.key_pkcs8_der()
        var ca_key = P256PrivateKey.from_pkcs8_der(Span(ca_pkcs8))
        var key = P256PrivateKey.generate()
        var spki = key.public_key_der()
        var now = Int64(self.clock.now_unix())
        var template = CertificateTemplate(
            self.issue_serial(), now, now + Int64(HOST_VALIDITY_SECS), String(SERVER_COMMON_NAME)
        )
        for i in range(len(dns)):
            template.dns_names.append(dns[i].copy())
        template.key_usage = KeyUsage(True, False, False)
        template.client_auth = True
        var issuer = self.ca_der()
        var der = certificate_sign(template, Span(spki), ca_key, Span(issuer))
        return ServerIdentity(pem_encode("CERTIFICATE", Span(der)), key.pkcs8_pem(), der^)

    def host_pair(self, host_id: String) raises -> HostPair:
        """A host's client certificate for `host_id`, signed by this CA, with a new key."""
        var key = P256PrivateKey.generate()
        var spki = key.public_key_der()
        var cert = self.ca.issue_host(
            HostId.parse(host_id), P256Key.from_spki(Span(spki)), HOST_VALIDITY_SECS, self.issue_serial()
        )
        return HostPair(
            host_id.copy(),
            pem_encode("CERTIFICATE", Span(cert.der)),
            key.pkcs8_pem(),
            cert.der.copy(),
            key.pkcs8_der(),
        )

    def write_ca(self, dir: String, name: String) raises -> String:
        """Writes the CA certificate to the file `name` of the existing directory `dir`; the path, for a server's
        `client_ca_file` or a client's trust."""
        var path = dir + "/" + name
        _write_file(path, self.ca_pem(), 0o644)
        return path^

    def write_pair(self, pair: HostPair, dir: String, stem: String) raises -> PairFiles:
        """Writes `pair` to `<stem>-cert.pem` and `<stem>-key.pem` of the existing directory `dir` (the key file mode
        0600, the certificate file 0644, whether or not the files existed), replacing files of those names."""
        var cert_path = dir + "/" + stem + "-cert.pem"
        var key_path = dir + "/" + stem + "-key.pem"
        _write_file(cert_path, pair.cert_pem, 0o644)
        _write_file(key_path, pair.key_pem, 0o600)
        return PairFiles(cert_path^, key_path^)
