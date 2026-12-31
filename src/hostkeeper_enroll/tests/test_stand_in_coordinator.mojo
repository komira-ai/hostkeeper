# =============================================================================
# test_stand_in_coordinator.mojo -- a host against a stand-in coordinator on loopback: enroll, heartbeat, renew.
# =============================================================================
#
# The gate test of step H18 that needs both packages. The stand-in of `hostkeeper_testkit` is two servers of one
# CA: the gRPC coordinator (`Enroll`, `Poll`, `Renew`, over TLS and HTTP/2) and the JSON heartbeat coordinator (mutual TLS, a
# client certificate optional, the chain it presented recorded). Both present a certificate of `localhost` and listen on 127.0.0.1
# at a port the kernel picks. Nothing waits on a clock: the enroller's wall clock is a manual one the test sets, the link's clock is a
# fake that never moves, and the stand-in's CA clock is the real time of the run, which is the time s2n checks certificates by.
#
#   * The enroller, over `GrpcEnroll`, posts, polls for a nonce and polls signed; the operator's approval is a call on the model;
#     the next step enrolls the host, whose certificate and key the store keeps.
#   * The link beats over JSON with the pair the store holds: the stand-in sees the certificate the enroller stored.
#   * The wall clock reaches the middle of the certificate's life, the enroller renews through `Renew`, and the next beat
#     presents the new certificate (the store's `current` link now names generation 2, which the certificate source reads again).
#   * The enroller of the real ports posts to a coordinator of the pinned CA and to none other, and signs its polls.
#   * With the production client (`handshake_client`, whose probe reads the CA from the chain the stand-in presents), a host whose
#     pki directory is empty enrolls; a coordinator whose chain ends in another CA, or that presents its own certificate alone, is
#     refused before anything is sent to it.
# =============================================================================

from std.memory import ArcPointer
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir
from sync import SpinMutex

from hostkeeper_config.daemon import DaemonConfig, Sha256Hex
from hostkeeper_config.ip import IpAddr
from hostkeeper_config.names import Version
from hostkeeper_link.beat import ANNOUNCED, Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeClock as LinkClock, FakeLookup, RecordingLog
from hostkeeper_link.mtls import JsonMtlsLink
from hostkeeper_link.pki import PkiCertSource
from hostkeeper_link.ports import CertState
from hostkeeper_link.reach import Reach
from hostkeeper_steps.fakes import FakeClock as StepFakeClock, scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel
from hostkeeper_testkit.coordinator_model import RPC_ENROLL, RPC_POLL, RPC_RENEW
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.json_stand_in import JsonReply, serve_json
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_pki import TestPki

from hostkeeper_enroll._certs import pem_certificates
from hostkeeper_enroll.claims import ClaimsError, ClaimsSource
from hostkeeper_enroll.enroller import Enroller
from hostkeeper_enroll.enroller_types import Outcome, Ports, Settings
from hostkeeper_enroll.grpc import GrpcEnroll, handshake_client
from hostkeeper_enroll.key import HostKey, OsEntropy
from hostkeeper_enroll.managed import NoManaged
from hostkeeper_enroll.probe import FakeProbe, HandshakeProbe
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.validity import Site, WallClock
from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.wire import Claims, poll_message

comptime TIMEOUT_US = Int64(30_000_000)
comptime NOW_FOR_BEATS = UInt64(1_900_000_000)


struct _WallCell(Movable):
    var lock: SpinMutex
    var secs: UInt64

    def __init__(out self, secs: UInt64):
        self.lock = SpinMutex()
        self.secs = secs


struct ManualWall(WallClock, Copyable, Movable):
    """A wall clock that moves only when the test sets it; its copies read one time."""

    var _cell: ArcPointer[_WallCell]

    def __init__(out self, secs: UInt64):
        self._cell = ArcPointer[_WallCell](_WallCell(secs))

    def set(self, secs: UInt64):
        self._cell[].lock.lock()
        self._cell[].secs = secs
        self._cell[].lock.unlock()

    def now_unix_secs(self, site: Site) -> UInt64:
        self._cell[].lock.lock()
        var secs = self._cell[].secs
        self._cell[].lock.unlock()
        return secs


struct FixedClaims(ClaimsSource, Movable):
    """The claims of the tests' host: a machine id."""

    def __init__(out self):
        pass

    def claims(self) raises ClaimsError -> Claims:
        var claims = Claims()
        claims.machine_id = String("machine-1")
        return claims^


comptime _Coordinator = GrpcEnroll[FakeProbe]
comptime _Ports = Ports[_Coordinator, PkiDir, FixedClaims, OsEntropy, ManualWall, StepFakeClock, NoManaged]
comptime _Enroller = Enroller[_Coordinator, PkiDir, FixedClaims, OsEntropy, ManualWall, StepFakeClock, NoManaged]
comptime _Production = GrpcEnroll[HandshakeProbe]
comptime _ProductionPorts = Ports[_Production, PkiDir, FixedClaims, OsEntropy, ManualWall, StepFakeClock, NoManaged]
comptime _ProductionEnroller = Enroller[_Production, PkiDir, FixedClaims, OsEntropy, ManualWall, StepFakeClock, NoManaged]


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


def _pin(pki: ArcPointer[TestPki]) -> Sha256Hex:
    return Sha256Hex.parse(pki[].ca_sha256_hex()).value().copy()


def _open_enroller(
    pki_root: String,
    endpoint: String,
    pin: Sha256Hex,
    presented_ca: Span[UInt8, _],
    wall: ManualWall,
) raises -> _Enroller:
    """An enroller over a pki directory at `pki_root` and a `GrpcEnroll` of the coordinator at `endpoint`, whose probe gives
    `presented_ca`; it pins `pin`."""
    var store = PkiDir.new(pki_root)
    var probe = FakeProbe.giving(presented_ca)
    var client = _Coordinator.new(endpoint, probe^, pin.copy(), store.current_paths(), TIMEOUT_US)
    var ports = _Ports(client^, store^, FixedClaims(), OsEntropy(), wall.copy(), StepFakeClock(), Optional[NoManaged]())
    return _Enroller.open(Settings(pin.copy(), String("image-1")), ports^)


def _open_production_enroller(pki_root: String, endpoint: String, pin: Sha256Hex, wall: ManualWall) raises -> _ProductionEnroller:
    """An enroller over a pki directory at `pki_root` and the production client of the coordinator at `endpoint`, whose probe
    reads the CA from the coordinator's handshake; it pins `pin`."""
    var store = PkiDir.new(pki_root)
    var client = handshake_client(endpoint, pin.copy(), store.current_paths(), TIMEOUT_US)
    var ports = _ProductionPorts(
        client^, store^, FixedClaims(), OsEntropy(), wall.copy(), StepFakeClock(), Optional[NoManaged]()
    )
    return _ProductionEnroller.open(Settings(pin.copy(), String("image-1")), ports^)


def _refusal_of(mut enroller: _ProductionEnroller) -> String:
    """The text of the error of one step of `enroller`, or nothing when the step did not fail."""
    try:
        _ = enroller.run_once()
    except e:
        return String(e)
    return String()


def _config(port: Int, pin: String) raises -> DaemonConfig:
    """The daemon config of a host whose coordinator is `localhost` at `port` and whose CA has the SHA-256 `pin`."""
    var text = String('coordinator = "https://localhost:') + String(port) + '"\n'
    text += 'ca_sha256 = "' + pin + '"\n'
    text += 'release_channel = "https://releases.example"\n\n'
    text += '[trusted_signers]\norganisation = "komira-ai"\nworkflow = ".github/workflows/release.yml"\n'
    text += 'refs = ["refs/tags/*"]\nhosted_runner = true\n\n'
    text += "[bounds]\nmax_package_bytes = 536870912\nmax_unpacked_bytes = 2147483648\nmax_entries = 20000\n"
    text += "fetch_timeout_secs = 2100\nattestation_timeout_secs = 60\nforce_start_secs = 60\n"
    return DaemonConfig.parse(text)


def _beat() raises -> Heartbeat:
    """An empty heartbeat of a daemon at 0.9.0."""
    return Heartbeat(
        Platform.LINUX_X86_64, Version.parse("0.9.0"), ANNOUNCED(), List[ServiceFacts](), UInt64(0)
    )


def _outcome_kind(outcome: Outcome) -> Int:
    return outcome.kind


# Proves a host enrolls with an approval, beats over JSON mutual TLS with the pair the store holds, renews at half life of the
# certificate on the manual clock, and presents the new certificate at the next beat: the stand-in's JSON server records the chain
# of each beat, and the first is the certificate of generation 1 the enroller stored, the second that of generation 2.
# Catches an enroller that stores a pair the link cannot use, a link that keeps the pair it first read, a renewal that does not
# happen at half life, and a store whose `current` link is not followed by the next beat.
def test_a_host_enrolls_beats_over_json_and_renews_against_the_stand_in_coordinator() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var identity = pki[].server_identity(_dns())
    var model = CoordinatorModel(pki.copy())
    var coordinator = serve_grpc(rt, identity, model.copy())
    var dir = scratch(test_tmpdir(), "stand_in_gate")
    var ca_path = pki[].write_ca(dir, "client-ca.pem")
    var replies = List[JsonReply]()
    replies.append(JsonReply.http(200, '{"reply":"nothing","features":[]}'))
    replies.append(JsonReply.http(200, '{"reply":"nothing","features":[]}'))
    var heartbeats = serve_json(rt, identity, Optional[String](ca_path), replies^)

    # The enroller: pending until the operator approves, then enrolled.
    var wall = ManualWall(pki[].clock.now_unix())
    var root = dir + "/pki"
    var enroller = _open_enroller(root, coordinator.endpoint(), _pin(pki), Span(pki[].ca_der()), wall)
    assert_equal(_outcome_kind(enroller.run_once()), Outcome.PENDING)
    model.approve("web-1")
    var enrolled = enroller.run_once()
    assert_equal(_outcome_kind(enrolled), Outcome.ENROLLED)
    var first = enrolled.identity.value().copy()
    assert_equal(first.generation, UInt64(1))
    assert_equal(first.host_id.as_str(), "web-1")

    # The link beats with the stored pair.
    var link_log = RecordingLog()
    var addresses = List[IpAddr]()
    addresses.append(IpAddr.parse("127.0.0.1").value().copy())
    var config = _config(heartbeats.port, pki[].ca_sha256_hex())
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering_list(addresses), link_log.copy())
    var link = JsonMtlsLink[FakeLookup, RecordingLog, LinkClock](
        config, root, reach^, LinkClock(NOW_FOR_BEATS, UInt64(1000)), link_log.copy()
    )
    var certs = PkiCertSource[RecordingLog](root, link_log.copy())
    var state = certs.current()
    assert_equal(state.kind, CertState.ENROLLED)
    _ = link.heartbeat(state.identity.value().copy(), _beat())

    # Half way through the certificate's life, the enroller renews.
    wall.set(first.not_before + (first.not_after - first.not_before) // 2)
    var renewed = enroller.run_once()
    assert_equal(_outcome_kind(renewed), Outcome.RENEWED)
    var second = renewed.identity.value().copy()
    assert_equal(second.generation, UInt64(2))
    assert_equal(second.host_id.as_str(), "web-1")

    # The next beat presents the new certificate.
    state = certs.current()
    assert_equal(state.kind, CertState.ENROLLED)
    _ = link.heartbeat(state.identity.value().copy(), _beat())

    var seen = heartbeats.finish()
    assert_equal(len(seen), 2)
    assert_true(seen[0].handshook)
    assert_true(seen[1].handshook)
    var cert_one = pem_certificates(Path(first.cert).read_text())[0].copy()
    var cert_two = pem_certificates(Path(second.cert).read_text())[0].copy()
    assert_false(_same(cert_one, cert_two))
    assert_true(_same(seen[0].peer_leaf(), cert_one))
    assert_true(_same(seen[1].peer_leaf(), cert_two))

    var rpcs = List[Int]()
    var calls = model.calls()
    for i in range(len(calls)):
        rpcs.append(calls[i].rpc)
    assert_equal(rpcs[0], RPC_ENROLL)
    assert_equal(rpcs[len(rpcs) - 1], RPC_RENEW)
    var renews = 0
    for i in range(len(rpcs)):
        if rpcs[i] == RPC_RENEW:
            renews += 1
    assert_equal(renews, 1)
    _ = coordinator.finish()
    rt.shutdown()


# Proves an enroller over `GrpcEnroll` posts nothing to a coordinator whose CA is not the pinned one: the error names the hash of
# the CA presented and says nothing was sent, the stand-in's record holds no call, and no key was made.
# Catches an enroller that sends a request to a coordinator whose chain ends in another CA than the pinned one, or makes the host's key first.
def test_grpc_enroll_posts_nothing_to_a_coordinator_whose_ca_hash_differs() raises:
    var rt = lane()
    var presented = ArcPointer[TestPki](TestPki())
    var pinned = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel(presented.copy())
    var coordinator = serve_grpc(rt, presented[].server_identity(_dns()), model.copy())
    var dir = scratch(test_tmpdir(), "stand_in_untrusted")
    var enroller = _open_enroller(
        dir + "/pki", coordinator.endpoint(), _pin(pinned), Span(presented[].ca_der()), ManualWall(pinned[].clock.now_unix())
    )
    var said = String()
    try:
        _ = enroller.run_once()
    except e:
        said = String(e)
    assert_equal(
        said,
        "the coordinator presents a CA whose SHA-256 is "
        + sha256_hex(Span(presented[].ca_der()))
        + ", not the pinned ca_sha256; nothing was sent",
    )
    assert_equal(len(model.calls()), 0)
    var store = PkiDir.new(dir + "/pki")
    assert_false(Bool(store.pending_key()))
    var finished = coordinator.finish()
    assert_equal(finished.requests_handled, 0)
    rt.shutdown()


# Proves the enroller over `GrpcEnroll` posts and polls a coordinator of the pinned CA once the CA is read: the stand-in receives the
# request with the enroller's image, claims and the CSR of the host's key, an unsigned poll, then a poll carrying the nonce it gave and
# a signature by the request key over the documented message.
# Catches an enroller that does not post, poll for a nonce and poll signed, or signs another message than the contract's.
def test_the_real_enroller_posts_and_polls_a_coordinator_of_the_pinned_ca() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel(pki.copy())
    var coordinator = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var dir = scratch(test_tmpdir(), "stand_in_pinned")
    var enroller = _open_enroller(
        dir + "/pki", coordinator.endpoint(), _pin(pki), Span(pki[].ca_der()), ManualWall(pki[].clock.now_unix())
    )
    assert_equal(_outcome_kind(enroller.run_once()), Outcome.PENDING)
    # The posted request is a function of the key, and so is the signature (RFC 6979): both are rebuilt from the key the enroller kept.
    var kept = PkiDir.new(dir + "/pki").pending_key().value().copy().copy()
    var key = HostKey.from_pkcs8(Span(kept))
    var id = key.request_id()
    var calls = model.calls()
    assert_equal(len(calls), 3)
    assert_equal(calls[0].rpc, RPC_ENROLL)
    assert_equal(calls[1].rpc, RPC_POLL)
    assert_equal(calls[2].rpc, RPC_POLL)
    var request = calls[0].enroll.value().copy()
    assert_true(_same(request.csr_der, key.csr_der()))
    assert_equal(request.image, "image-1")
    assert_equal(request.claims.value().machine_id, "machine-1")
    assert_equal(request.renewal_of, "")
    var unsigned = calls[1].poll.value().copy()
    assert_equal(unsigned.request_id, id.as_str())
    assert_equal(len(unsigned.nonce), 0)
    assert_equal(len(unsigned.signature), 0)
    var signed = calls[2].poll.value().copy()
    assert_equal(signed.request_id, id.as_str())
    assert_true(len(signed.nonce) >= 16)
    assert_true(_same(signed.signature, key.sign(Span(poll_message(id, Span(signed.nonce))))))
    _ = coordinator.finish()
    rt.shutdown()


# Proves a host whose pki directory is empty enrolls with the production client: its probe reads the pinned CA from the chain the
# stand-in presents in a handshake, the enroller posts and polls, and once the operator approves the next step enrolls the host and
# the store keeps its certificate, issued by that CA, and the CA.
# Catches a client that reads the CA from anything but the coordinator's handshake (a store that is empty holds none), or a probe
# that takes another certificate of the chain than the CA it ends in.
def test_a_host_with_an_empty_pki_directory_enrolls_through_the_handshake() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel(pki.copy())
    var coordinator = serve_grpc(rt, pki[].server_chain_identity(_dns()), model.copy())
    var root = scratch(test_tmpdir(), "stand_in_empty_pki")
    var enroller = _open_production_enroller(root, coordinator.endpoint(), _pin(pki), ManualWall(pki[].clock.now_unix()))
    assert_equal(_outcome_kind(enroller.run_once()), Outcome.PENDING)
    model.approve("web-1")
    var enrolled = enroller.run_once()
    assert_equal(_outcome_kind(enrolled), Outcome.ENROLLED)
    var identity = enrolled.identity.value().copy()
    assert_equal(identity.generation, UInt64(1))
    assert_equal(identity.host_id.as_str(), "web-1")
    var cert = pem_certificates(Path(identity.cert).read_text())[0].copy()
    assert_true(Bool(pki[].ca.bundle().host_certificate(Span(cert))))
    var stored_ca = pem_certificates(Path(identity.ca).read_text())
    assert_equal(len(stored_ca), 1)
    assert_true(_same(stored_ca[0], pki[].ca_der()))
    var calls = model.calls()
    assert_equal(calls[0].rpc, RPC_ENROLL)
    assert_equal(calls[len(calls) - 1].rpc, RPC_POLL)
    _ = coordinator.finish()
    rt.shutdown()


# Proves the production client sends nothing to a coordinator whose chain ends in a CA of another hash than the pin: the enroller
# refuses with the text that names the hash of the CA the chain ends in, the stand-in records no call and answered none, and no key
# was made.
# Catches a probe that trusts a chain whose CA is not the pinned one, reports the hash of another certificate than the CA it ends
# in, or lets a request through before the CA was checked.
def test_a_coordinator_whose_chain_ends_in_another_ca_is_sent_nothing() raises:
    var rt = lane()
    var presented = ArcPointer[TestPki](TestPki())
    var pinned = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel(presented.copy())
    var coordinator = serve_grpc(rt, presented[].server_chain_identity(_dns()), model.copy())
    var root = scratch(test_tmpdir(), "stand_in_other_ca")
    var enroller = _open_production_enroller(root, coordinator.endpoint(), _pin(pinned), ManualWall(pinned[].clock.now_unix()))
    assert_equal(
        _refusal_of(enroller),
        "the coordinator presents a CA whose SHA-256 is "
        + sha256_hex(Span(presented[].ca_der()))
        + ", not the pinned ca_sha256; nothing was sent",
    )
    assert_equal(len(model.calls()), 0)
    assert_false(Bool(PkiDir.new(root).pending_key()))
    var finished = coordinator.finish()
    assert_equal(finished.requests_handled, 0)
    rt.shutdown()


# Proves the production client sends nothing to a coordinator that presents its own certificate and no CA: the chain's last
# certificate is that leaf, whose hash is not the pin, so the enroller refuses naming the leaf's hash, the stand-in records no call
# and answered none, and no key was made.
# Catches a probe that looks past the chain for the CA (to the store, or to the pin) when the coordinator presents none.
def test_a_coordinator_that_presents_only_its_leaf_is_sent_nothing() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var identity = pki[].server_identity(_dns())
    var model = CoordinatorModel(pki.copy())
    var coordinator = serve_grpc(rt, identity, model.copy())
    var root = scratch(test_tmpdir(), "stand_in_leaf_only")
    var enroller = _open_production_enroller(root, coordinator.endpoint(), _pin(pki), ManualWall(pki[].clock.now_unix()))
    assert_equal(
        _refusal_of(enroller),
        "the coordinator presents a CA whose SHA-256 is "
        + sha256_hex(Span(identity.cert_der))
        + ", not the pinned ca_sha256; nothing was sent",
    )
    assert_equal(len(model.calls()), 0)
    assert_false(Bool(PkiDir.new(root).pending_key()))
    var finished = coordinator.finish()
    assert_equal(finished.requests_handled, 0)
    rt.shutdown()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
