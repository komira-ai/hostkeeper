# =============================================================================
# test_grpc_link_routes.mojo -- the gRPC link through the reach: the address remembered and the next address.
# =============================================================================
#
# The port of the reach tests of crates/hostkeeper-link/tests/heartbeat/reach.rs and grpc.rs that dial: the gRPC link reaches the
# address remembered once the name cannot be looked up and says so once through the reach, and goes on to the next address when
# the first one's connection is refused. The coordinator's address with a path is test_grpc_link's. The stand-in is on loopback; its
# certificate is for `localhost`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import IoError, join, mkdir_p, remove_tree, symlink, write_private
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import error_of, FakeLookup, LOOKUP_FAILED, RecordingLog
from hostkeeper_link.grpc import GrpcMtlsLink
from hostkeeper_link.ports import ClientIdentity, LinkError
from hostkeeper_link.reach import Reach
from hostkeeper_link.words import Feature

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


# Proves the gRPC link reaches the address remembered once the name cannot be looked up, with one line through the reach saying
# why, and the stand-in saw both calls. Catches a gRPC heartbeat that stops with the lookup.
def test_the_grpc_link_reaches_the_last_address_while_the_name_cannot_be_looked_up() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_last")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var lookup = FakeLookup.answering(_loopback())
    var log = RecordingLog()
    var config = _config(serving.endpoint(), pki[].ca_sha256_hex())
    var reach = Reach[FakeLookup, RecordingLog].new(config, lookup.copy(), log.copy())
    var link = Link(config, _pki_dir(dir, pki[].ca_pem()), reach.copy(), FakeClock(), log.copy())
    _ = link.heartbeat(_identity(pair), _beat())
    lookup.fail(IoError.OTHER)
    _ = link.heartbeat(_identity(pair), _beat())
    assert_equal(len(serving.model.calls()), 2)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "the coordinator localhost answers at 127.0.0.1:"
        + String(serving.port)
        + ", the last address that answered as it (its name cannot be looked up: " + LOOKUP_FAILED + ")",
    )
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


# Proves the gRPC link goes on to the next address when the first one's connection is refused, remembers the one that answered,
# and says nothing since the name is still how the coordinator is reached. Catches a call that gives up at the first address.
def test_the_grpc_link_goes_on_to_the_next_address_when_the_first_is_refused() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "grpc_next")
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), CoordinatorModel(pki))
    var log = RecordingLog()
    var config = _config(serving.endpoint(), pki[].ca_sha256_hex())
    var first = IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(2))
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(first, _loopback()), log.copy())
    var link = Link(config, _pki_dir(dir, pki[].ca_pem()), reach.copy(), FakeClock(), log.copy())
    _ = link.heartbeat(_identity(pair), _beat())
    assert_equal(String(reach.remembered().value()), "127.0.0.1:" + String(serving.port))
    assert_equal(len(serving.model.calls()), 1)
    assert_equal(len(log.lines()), 0)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
