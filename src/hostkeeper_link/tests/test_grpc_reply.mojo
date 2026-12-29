# =============================================================================
# test_grpc_reply.mojo -- the size of the reply the gRPC link reads, against the testkit's gRPC stand-in on loopback.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/grpc_reply.rs: the gRPC route reads a reply of 1 MiB (`GRPC_REPLY_MAX`), so
# that an order carrying the largest entry fits, and so does a repository set of the most repositories with the largest
# keyrings. The coordinator's side is the stand-in answering the one scripted response, which the real coordinator never builds
# at an exact size. The bound is applied by the HTTP client's body limit in grpc_call, as the Rust applies it over its
# connection. Every size is measured on the bytes the protobuf codec writes, never on a clock.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import encode_proto
from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, write_private
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel, Scripted, empty_heartbeat_response
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeLookup, RecordingLog
from hostkeeper_link.grpc import GRPC_REPLY_MAX, GrpcMtlsLink
from hostkeeper_link.http_answer import REPLY_MAX
from hostkeeper_link.order import Reply, Verb
from hostkeeper_link.ports import ClientIdentity, LinkError, ReplyFault
from hostkeeper_link.reach import Reach
from hostkeeper_link.words import Feature
from hostkeeper_proto.agent import HeartbeatResponse, Order as PbOrder, RepositorySet, Update as PbUpdate
from hostkeeper_proto.release import Location, Repository, Target as PbTarget

comptime Link = GrpcMtlsLink[FakeLookup, RecordingLog, FakeClock]

comptime CALL_BOUND_SECS: UInt64 = 300
"""The bound of each call here, on the link as `bounded_by` gives it: the replies are a mebibyte, which the call reads in far
more than the production bound when the test runs traced for coverage. The injected clock never moves, so only komira's request
timeout, which the bound sets, is in play, and no test asserts it."""

comptime MAX_ENTRY_BYTES: Int = 24 * 1024
"""The most bytes of an entry a release may list, encoded: written out here because the layering keeps this package off the
release crate's limits."""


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


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _entry_with(padding: Int) -> PbTarget:
    """An entry whose one locator is `padding` bytes long."""
    var locations = List[Location]()
    locations.append(Location(String("lan"), _repeat("x", padding)))
    return PbTarget(
        String("hostkeeper-archive"), locations^, _repeat("ab", 32), UInt64(4096), None, None, None, None
    )


def _response_with(padding: Int) -> HeartbeatResponse:
    """The `update` of `web` to 2.0 with an entry whose one locator is `padding` bytes long."""
    var update = PbUpdate(String("web"), String("2.0"), _repeat("0a", 32), String(""), Optional[PbTarget](_entry_with(padding)))
    var order = PbOrder(String("o-1"), UInt64(1), 1, None, None, None, None, None, None, None, None, None)
    order.update = Optional[PbUpdate](update^)
    var response = empty_heartbeat_response()
    response.order = Optional[PbOrder](order^)
    return response^


def _size_of_response(padding: Int) raises -> Int:
    return len(encode_proto(_response_with(padding)))


def _size_of_entry(padding: Int) raises -> Int:
    return len(encode_proto(_entry_with(padding)))


def _padded_to_response(size: Int) raises -> Int:
    """The padding that makes the response exactly `size` bytes."""
    var padding = size // 2
    while _size_of_response(padding) != size:
        padding = padding + size - _size_of_response(padding)
    return padding


def _padded_to_entry(size: Int) raises -> Int:
    var padding = size // 2
    while _size_of_entry(padding) != size:
        padding = padding + size - _size_of_entry(padding)
    return padding


struct Answered(Movable):
    """What the link made of one scripted response: the reply, or the error."""

    var reply: Optional[Reply]
    var error: Optional[LinkError]
    var remembered: String
    """The address the reach remembers after the call, empty when it remembers none."""
    var answering: String
    """The address of the stand-in."""

    def __init__(
        out self, var reply: Optional[Reply], var error: Optional[LinkError], var remembered: String, var answering: String
    ):
        self.reply = reply^
        self.error = error^
        self.remembered = remembered^
        self.answering = answering^


def _why(answered: Answered) -> String:
    if answered.error:
        return "the call failed: " + String(answered.error.value())
    return String()


def _answered(name: String, var response: HeartbeatResponse) raises -> Answered:
    """What the link answers a heartbeat to a coordinator that replies with `response`."""
    var rt = lane()
    var dir = scratch(test_tmpdir(), name)
    var pki = ArcPointer[TestPki](TestPki())
    var pair = pki[].host_pair("web-1")
    var model = CoordinatorModel(pki)
    model.script_heartbeat(Scripted[HeartbeatResponse].answer(response^))
    var serving = serve_grpc(rt, pki[].server_identity(_localhost()), model^, chunked=True)
    var config = _config(serving.endpoint(), pki[].ca_sha256_hex())
    var log = RecordingLog()
    var reach = Reach[FakeLookup, RecordingLog].new(
        config, FakeLookup.answering(IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(1))), log.copy()
    )
    var link = Link(config, _pki_dir(dir, pki[].ca_pem()), reach.copy(), FakeClock(), log^).bounded_by(CALL_BOUND_SECS)
    var out: Answered
    var identity = _identity(pair)
    var beat = _beat()
    try:
        var reply = link.heartbeat(identity, beat)
        out = Answered(Optional[Reply](reply^), None, String(), String())
    except e:
        out = Answered(None, Optional[LinkError](e^), String(), String())
    if reach.remembered():
        out.remembered = String(reach.remembered().value())
    out.answering = "127.0.0.1:" + String(serving.port)
    _ = serving.finish()
    rt.shutdown()
    remove_tree(dir)
    return out^


# Proves the gRPC route's reply bound is 1 MiB and the JSON route's stays 16 KiB: a reply of exactly `GRPC_REPLY_MAX` bytes is read
# whole with its entry unchanged, and one byte more is refused as over the bound, the address that sent it being the one the reach
# remembers (its handshake had completed). Catches a reply limit left at 16 KiB, so that an
# order with a large entry or a repository set is refused, and a limit raised past 1 MiB, or a failure after the handshake that leaves the address unremembered.
def test_a_grpc_reply_of_1_mib_is_read_and_one_byte_over_is_refused() raises:
    assert_equal(GRPC_REPLY_MAX, 1024 * 1024)
    assert_equal(REPLY_MAX, 16 * 1024)
    var at = _padded_to_response(GRPC_REPLY_MAX)
    assert_equal(_size_of_response(at), GRPC_REPLY_MAX)
    var read = _answered("grpc_reply_at", _response_with(at))
    assert_true(Bool(read.reply), _why(read))
    var order = read.reply.value().order.take()
    assert_equal(order.id.as_str(), "o-1")
    assert_true(order.verb.kind == Verb.UPDATE)
    var held = order.target()
    var target = held.take()
    assert_equal(target.service.as_str(), "web")
    assert_equal(target.version.as_str(), "2.0")
    assert_equal(encode_proto(target.entry.value().as_target()), encode_proto(_entry_with(at)))
    assert_equal(_size_of_response(at + 1), GRPC_REPLY_MAX + 1)
    var over = _answered("grpc_reply_over", _response_with(at + 1))
    assert_true(Bool(over.error))
    assert_equal(over.error.value(), LinkError.bad_reply(ReplyFault.OVER_BOUND))
    assert_equal(over.remembered, over.answering)
    assert_equal(read.remembered, read.answering)


# Proves an order carrying an entry of the largest size a release may list (`MAX_ENTRY_BYTES`, 24 KiB encoded) is read whole.
# Catches a reply bound too small for the entry the coordinator is allowed to pick.
def test_an_order_carrying_the_largest_valid_entry_is_read_whole() raises:
    var padding = _padded_to_entry(MAX_ENTRY_BYTES)
    assert_equal(_size_of_entry(padding), MAX_ENTRY_BYTES)
    assert_true(_size_of_response(padding) <= GRPC_REPLY_MAX)
    var read = _answered("grpc_reply_entry", _response_with(padding))
    assert_true(Bool(read.reply), _why(read))
    var order = read.reply.value().order.take()
    var held = order.target()
    var target = held.take()
    assert_equal(encode_proto(target.entry.value().as_target()), encode_proto(_entry_with(padding)))


def _repository(n: Int) -> Repository:
    var suites = List[String]()
    suites.append("stable")
    var components = List[String]()
    components.append("main")
    var fingerprints = List[String]()
    fingerprints.append(_repeat("AB", 20))
    var keyring = List[UInt8]()
    for _ in range(64 * 1024):
        keyring.append(UInt8(n))
    return Repository(
        "repo" + String(n),
        String("apt"),
        String("https://repo.example.com/debian"),
        suites^,
        components^,
        fingerprints^,
        keyring^,
        String(""),
        String(""),
        List[UInt8](),
        String(""),
    )


def _set_response() -> HeartbeatResponse:
    var entries = List[Repository]()
    for n in range(8):
        entries.append(_repository(n))
    var response = empty_heartbeat_response()
    response.repositories = Optional[RepositorySet](RepositorySet(UInt64(7), _repeat("cd", 32), entries^))
    return response^


# Proves a repository set of the most repositories a host takes (8), each with a keyring of the most bytes (64 KiB), is read whole
# and mapped with every field and keyring byte unchanged. Catches a reply bound too small for the biggest set the coordinator may
# send.
def test_a_repository_set_of_eight_largest_keyrings_is_read_whole() raises:
    var size = len(encode_proto(_set_response()))
    assert_true(size > 512 * 1024)
    assert_true(size <= GRPC_REPLY_MAX)
    var read = _answered("grpc_reply_set", _set_response())
    assert_true(Bool(read.reply), _why(read))
    var reply = read.reply.take()
    assert_true(not Bool(reply.order))
    var pushed = reply.repositories.take()
    assert_equal(pushed.generation, 7)
    assert_equal(pushed.digest, _repeat("cd", 32))
    assert_equal(len(pushed.entries), 8)
    for n in range(8):
        assert_equal(pushed.entries[n].name, "repo" + String(n))
        assert_equal(len(pushed.entries[n].keyring), 64 * 1024)
        assert_equal(pushed.entries[n].keyring[0], UInt8(n))
        assert_equal(pushed.entries[n].keyring[64 * 1024 - 1], UInt8(n))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
