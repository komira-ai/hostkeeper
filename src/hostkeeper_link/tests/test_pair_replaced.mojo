# =============================================================================
# test_pair_replaced.mojo -- a client certificate pair replaced on disk is the pair of the next heartbeat.
# =============================================================================
#
# The heartbeat leg of the gate "a certificate pair replaced on disk is used" (the renewal leg is the enrollment package's file of
# the same name). The certificate source is the real `PkiCertSource` over a pki directory laid out as the enrollment writes it; the
# link is the real `JsonMtlsLink` over a stand-in that asks for a client certificate and records the chain it was shown. The proof
# is on the JSON route because the gRPC stand-in checks no client certificate: the gRPC link is shown to be given
# the replaced pair at its next call, which is the part of it the link owns.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, unlink_if_there, write_private
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.json_stand_in import JsonReply, serve_json
from hostkeeper_testkit.loopback import closed_port, lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeLookup, RecordingLog
from hostkeeper_link.grpc import GrpcMtlsLink
from hostkeeper_link.mtls import JsonMtlsLink
from hostkeeper_link.pki import PkiCertSource
from hostkeeper_link.ports import CertState
from hostkeeper_link.ports import ClientIdentity, LinkError, TrustFault
from hostkeeper_link.reach import Reach
from hostkeeper_link.words import Feature

comptime Link = JsonMtlsLink[FakeLookup, RecordingLog, FakeClock]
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


def _localhost() -> List[String]:
    var names = List[String]()
    names.append("localhost")
    return names^


def _loopback() -> IpAddr:
    return IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(1))


def _lay(root: String, number: Int, ca_pem: String, pair: HostPair) raises:
    """The generation `number` of the pki directory `root`, holding the CA bundle and `pair`, and `current` pointing to it."""
    var gen = join(root, "gen-" + String(number))
    mkdir_p(gen)
    write_private(join(gen, "ca.pem"), Span(ca_pem.as_bytes()))
    write_private(join(gen, "cert.pem"), Span(pair.cert_pem.as_bytes()))
    write_private(join(gen, "key"), Span(pair.key_pkcs8_der))
    _ = unlink_if_there(join(root, "current"))
    symlink("gen-" + String(number), join(root, "current"))


def _beat_with(mut source: PkiCertSource[RecordingLog], mut link: Link) raises:
    var state = source.current()
    assert_true(state.kind == CertState.ENROLLED)
    _ = link.heartbeat(state.identity.value(), _beat())


# Proves the pair on disk at the time of each heartbeat is the pair the coordinator is shown: a pair replaced in the same
# generation, a new generation `current` points to, and a replacement that does not match its key (which keeps the last good pair
# and is said once). Catches a pair read at construction, a connection kept across heartbeats, or a broken pair sent.
def test_a_pair_replaced_on_disk_is_presented_at_the_next_heartbeat() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "pair_replaced_json")
    var pki = TestPki()
    var root = join(dir, "pki")
    var first = pki.host_pair("web-1")
    var second = pki.host_pair("web-1")
    var third = pki.host_pair("web-1")
    _lay(root, 1, pki.ca_pem(), first)
    var ca_path = pki.write_ca(dir, "client-ca.pem")
    var replies = List[JsonReply]()
    for _ in range(4):
        replies.append(JsonReply.http(200, NOTHING))
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](ca_path), replies^)
    var log = RecordingLog()
    var config = _config(serving.endpoint(), pki.ca_sha256_hex())
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), log.copy())
    var link = Link(config, root, reach^, FakeClock(), log.copy())
    var source = PkiCertSource[RecordingLog](root, log.copy())
    _beat_with(source, link)
    _lay(root, 1, pki.ca_pem(), second)
    _beat_with(source, link)
    _lay(root, 2, pki.ca_pem(), third)
    _beat_with(source, link)
    var other = pki.host_pair("web-2")
    var gen = join(root, "gen-2")
    write_private(join(gen, "cert.pem"), Span(other.cert_pem.as_bytes()))
    _beat_with(source, link)
    var seen = serving.finish()
    assert_equal(len(seen), 4)
    assert_true(seen[0].client_chain[0] == first.cert_der)
    assert_true(seen[1].client_chain[0] == second.cert_der)
    assert_true(seen[2].client_chain[0] == third.cert_der)
    assert_true(seen[3].client_chain[0] == third.cert_der)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "error: the client certificate and key are not used: the key " + join(gen, "key") + " does not match the certificate "
        + join(gen, "cert.pem") + "; the last good pair is kept",
    )
    rt.shutdown()
    remove_tree(dir)


# Proves the gRPC link is given the pair of the source at every call: after the pair is replaced the next call still succeeds with
# the replaced identity (request-side only; the stand-in checks no client certificate). Catches a link that keeps the first
# identity it was given and fails once it is gone.
def test_the_grpc_link_takes_the_replaced_pair_at_its_next_call() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "pair_replaced_grpc")
    var pki = ArcPointer[TestPki](TestPki())
    var root = join(dir, "pki")
    _lay(root, 1, pki[].ca_pem(), pki[].host_pair("web-1"))
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var log = RecordingLog()
    var config = _config(serving.endpoint(), pki[].ca_sha256_hex())
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), log.copy())
    var link = GrpcMtlsLink[FakeLookup, RecordingLog, FakeClock](config, root, reach^, FakeClock(), log.copy())
    var source = PkiCertSource[RecordingLog](root, log.copy())
    var state = source.current()
    _ = link.heartbeat(state.identity.value(), _beat())
    _lay(root, 2, pki[].ca_pem(), pki[].host_pair("web-1"))
    var again = source.current()
    assert_true(again != state)
    _ = link.heartbeat(again.identity.value(), _beat())
    assert_equal(len(serving.model.calls()), 2)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
