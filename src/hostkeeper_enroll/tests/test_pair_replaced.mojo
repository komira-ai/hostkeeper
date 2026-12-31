# =============================================================================
# test_pair_replaced.mojo -- what `Renew` presents: the certificate and key on disk at the time of the call, and nothing for the
# calls of a host with no certificate yet.
# =============================================================================
#
# The renewal leg of the gate "a certificate pair replaced on disk is used" (the heartbeat leg is the link package's own file of
# that name). The stand-in of these tests is a TLS peek of `hostkeeper_testkit`: a server of the CA of the tests that asks for a
# client certificate (optional), completes the handshake, records the chain the client presented, and closes. The gRPC stand-in
# checks no client certificate, so only the handshake shows what a call presents. Because the peek closes after the
# handshake, every call here raises a transport error; what the tests assert is the recorded chains, and that each call failed.
# =============================================================================

from std.memory import ArcPointer
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_steps._sys import write_private
from hostkeeper_steps.fakes import scratch
from hostkeeper_testkit.fakes_tls import start_peek
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_enroll.grpc import GrpcEnroll
from hostkeeper_enroll.probe import FakeProbe
from hostkeeper_enroll.store_types import CurrentPaths
from hostkeeper_enroll.wire import Claims, EnrollRequest, HostId, Poll, RenewRequest, RequestId

comptime TIMEOUT_US = Int64(30_000_000)


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _dns() -> List[String]:
    var names = List[String]()
    names.append("localhost")
    return names^


def _put(paths: CurrentPaths, pair: HostPair) raises:
    """The pair as the store keeps it: the certificate as PEM, the key as PKCS#8 DER; whatever was there is replaced."""
    write_private(paths.cert, Span(pair.cert_pem.as_bytes()))
    write_private(paths.key, Span(pair.key_pkcs8_der))


def _paths(dir: String) -> CurrentPaths:
    return CurrentPaths(dir + "/cert.pem", dir + "/ca.pem", dir + "/key")


def _client(endpoint: String, pki: ArcPointer[TestPki], var current: CurrentPaths) raises -> GrpcEnroll[FakeProbe]:
    var probe = FakeProbe.giving(Span(pki[].ca_der()))
    var pin = Sha256Hex.parse(pki[].ca_sha256_hex()).value().copy()
    var client = GrpcEnroll[FakeProbe].new(endpoint, probe^, pin^, current^, TIMEOUT_US)
    _ = client.presented_ca_der()
    return client^


def _renew_failure(mut client: GrpcEnroll[FakeProbe]) -> String:
    var csr = List[UInt8]()
    csr.append(UInt8(3))
    try:
        _ = client.renew(RenewRequest(HostId.new("web-1").value().copy(), csr^))
    except e:
        return e.message
    return String()


# Proves Enroll and Poll present no client certificate (the host has none yet) and Renew presents the certificate of the host's
# current generation: the peek's three handshakes recorded chains of none, none, and the one certificate.
# Catches a client certificate sent with Enroll or Poll, or left out of Renew.
def test_enroll_and_poll_send_no_client_certificate_and_renew_sends_one() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var identity = pki[].server_identity(_dns())
    var dir = scratch(test_tmpdir(), "pair_enroll_poll_renew")
    var ca_path = pki[].write_ca(dir, "client-ca.pem")
    var paths = _paths(dir)
    var pair = pki[].host_pair("web-1")
    _put(paths, pair)
    var peek = start_peek(rt, identity.cert_pem, identity.key_pem, Optional[String](ca_path), 3)
    var client = _client(peek.endpoint(), pki, paths.copy())
    var csr = List[UInt8]()
    csr.append(UInt8(1))
    var enroll_failed = False
    try:
        _ = client.enroll(EnrollRequest(csr^, Claims(), String(), Optional[HostId](), None))
    except:
        enroll_failed = True
    var poll_failed = False
    try:
        _ = client.poll(Poll(RequestId.of_spki(String("a key").as_bytes()), List[UInt8](), List[UInt8]()))
    except:
        poll_failed = True
    var renew_said = _renew_failure(client)
    var seen = peek.finish()
    assert_true(enroll_failed)
    assert_true(poll_failed)
    assert_true(renew_said.byte_length() > 0)
    assert_equal(len(seen), 3)
    for i in range(3):
        assert_true(seen[i].handshook)
        assert_equal(seen[i].sni, "localhost")
    assert_equal(len(seen[0].chain), 0)
    assert_equal(len(seen[1].chain), 0)
    assert_equal(len(seen[2].chain), 1)
    assert_true(_same(seen[2].chain[0], pair.cert_der))
    rt.shutdown()


# Proves the pair is read when `Renew` is called, not when the client is made, and that a pair replaced on disk is the one the next
# call presents: a client made before the files exist says it cannot read the certificate and dials nothing; once the files hold
# pair A its renewal presents A; once they hold pair B the next presents B.
# Catches a client that reads the pair at construction, keeps the first it read, or caches a connection across calls.
def test_a_pair_replaced_on_disk_is_presented_by_the_next_renew() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var identity = pki[].server_identity(_dns())
    var dir = scratch(test_tmpdir(), "pair_replaced")
    var ca_path = pki[].write_ca(dir, "client-ca.pem")
    var paths = _paths(dir)
    var peek = start_peek(rt, identity.cert_pem, identity.key_pem, Optional[String](ca_path), 2)
    var client = _client(peek.endpoint(), pki, paths.copy())
    assert_equal(
        _renew_failure(client),
        "cannot read the host certificate " + paths.cert + ": No such file or directory (os error 2)",
    )
    var first = pki[].host_pair("web-1")
    _put(paths, first)
    assert_true(_renew_failure(client).byte_length() > 0)
    var second = pki[].host_pair("web-1")
    _put(paths, second)
    assert_true(_renew_failure(client).byte_length() > 0)
    var seen = peek.finish()
    assert_equal(len(seen), 2)
    assert_equal(len(seen[0].chain), 1)
    assert_equal(len(seen[1].chain), 1)
    assert_true(_same(seen[0].chain[0], first.cert_der))
    assert_true(_same(seen[1].chain[0], second.cert_der))
    assert_false(_same(first.cert_der, second.cert_der))
    rt.shutdown()


# Proves a pair whose key is not the key of its certificate is refused before anything is dialed: the error says the TLS setup
# failed, and the peek saw no connection.
# Catches a renewal that dials with a certificate whose key it cannot prove.
def test_a_pair_whose_key_does_not_match_is_refused_before_dialing() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var identity = pki[].server_identity(_dns())
    var dir = scratch(test_tmpdir(), "pair_mismatch")
    var ca_path = pki[].write_ca(dir, "client-ca.pem")
    var paths = _paths(dir)
    var one = pki[].host_pair("web-1")
    var other = pki[].host_pair("web-1")
    write_private(paths.cert, Span(one.cert_pem.as_bytes()))
    write_private(paths.key, Span(other.key_pkcs8_der))
    var peek = start_peek(rt, identity.cert_pem, identity.key_pem, Optional[String](ca_path), 1)
    var client = _client(peek.endpoint(), pki, paths^)
    var said = _renew_failure(client)
    assert_equal(
        said,
        "cannot set up TLS for localhost:"
        + String(peek.port)
        + ": the host key is not the key of the host certificate",
    )
    var seen = peek.cancel()
    assert_equal(len(seen), 0)
    rt.shutdown()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
