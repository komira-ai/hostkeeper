# =============================================================================
# test_grpc_link.mojo -- the gRPC link, against the testkit's gRPC stand-in on loopback.
# =============================================================================
#
# The port of the call tests of crates/hostkeeper-link/tests/heartbeat/grpc.rs (the routes through the reach are
# test_grpc_link_routes). The stand-in is komira's HTTP server with a scripted `CoordinatorModel`; it checks no client
# certificate, so what the client presents is shown on the JSON route in test_pair_replaced, and these tests prove
# what the link does with the reply, the trust and the failures. Not ported: `the_grpc_link_returns_the_same_reply_as_the_json_link`
# and `a_verdict_is_acknowledged_in_the_same_way_on_the_json_and_the_grpc_link` (each needs the same state scripted on both
# stand-ins at once, which the testkit's gRPC model has no shape for), `the_grpc_link_refuses_a_heartbeat_one_byte_over_the_bound_and_dials_for_one_at_it`
# (it needs the facts builders of the loop's tests, which are not part of this package's fakes), and
# `the_grpc_link_uses_the_replaced_certificate_at_the_next_call` (request-side only: the replaced pair is test_pair_replaced's).
# Ported with a stand-in that answers: `the_grpc_link_refuses_a_service_name_the_wire_cannot_carry`. Mojo only: the lookup failure test.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, write_private
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel, empty_heartbeat_response
from hostkeeper_testkit.coordinator_model import RPC_HEARTBEAT, Refusal, Scripted
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.loopback import closed_port, lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import error_of, FakeLookup, RecordingLog
from hostkeeper_link.grpc import GrpcMtlsLink
from hostkeeper_link.names import Reason
from hostkeeper_link.ports import ClientIdentity, LinkError, TrustFault
from hostkeeper_link.reach import Reach
from hostkeeper_link.trust import EndpointError
from hostkeeper_link.words import Feature, Health
from hostkeeper_config import ServiceName
from hostkeeper_steps._sys import IoError
from hostkeeper_proto.agent import HeartbeatResponse

comptime Link = GrpcMtlsLink[FakeLookup, RecordingLog, FakeClock]


def _config(endpoint: String, pin: String) raises -> DaemonConfig:
    return DaemonConfig.parse(
        "coordinator = \"" + endpoint + "\"\nca_sha256 = \"" + pin + "\"\n"
        "release_channel = \"https://releases.example.com\"\n\n[trusted_signers]\norganisation = \"komira-ai\"\n"
        "workflow = \".github/workflows/release.yml\"\nrefs = [\"refs/tags/*\"]\nhosted_runner = true\n"
    )


def _beat() raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), List[ServiceFacts](), UInt64(0))


def _identity(pair: HostPair) -> ClientIdentity:
    return ClientIdentity(List[UInt8](pair.cert_pem.as_bytes()), List[UInt8](pair.key_pem.as_bytes()))


def _pki_dir(dir: String, ca_pem: String) raises -> String:
    var root = join(dir, "pki")
    mkdir_p(join(root, "gen-1"))
    write_private(join(join(root, "gen-1"), "ca.pem"), Span(ca_pem.as_bytes()))
    symlink("gen-1", join(root, "current"))
    return root^


def _localhost() -> List[String]:
    var names = List[String]()
    names.append("localhost")
    return names^


def _loopback() -> IpAddr:
    return IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(1))


def _link(config: DaemonConfig, root: String) raises -> Link:
    var log = RecordingLog()
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), log.copy())
    return Link(config, root, reach^, FakeClock(), log^)


def _failure(mut link: Link, identity: ClientIdentity) raises -> Optional[LinkError]:
    return error_of(link, identity, _beat())


# Proves the link calls the Heartbeat method of the coordinator once and returns the reply mapped from the response: the features
# of the response are the reply's. Catches a call to another method, a response dropped, or a feature lost.
def test_the_grpc_link_returns_the_coordinators_reply() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_reply")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var model = CoordinatorModel(pki)
    var response = empty_heartbeat_response()
    response.features.append("grpc-v1")
    model.script_heartbeat(Scripted[HeartbeatResponse].answer(response^))
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), model^)
    var link = _link(_config(serving.endpoint(), pki[].ca_sha256_hex()), _pki_dir(dir, pki[].ca_pem()))
    var reply = link.heartbeat(_identity(pair), _beat())
    assert_equal(len(reply.features), 1)
    assert_true(reply.features[0] == Feature.GRPC_V1)
    var calls = serving.model.calls()
    assert_equal(len(calls), 1)
    assert_equal(calls[0].rpc, RPC_HEARTBEAT)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


# Proves a server whose certificate does not chain to the pinned CA is refused, the coordinator model sees no call and the reach
# remembers no address (the handshake did not complete). Catches a heartbeat sent to a server that is not the coordinator, or an
# address remembered for a failed handshake.
def test_the_grpc_link_refuses_a_server_that_does_not_chain_to_the_pinned_ca() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_untrusted")
    var pki = ArcPointer[TestPki](TestPki())
    var other = TestPki()
    var pair = pki[].host_pair("web-1")
    var serving = serve_grpc(rt, other.server_identity(_localhost()), CoordinatorModel(pki))
    var config = _config(serving.endpoint(), pki[].ca_sha256_hex())
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), RecordingLog())
    var link = Link(config, _pki_dir(dir, pki[].ca_pem()), reach.copy(), FakeClock(), RecordingLog())
    var failure = _failure(link, _identity(pair))
    assert_true(Bool(failure))
    assert_equal(failure.value(), LinkError.untrusted(TrustFault.SERVER_CERTIFICATE))
    assert_false(Bool(reach.remembered()))
    assert_equal(len(serving.model.calls()), 0)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


# Proves nothing is dialed without a pinned CA or with a client identity TLS cannot use: the errors are the trust faults, and the
# stand-in sees no call. Catches a dial made before the trust was settled.
def test_the_grpc_link_dials_nothing_without_a_pinned_ca_and_a_client_identity() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_no_trust")
    var pki = ArcPointer[TestPki](TestPki())
    var other = TestPki()
    var pair = pki[].host_pair("web-1")
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var endpoint = serving.endpoint()
    var unpinned = _link(_config(endpoint, pki[].ca_sha256_hex()), _pki_dir(scratch(dir, "a"), other.ca_pem()))
    var no_ca = _failure(unpinned, _identity(pair))
    assert_equal(no_ca.value(), LinkError.untrusted(TrustFault.NO_PINNED_CA))
    var pinned = _link(_config(endpoint, pki[].ca_sha256_hex()), _pki_dir(scratch(dir, "b"), pki[].ca_pem()))
    var not_pem = _failure(pinned, ClientIdentity(List[UInt8]("nope".as_bytes()), List[UInt8]("nope".as_bytes())))
    assert_equal(not_pem.value(), LinkError.untrusted(TrustFault.CLIENT_IDENTITY))
    assert_equal(len(serving.model.calls()), 0)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


# Proves a connection that fails is a transport error of its kind: nothing listening is a refused connection. Catches a failed
# dial read as a status.
def test_the_grpc_link_reports_a_connection_that_fails_as_a_transport_error() raises:
    var dir = scratch(test_tmpdir(), "grpc_refused")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var link = _link(_config("https://localhost:" + String(closed_port()), pki.ca_sha256_hex()), _pki_dir(dir, pki.ca_pem()))
    var failure = _failure(link, _identity(pair))
    assert_equal(failure.value(), LinkError.transport(ErrorKind.CONNECTION_REFUSED))
    remove_tree(dir)


# Proves the coordinator's refusal token, a status whose message is one token, is the link's refusal. Catches a refusal read as a
# transport failure.
def test_the_grpc_link_gives_the_coordinators_refusal_token() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_token")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var model = CoordinatorModel(pki)
    model.script_heartbeat(Scripted[HeartbeatResponse].status(Refusal.token(UInt8(7), "forbidden")))
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), model^)
    var link = _link(_config(serving.endpoint(), pki[].ca_sha256_hex()), _pki_dir(dir, pki[].ca_pem()))
    var failure = _failure(link, _identity(pair))
    assert_equal(failure.value(), LinkError.refused(Reason.new("forbidden")))
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


# Proves a coordinator address with a path is refused where the reach is made, so no link is made for an address it cannot dial.
# Catches a path ignored.
def test_a_grpc_link_is_not_made_for_an_address_it_cannot_dial() raises:
    var config = _config("https://localhost:8443/v1", String("ab") * 32)
    var refused = False
    try:
        _ = Reach[FakeLookup, RecordingLog].new(config, FakeLookup(), RecordingLog())
    except e:
        refused = e == EndpointError.path("https://localhost:8443/v1")
    assert_true(refused)


# Proves a name that cannot be looked up is a transport error of the lookup's kind, with nothing dialed. Catches a dial made
# without an address.
def test_the_grpc_link_dials_nothing_for_a_name_that_cannot_be_looked_up() raises:
    var dir = scratch(test_tmpdir(), "grpc_no_dial")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var config = _config("https://localhost:9", pki.ca_sha256_hex())
    var log = RecordingLog()
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.failing(IoError.NOT_FOUND), log.copy())
    var link = Link(config, _pki_dir(dir, pki.ca_pem()), reach^, FakeClock(), log^)
    var failure = _failure(link, _identity(pair))
    assert_true(Bool(failure))
    assert_equal(failure.value(), LinkError.transport(ErrorKind.NOT_FOUND))
    remove_tree(dir)


def _named(name: String) raises -> Heartbeat:
    var services = List[ServiceFacts]()
    services.append(ServiceFacts(ServiceName.parse(name), Version.parse("1.0"), Health.HEALTHY))
    return Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), services^, UInt64(0))


# Proves a heartbeat that names a service the wire cannot carry is refused as unsendable, by its exact text, and the stand-in
# sees no second call: the same link, whose lookup answers and whose server is the pinned one, answers the heartbeat that names
# `web-1` (one call heard), and refuses the one that names `Web_1` with the call count unchanged. Catches an unsendable
# heartbeat sent, and a refusal that stands in for a failed lookup or dial.
def test_the_grpc_link_refuses_a_service_name_the_wire_cannot_carry() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_unsendable")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var link = _link(_config(serving.endpoint(), pki[].ca_sha256_hex()), _pki_dir(dir, pki[].ca_pem()))
    var sent = link.heartbeat(_identity(pair), _named("web-1"))
    assert_equal(len(sent.features), 0)
    assert_equal(len(serving.model.calls()), 1)
    var failure = error_of(link, _identity(pair), _named("Web_1"))
    assert_true(Bool(failure))
    assert_equal(
        String(failure.value()),
        'the heartbeat is not sent: the service name "Web_1" is not one the JSON heartbeat carries: 1 to 64 bytes of'
        " a-z, 0-9 and -",
    )
    assert_equal(len(serving.model.calls()), 1)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
