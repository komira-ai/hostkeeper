# =============================================================================
# test_handshake_probe.mojo -- the probe of production: the CA of the chain a coordinator presents in a handshake.
# =============================================================================
#
# crates/hostkeeper-enroll/src/grpc/probe_tests.rs against the stand-ins of `hostkeeper_testkit` on loopback, through the client
# of production (`handshake_client`): `presented_ca_der_is_the_last_certificate_of_the_chain`,
# `a_peer_that_does_not_speak_tls_fails_the_probe`, `a_coordinator_that_speaks_only_tls_1_2_is_read`, and the half of
# `the_probe_and_the_calls_go_past_a_chain_of_another_ca_or_another_name` that one address can hold (a chain of another CA is
# trusted by nothing, and a chain of the pinned CA for another name is refused; the other half, the next address, is the heartbeat's
# reach, which this client does not dial). `a_pinned_ca_that_is_no_usable_certificate_is_refused` is not ported: no stand-in of
# the testkit presents bytes that are no certificate. Then the bounds of the probe the Rust tests did not need: a closed port, a
# handshake that does not complete in its bound, a chain of no certificate, and an endpoint that is none.
# Every stand-in presents a certificate of `localhost`, which the client dials.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_testkit.coordinator_model import CoordinatorModel
from hostkeeper_testkit.fakes_tls import start_hang_up
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.loopback import bind_loopback, closed_port, lane
from hostkeeper_testkit.tls_pki import ServerIdentity, TestPki

from hostkeeper_enroll.grpc import GrpcEnroll, handshake_client
from hostkeeper_enroll.probe import HandshakeProbe, NO_CERTIFICATE, ca_of_chain
from hostkeeper_enroll.store_types import CurrentPaths
from hostkeeper_enroll.wire import Claims, EnrollRequest, HostId

comptime TIMEOUT_US = Int64(30_000_000)
comptime NOT_READ = "the coordinator's CA has not been read: presented_ca_der comes first"

comptime _Client = GrpcEnroll[HandshakeProbe]


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _localhost() -> List[String]:
    var names = List[String]()
    names.append("localhost")
    return names^


def _pin(pki: ArcPointer[TestPki]) -> Sha256Hex:
    return Sha256Hex.parse(pki[].ca_sha256_hex()).value().copy()


def _nowhere() -> CurrentPaths:
    """Files that are never read."""
    return CurrentPaths("cert.pem", "ca.pem", "key")


def _client(port: Int, pin: Sha256Hex, timeout_us: Int64 = TIMEOUT_US) raises -> _Client:
    """The production client of the coordinator `localhost:<port>`, pinning `pin`."""
    return handshake_client("localhost:" + String(port), pin.copy(), _nowhere(), timeout_us)


def _probe_error(mut client: _Client) -> String:
    """The text of the failure of a probe, or nothing when it did not fail."""
    try:
        _ = client.presented_ca_der()
    except e:
        return e.message
    return String()


def _enroll_error(mut client: _Client) -> String:
    var csr = List[UInt8]()
    csr.append(UInt8(7))
    try:
        _ = client.enroll(EnrollRequest(csr^, Claims(), String(), Optional[HostId](), None))
    except e:
        return e.message
    return String()


def _read_from(
    identity: ServerIdentity, pki: ArcPointer[TestPki], tls_policy: String = "default_tls13"
) raises -> Tuple[List[UInt8], Bool, Int, Int]:
    """What the production client pinning `pki`'s CA reads from a stand-in presenting `identity` with `tls_policy`: the CA the probe
    returned, whether it is trusted, and the calls the stand-in recorded and answered."""
    var rt = lane()
    var model = CoordinatorModel(pki.copy())
    var coordinator = serve_grpc(rt, identity, model.copy(), tls_policy=tls_policy)
    var client = _client(coordinator.port, _pin(pki))
    var ca = client.presented_ca_der()
    var trusted = Bool(client.trusted)
    var calls = len(model.calls())
    var finished = coordinator.finish()
    rt.shutdown()
    return (ca^, trusted, calls, finished.requests_handled)


# Proves the probe returns the last certificate of the chain the coordinator presents, and sends nothing: a coordinator that presents
# its certificate and then the CA gives the CA, which is trusted; one that presents its certificate alone gives that certificate,
# whose hash is not the CA's, which is not trusted. The stand-in records no call either time.
# Catches a probe that returns the first certificate of the chain, trusts a certificate that is not the pinned CA, or sends a
# request.
def test_presented_ca_der_is_the_last_certificate_of_the_chain() raises:
    var pki = ArcPointer[TestPki](TestPki())
    var chained = _read_from(pki[].server_chain_identity(_localhost()), pki)
    assert_true(_same(chained[0], pki[].ca_der()))
    assert_true(chained[1])
    assert_equal(chained[2], 0)
    assert_equal(chained[3], 0)
    var leaf = pki[].server_identity(_localhost())
    var alone = _read_from(leaf, pki)
    assert_true(_same(alone[0], leaf.cert_der))
    assert_false(alone[1])
    assert_equal(alone[2], 0)
    assert_equal(alone[3], 0)


# Proves a probe whose chain ends in a CA other than the pinned one leaves the calls after it sending nothing: that CA is returned
# for the enroller to refuse and trusted by nothing, so an `Enroll` says the CA was not read.
# Catches a client that trusts the CA a chain of another hash ends in.
def test_a_chain_of_another_ca_is_returned_and_trusted_by_nothing() raises:
    var rt = lane()
    var presented = ArcPointer[TestPki](TestPki())
    var pinned = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel(presented.copy())
    var coordinator = serve_grpc(rt, presented[].server_chain_identity(_localhost()), model.copy())
    var client = _client(coordinator.port, _pin(pinned))
    assert_true(_same(client.presented_ca_der(), presented[].ca_der()))
    assert_false(Bool(client.trusted))
    assert_equal(_enroll_error(client), NOT_READ)
    assert_equal(len(model.calls()), 0)
    var finished = coordinator.finish()
    assert_equal(finished.requests_handled, 0)
    rt.shutdown()


# Proves a peer that takes the connection and closes it without a TLS handshake fails the probe, naming the coordinator and saying
# the handshake failed, and nothing is trusted.
# Catches a probe that reports such a peer as a coordinator, or a failure that does not say which coordinator.
def test_a_peer_that_does_not_speak_tls_fails_the_probe() raises:
    var rt = lane()
    var peer = start_hang_up(rt, 1)
    var client = _client(peer.port, Sha256Hex.parse(TestPki().ca_sha256_hex()).value().copy())
    var said = _probe_error(client)
    var taken = peer.finish()
    rt.shutdown()
    assert_true(said.startswith("cannot read the CA of localhost:" + String(peer.port) + ": the TLS handshake failed: "), said)
    assert_false(Bool(client.trusted))
    assert_equal(taken, 1)


# Proves a coordinator that speaks only TLS 1.2 is read: the chain it presents gives its CA, which is trusted.
# Catches a probe that offers TLS 1.3 alone.
def test_a_coordinator_that_speaks_only_tls_1_2_is_read() raises:
    var pki = ArcPointer[TestPki](TestPki())
    var read = _read_from(pki[].server_chain_identity(_localhost()), pki, "default")
    assert_true(_same(read[0], pki[].ca_der()))
    assert_true(read[1])
    assert_equal(read[2], 0)


# Proves a chain of the pinned CA whose certificate is for another name than the coordinator's is refused by the probe: the probe
# fails naming the coordinator, nothing is trusted, the call after it sends nothing, and the stand-in records no call.
# Catches a probe that takes the pinned CA without checking that the coordinator's certificate chains to it for the coordinator's
# name, as the Rust verifier does.
def test_a_chain_of_the_pinned_ca_for_another_name_is_refused() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var elsewhere = List[String]()
    elsewhere.append("elsewhere.example")
    var model = CoordinatorModel(pki.copy())
    var coordinator = serve_grpc(rt, pki[].server_chain_identity(elsewhere), model.copy())
    var client = _client(coordinator.port, _pin(pki))
    var said = _probe_error(client)
    assert_true(said.startswith("cannot read the CA of localhost:" + String(coordinator.port) + ": "), said)
    assert_true("handshake failed" in said, said)
    assert_false(Bool(client.trusted))
    assert_equal(_enroll_error(client), NOT_READ)
    assert_equal(len(model.calls()), 0)
    var finished = coordinator.finish()
    assert_equal(finished.requests_handled, 0)
    rt.shutdown()


# Proves a coordinator whose port refuses the connection fails the probe naming it, and nothing is trusted.
# Catches a failed connect reported as a CA, or as an error that does not name the coordinator.
def test_a_closed_port_fails_the_probe() raises:
    var port = closed_port()
    var client = _client(port, Sha256Hex.parse(TestPki().ca_sha256_hex()).value().copy())
    var said = _probe_error(client)
    assert_true(said.startswith("cannot read the CA of localhost:" + String(port) + ": "), said)
    assert_false("handshake" in said, said)
    assert_false(Bool(client.trusted))


# Proves a handshake that has not completed when its bound is spent fails the probe with the bound in its text: a listener that
# never accepts takes the connection in the kernel and never answers the hello, and a bound of 0 is spent at the first wait.
# Catches a probe that waits past its bound for a peer that never answers.
def test_a_handshake_that_does_not_complete_in_its_bound_fails_the_probe() raises:
    var silent = bind_loopback()
    var client = _client(silent.port, Sha256Hex.parse(TestPki().ca_sha256_hex()).value().copy(), Int64(0))
    assert_equal(
        _probe_error(client),
        "cannot read the CA of localhost:" + String(silent.port) + ": the TLS handshake did not complete in 0 microseconds",
    )
    assert_false(Bool(client.trusted))
    _ = silent^


# Proves the CA of a chain is its last certificate, a chain of one certificate ends in that certificate, and a chain of none gives
# no CA, with the Rust client's text.
# Catches a probe that takes the first certificate, or fails a chain of one, or returns nothing for an empty chain.
def test_the_ca_of_a_chain_is_its_last_certificate() raises:
    var leaf = List[UInt8]()
    leaf.append(UInt8(1))
    var ca = List[UInt8]()
    ca.append(UInt8(2))
    var both = List[List[UInt8]]()
    both.append(leaf.copy())
    both.append(ca.copy())
    assert_true(_same(ca_of_chain(both), ca))
    var one = List[List[UInt8]]()
    one.append(leaf.copy())
    assert_true(_same(ca_of_chain(one), leaf))
    var said = String()
    try:
        _ = ca_of_chain(List[List[UInt8]]())
    except e:
        said = e.message
    assert_equal(said, "the coordinator presented no certificate")
    assert_equal(said, String(NO_CERTIFICATE))


# Proves the production client refuses an endpoint that is no host and port, as `GrpcEnroll`'s `new` does, before anything is dialed.
# Catches a production client that takes an endpoint the generic one refuses.
def test_the_production_client_refuses_an_endpoint_that_is_none() raises:
    var said = String()
    try:
        _ = handshake_client("bad name:1", Sha256Hex.parse(TestPki().ca_sha256_hex()).value().copy(), _nowhere(), TIMEOUT_US)
    except e:
        said = String(e)
    assert_equal(
        said,
        'the coordinator endpoint "bad name:1" is not host:port, or an https:// URL of a host with an optional port, with a DNS name'
        " or an IP address as the host",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
