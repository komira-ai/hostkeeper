# =============================================================================
# test_json_fallback.mojo -- the negotiated link over both stand-ins: JSON first, gRPC once advertised, JSON again on a failure.
# =============================================================================
#
# The route choice of the design's section 5.4, item 6, end to end: a `NegotiatedLink` of the real JSON link and the real
# gRPC link, each over its own stand-in on loopback. The first heartbeat goes over JSON, and its reply advertises `grpc-v1`; the next goes over gRPC; a gRPC
# address that refuses sends the same heartbeat over JSON at once, and a reply that does not advertise `grpc-v1` keeps the next
# ones on JSON; a transport failure of the JSON route turns gRPC off.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, write_private
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel
from hostkeeper_testkit.json_stand_in import JsonReply, serve_json
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.loopback import closed_port, lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeLookup, RecordingLog
from hostkeeper_link.grpc import GrpcMtlsLink
from hostkeeper_link.mtls import JsonMtlsLink
from hostkeeper_link.negotiated import NegotiatedLink
from hostkeeper_link.ports import ClientIdentity, LinkError, TrustFault
from hostkeeper_link.reach import Reach
from hostkeeper_link.words import Feature

comptime Json = JsonMtlsLink[FakeLookup, RecordingLog, FakeClock]
comptime Grpc = GrpcMtlsLink[FakeLookup, RecordingLog, FakeClock]
comptime Both = NegotiatedLink[Json, Grpc]
comptime ADVERTISING = "{\"reply\":\"nothing\",\"features\":[\"grpc-v1\"]}"
comptime NOTHING = "{\"reply\":\"nothing\"}"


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


def _both(json_endpoint: String, grpc_endpoint: String, pki: TestPki, root: String) raises -> Both:
    var log = RecordingLog()
    var lookup = FakeLookup.answering(_loopback())
    var json_config = _config(json_endpoint, pki.ca_sha256_hex())
    var grpc_config = _config(grpc_endpoint, pki.ca_sha256_hex())
    var json = Json(json_config, root, Reach[FakeLookup, RecordingLog].new(json_config, lookup.copy(), log.copy()), FakeClock(), log.copy())
    var grpc = Grpc(grpc_config, root, Reach[FakeLookup, RecordingLog].new(grpc_config, lookup.copy(), log.copy()), FakeClock(), log.copy())
    return Both(json^, grpc^)


def _answered(mut link: Both, identity: ClientIdentity) -> Bool:
    try:
        _ = link.heartbeat(identity, _beat())
    except:
        return False
    return True


# Proves the first heartbeat goes over JSON and, once its reply advertised grpc-v1, the next goes over gRPC. Catches gRPC tried
# first, or a reply's advertisement ignored.
def test_the_first_beat_is_json_and_grpc_follows_the_advertisement() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "fallback_follow")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var json = serve_json(rt, pki[].server_identity(_localhost()), None, [JsonReply.http(200, ADVERTISING)])
    var grpc = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var link = _both(json.endpoint(), grpc.endpoint(), pki[], _pki_dir(dir, pki[].ca_pem()))
    assert_true(_answered(link, _identity(pair)))
    assert_true(link.uses_grpc())
    assert_equal(len(grpc.model.calls()), 0)
    assert_true(_answered(link, _identity(pair)))
    assert_equal(len(grpc.model.calls()), 1)
    assert_equal(len(json.finish()), 1)
    _ = grpc.finish()
    rt.shutdown()
    remove_tree(dir)


# Proves a gRPC address that refuses sends the same heartbeat over JSON at once, so the host is not silenced, and a JSON reply
# without grpc-v1 keeps the next heartbeats on JSON. Catches a heartbeat lost with the gRPC route down, or gRPC retried at every
# beat.
def test_a_refused_grpc_address_sends_the_beat_over_json_and_json_stays() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "fallback_refused")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var json = serve_json(
        rt, pki.server_identity(_localhost()), None, [JsonReply.http(200, ADVERTISING), JsonReply.http(200, NOTHING), JsonReply.http(200, NOTHING)]
    )
    var link = _both(json.endpoint(), "https://localhost:" + String(closed_port()), pki, _pki_dir(dir, pki.ca_pem()))
    assert_true(_answered(link, _identity(pair)))
    assert_true(link.uses_grpc())
    assert_true(_answered(link, _identity(pair)))
    assert_false(link.uses_grpc())
    assert_true(_answered(link, _identity(pair)))
    var seen = json.finish()
    assert_equal(len(seen), 3)
    rt.shutdown()
    remove_tree(dir)


# Proves a transport failure of the JSON route turns gRPC off: with both stand-ins gone, the beat fails and the next one starts on
# JSON. Catches a route kept for a coordinator that cannot be reached.
def test_a_json_transport_failure_turns_grpc_off() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "fallback_json_down")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var json = serve_json(rt, pki[].server_identity(_localhost()), None, [JsonReply.http(200, ADVERTISING)])
    var grpc = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var link = _both(json.endpoint(), grpc.endpoint(), pki[], _pki_dir(dir, pki[].ca_pem()))
    assert_true(_answered(link, _identity(pair)))
    assert_true(link.uses_grpc())
    _ = json.finish()
    _ = grpc.finish()
    assert_false(_answered(link, _identity(pair)))
    assert_false(link.uses_grpc())
    rt.shutdown()
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
