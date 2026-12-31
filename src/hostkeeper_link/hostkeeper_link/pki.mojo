# =============================================================================
# pki.mojo -- the host's client certificate and key, read from the pki directory.
# =============================================================================
#
# The port of crates/hostkeeper-link/src/pki.rs. `PkiCertSource` reads the pair at every call: `<root>/current` is a link to
# a generation directory (an absolute target replaces the root), the generation holds `cert.pem` (the certificate chain, PEM)
# and `key` (the private key, PKCS#8 DER, P-256). A pair that is read and checks (the certificate is PEM, the key a P-256
# PKCS#8 key, and the key is the certificate's) is the one in use, and its key is given to the link as PKCS#8 PEM. A pair
# that does not is not used: the last good pair is kept when there is one, and one `error:` line is logged for each change of
# what is wrong. An absent `current` is a host not enrolled, and forgets the last good pair.
#
# Deviations from the Rust: the pair is checked with komira's `P256PrivateKey` (`matches_certificate` compares the key to the
# certificate's public key) where Rust compares the two public key encodings; the fault texts and the one line per change
# are the same.
# =============================================================================

from std.memory import ArcPointer

from crypto.cert import P256PrivateKey, x509_parse_certificate
from encoding import pem_decode
from sync import SpinMutex

from hostkeeper_steps._sys import IoError, join, read_file, readlink
from hostkeeper_steps._text import is_utf8

from hostkeeper_link.port_traits import CertSource
from hostkeeper_link.ports import CertState, ClientIdentity, Log

comptime CURRENT: StaticString = "current"
comptime CERT: StaticString = "cert.pem"
comptime KEY: StaticString = "key"
comptime CA: StaticString = "ca.pem"


struct _Refused(Copyable, Equatable, Movable):
    var fault: String
    var cert: List[UInt8]
    var key: List[UInt8]

    def __init__(out self, var fault: String, var cert: List[UInt8], var key: List[UInt8]):
        self.fault = fault^
        self.cert = cert^
        self.key = key^

    def __eq__(self, other: Self) -> Bool:
        return self.fault == other.fault and self.cert == other.cert and self.key == other.key

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Kept(Movable):
    var lock: SpinMutex
    var good: Optional[ClientIdentity]
    var refused: Optional[_Refused]

    def __init__(out self):
        self.lock = SpinMutex()
        self.good = None
        self.refused = None


struct _Read(Movable):
    comptime ABSENT: Int = 0
    comptime PAIR: Int = 1
    comptime REFUSED: Int = 2

    var kind: Int
    var identity: Optional[ClientIdentity]
    var refused: Optional[_Refused]

    def __init__(out self, kind: Int, var identity: Optional[ClientIdentity], var refused: Optional[_Refused]):
        self.kind = kind
        self.identity = identity^
        self.refused = refused^


def _unreadable(path: String, error: IoError) -> _Read:
    return _Read(
        _Read.REFUSED,
        None,
        Optional[_Refused](_Refused(path + " cannot be read: " + String(error), List[UInt8](), List[UInt8]())),
    )


def _fault_text(code: Int, cert: String, key: String) -> String:
    if code == 0:
        return cert + " does not begin with a PEM certificate"
    if code == 1:
        return key + " is not a P-256 PKCS#8 key"
    return "the key " + key + " does not match the certificate " + cert


def _pair(cert_pem: List[UInt8], key_der: List[UInt8], mut key_pem: String) -> Int:
    """Checks the pair: 0 when the certificate is not PEM, 1 when the key is not a P-256 PKCS#8 key, 2 when the key is not the
    certificate's, -1 when the pair is good (and `key_pem` is its key as PKCS#8 PEM)."""
    var leaf: List[UInt8]
    if not is_utf8(Span(cert_pem)):
        return 0
    try:
        leaf = pem_decode(String(unsafe_from_utf8=Span(cert_pem)), "CERTIFICATE")
        _ = x509_parse_certificate(Span(leaf))
    except:
        return 0
    var key: P256PrivateKey
    try:
        key = P256PrivateKey.from_pkcs8_der(Span(key_der))
    except:
        return 1
    try:
        if not key.matches_certificate(Span(leaf)):
            return 2
        key_pem = key.pkcs8_pem()
    except:
        return 2
    return -1


def _read(root: String, link: String) -> _Read:
    var generation: String
    try:
        var target = readlink(link)
        if target.startswith("/"):
            generation = target^
        else:
            generation = join(root, target)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return _Read(_Read.ABSENT, None, None)
        return _unreadable(link, e)
    var cert_path = join(generation, String(CERT))
    var key_path = join(generation, String(KEY))
    var cert: List[UInt8]
    var key: List[UInt8]
    try:
        cert = read_file(cert_path)
    except e:
        return _unreadable(cert_path, e)
    try:
        key = read_file(key_path)
    except e:
        return _unreadable(key_path, e)
    var key_pem = String()
    var fault = _pair(cert, key, key_pem)
    if fault < 0:
        return _Read(
            _Read.PAIR,
            Optional[ClientIdentity](ClientIdentity(cert^, List[UInt8](key_pem.as_bytes()))),
            None,
        )
    return _Read(
        _Read.REFUSED,
        None,
        Optional[_Refused](_Refused(_fault_text(fault, cert_path, key_path), cert^, key^)),
    )


struct PkiCertSource[G: Log](CertSource, Copyable, Movable):
    """The certificate source of the host: the pair of the pki directory's current generation."""

    var _root: String
    var _log: Self.G
    var _kept: ArcPointer[_Kept]

    def __init__(out self, root: String, var log: Self.G):
        self._root = root.copy()
        self._log = log^
        self._kept = ArcPointer[_Kept](_Kept())

    def current(mut self) -> CertState:
        var link = join(self._root, String(CURRENT))
        var read = _read(self._root, link)
        self._kept[].lock.lock()
        var state: CertState
        if read.kind == _Read.ABSENT:
            self._kept[].good = None
            self._kept[].refused = None
            state = CertState.not_enrolled(link)
        elif read.kind == _Read.PAIR:
            self._kept[].refused = None
            self._kept[].good = read.identity.copy()
            state = CertState.enrolled(read.identity.take())
        else:
            var refused = read.refused.take()
            var again = False
            if self._kept[].refused:
                again = self._kept[].refused.value() == refused
            if not again:
                var instead = String("no pair is used")
                if self._kept[].good:
                    instead = "the last good pair is kept"
                self._log.line(
                    "error: the client certificate and key are not used: " + refused.fault + "; " + instead
                )
            self._kept[].refused = Optional[_Refused](refused^)
            if self._kept[].good:
                state = CertState.enrolled(self._kept[].good.value().copy())
            else:
                state = CertState.not_enrolled(link)
        self._kept[].lock.unlock()
        return state^
