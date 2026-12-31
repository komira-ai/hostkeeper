# =============================================================================
# probe.mojo -- where the gRPC client of the enrollment gets the coordinator's CA.
# =============================================================================
#
# The port of the idea of crates/hostkeeper-enroll/src/grpc/probe.rs, changed in step H18 (design section 4, "What step H18
# settled"). The Rust probe ran a TLS handshake that sent nothing, took the last certificate of the chain the coordinator
# presented (the CA it ends in), and kept it when its SHA-256 was the pinned `ca_sha256`. komira's TLS client at the pinned revision exposes no peer certificate chain, and
# a new s2n call belongs in komira's `http_core` (rule M9), so this package cannot read the chain.
#
# What stands in for it is the `CaProbe` trait: the CA the coordinator's chain ends in, before anything is sent.
#
#   * `StoreProbe`, the production probe, gives the certificate of `<pki>/current/ca.pem` whose SHA-256 is the pin. A host that the
#     Rust daemon enrolled keeps its store across the switch to this one (design 1.1), so it renews and re-enrolls as before. A host
#     with no such certificate cannot enroll with this release: `ca_der` raises the one text that names the gap.
#   * `FakeProbe`, for the tests, gives the CA a test sets (as the handshake would), or raises a given error. Its copies share
#     state, so a test changes the CA of a probe a client already owns.
#
# Every call after the probe trusts only the CA the probe gave, as in Rust.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_steps._sys import join, read_text

from hostkeeper_enroll._certs import pem_certificates
from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.wire import TransportError


def no_pinned_ca_readable() -> String:
    """The text of the gap: no peer chain, and nothing in the store to stand in for it."""
    return (
        "the coordinator's CA cannot be read from its handshake: komira's TLS client gives no peer certificate chain, and the"
        " pki directory holds no certificate with the pinned SHA-256"
    )


trait CaProbe(Deinitable, Movable):
    """The CA the coordinator's chain ends in, read before anything is sent to it."""

    def ca_der(mut self) raises TransportError -> List[UInt8]:
        """The DER of that CA; raises why it could not be read."""
        ...


struct StoreProbe(CaProbe, Copyable, Movable):
    """The probe that reads the pinned CA from the store of the host: the certificate of `<pki_root>/current/ca.pem` whose SHA-256 is
    the pin."""

    var _root: String
    var _pin: Sha256Hex

    def __init__(out self, var pki_root: String, var pin: Sha256Hex):
        self._root = pki_root^
        self._pin = pin^

    @staticmethod
    def new(var pki_root: String, var pin: Sha256Hex) -> StoreProbe:
        """A probe of the store at `pki_root` for the CA whose SHA-256 is `pin`."""
        return StoreProbe(pki_root^, pin^)

    def ca_der(mut self) raises TransportError -> List[UInt8]:
        """The DER of the pinned CA in the current generation's `ca.pem`. A missing or unreadable file, one that is not PEM
        certificates, and one without the pinned certificate are the one error of `no_pinned_ca_readable`."""
        var text: String
        try:
            text = read_text(join(join(self._root, "current"), "ca.pem"))
        except:
            raise TransportError(no_pinned_ca_readable())
        var certificates: List[List[UInt8]]
        try:
            certificates = pem_certificates(text)
        except:
            raise TransportError(no_pinned_ca_readable())
        for i in range(len(certificates)):
            if sha256_hex(Span(certificates[i])) == self._pin.as_str():
                return certificates[i].copy()
        raise TransportError(no_pinned_ca_readable())


struct _ProbeState(Movable):
    var lock: SpinMutex
    var ca: Optional[List[UInt8]]
    var failure: Optional[String]
    var reads: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.ca = None
        self.failure = None
        self.reads = 0


struct FakeProbe(CaProbe, Copyable, Movable):
    """A probe a test controls: it gives the CA set with `give`, or raises the text set with `fail`. Copies share state."""

    var _state: ArcPointer[_ProbeState]

    def __init__(out self):
        self._state = ArcPointer[_ProbeState](_ProbeState())

    @staticmethod
    def giving(ca_der: Span[UInt8, _]) -> FakeProbe:
        """A probe that gives the CA `ca_der`."""
        var probe = FakeProbe()
        probe.give(ca_der)
        return probe^

    def give(self, ca_der: Span[UInt8, _]):
        """From now on the probe gives `ca_der`."""
        self._state[].lock.lock()
        self._state[].ca = List[UInt8](ca_der)
        self._state[].failure = None
        self._state[].lock.unlock()

    def fail(self, why: String):
        """From now on the probe raises `why`."""
        self._state[].lock.lock()
        self._state[].failure = why.copy()
        self._state[].lock.unlock()

    def reads(self) -> Int:
        """How many times the probe was asked."""
        self._state[].lock.lock()
        var n = self._state[].reads
        self._state[].lock.unlock()
        return n

    def ca_der(mut self) raises TransportError -> List[UInt8]:
        self._state[].lock.lock()
        self._state[].reads += 1
        var failure = self._state[].failure.copy()
        var ca = self._state[].ca.copy()
        self._state[].lock.unlock()
        if failure:
            raise TransportError(failure.value())
        if not ca:
            raise TransportError("the fake probe was given no CA")
        return ca.take()
