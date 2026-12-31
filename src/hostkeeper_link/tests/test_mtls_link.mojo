# =============================================================================
# test_mtls_link.mojo -- the JSON link over mutual TLS, against the testkit's JSON stand-in on loopback.
# =============================================================================
#
# The port of the connection tests of crates/hostkeeper-link/tests/heartbeat/link.rs and shares.rs. The stand-in is a real TLS
# server on a port of localhost the kernel picks; the lookup is a fake that gives 127.0.0.1 for the name `localhost`, the name the
# stand-in's certificate is for. Not ported: the black-hole first address of shares.rs (a connect that never answers cannot be
# made on a loopback), which a first address that refuses stands in for.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, write_private
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.json_stand_in import CLOSE_DROP, JsonReply, serve_json
from hostkeeper_testkit.loopback import closed_port, lane
from hostkeeper_testkit.tls_pki import HostPair, TestPki

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_config import ServiceName
from hostkeeper_wire.version import Version as WireVersion
from hostkeeper_steps._sys import IoError
from hostkeeper_link.words import Health
from hostkeeper_link.wire_map import NO_TERMS, Update
from hostkeeper_link.fakes import error_of, FakeLookup, RecordingLog
from hostkeeper_link.mtls import JsonMtlsLink
from hostkeeper_link.http_answer import HEAD_MAX, REPLY_MAX
from hostkeeper_link.ports import ClientIdentity, LinkError, ReplyFault, TrustFault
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


def _pki_dir(dir: String, ca_pem: String) raises -> String:
    """A pki directory whose current generation holds `ca_pem` as its CA bundle."""
    var root = join(dir, "pki")
    mkdir_p(join(root, "gen-1"))
    write_private(join(join(root, "gen-1"), "ca.pem"), Span(ca_pem.as_bytes()))
    symlink("gen-1", join(root, "current"))
    return root^


def _localhost() -> List[String]:
    var names = List[String]()
    names.append("localhost")
    return names^


def _loopback(last: Int = 1) -> IpAddr:
    return IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(last))


def _link(config: DaemonConfig, pki_dir: String, lookup: FakeLookup, log: RecordingLog) raises -> Link:
    var reach = Reach[FakeLookup, RecordingLog].new(config, lookup.copy(), log.copy())
    return Link(config, pki_dir, reach^, FakeClock(), log.copy())


def _failure(mut link: Link, pair: HostPair) raises -> Optional[LinkError]:
    return error_of(link, _identity(pair), _beat())


# Proves the link refuses a server that does not chain to the pinned CA, and one of a CA that is not the pinned one even when
# the bundle holds it, and the server sees no request. Catches a heartbeat sent to an impostor. (A certificate made for client
# authentication only is not refused as a server's by komira's s2n, which does not check the extended key usage: not tested.)
def test_the_mtls_link_refuses_a_server_that_does_not_chain_to_the_pinned_ca() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "mtls_untrusted")
    var pki = TestPki()
    var other = TestPki()
    var pair = pki.host_pair("web-1")
    var impostors = List[String]()
    for which in range(2):
        var identity = other.server_identity(_localhost())
        var bundle = pki.ca_pem()
        if which == 1:
            bundle = other.ca_pem() + "\n" + pki.ca_pem()
        var serving = serve_json(rt, identity, None, [JsonReply.http(200, NOTHING)])
        var config = _config(serving.endpoint(), pki.ca_sha256_hex())
        var root = _pki_dir(scratch(dir, String(which)), bundle)
        var link = _link(config, root, FakeLookup.answering(_loopback()), RecordingLog())
        var failure = _failure(link, pair)
        assert_true(Bool(failure))
        assert_equal(failure.value(), LinkError.untrusted(TrustFault.SERVER_CERTIFICATE))
        var seen = serving.cancel()
        for i in range(len(seen)):
            assert_equal(len(seen[i].head), 0)
    rt.shutdown()
    remove_tree(dir)


# Proves the link dials the host and port of the daemon config, presents the name as SNI and in the Host header, and writes the
# request line of the Rust link; the reply of `nothing` is an empty reply. Catches a port or a name that is not the config's.
def test_the_link_dials_the_host_and_port_of_the_daemon_config() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "mtls_dials")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var serving = serve_json(rt, pki.server_identity(_localhost()), None, [JsonReply.http(200, NOTHING)])
    var port = serving.port
    var lookup = FakeLookup.answering(_loopback())
    var link = _link(_config(serving.endpoint(), pki.ca_sha256_hex()), _pki_dir(dir, pki.ca_pem()), lookup, RecordingLog())
    var reply = link.heartbeat(_identity(pair), _beat())
    assert_false(Bool(reply.order))
    var seen = serving.finish()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].request_line(), "POST /v1/heartbeat HTTP/1.1")
    assert_equal(seen[0].header("host"), "localhost:" + String(port))
    assert_equal(seen[0].sni, "localhost")
    var asked = lookup.asked()
    assert_equal(len(asked), 1)
    assert_equal(asked[0].host, "localhost")
    assert_equal(asked[0].port, UInt16(port))
    rt.shutdown()
    remove_tree(dir)


# Proves a client certificate of another CA reaches the coordinator, which refuses it: the failure is a transport error, not an
# untrusted one, since the client's handshake was complete. Catches a client certificate refused by the client itself.
def test_a_certificate_of_another_ca_reaches_the_coordinator_which_refuses_it() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "mtls_other_client")
    var pki = TestPki()
    var other = TestPki()
    var ca_path = pki.write_ca(dir, "client-ca.pem")
    var serving = serve_json(rt, pki.server_identity(_localhost()), Optional[String](ca_path), [JsonReply.http(200, NOTHING)])
    var link = _link(
        _config(serving.endpoint(), pki.ca_sha256_hex()), _pki_dir(dir, pki.ca_pem()), FakeLookup.answering(_loopback()), RecordingLog()
    )
    var failure = _failure(link, other.host_pair("web-1"))
    assert_true(Bool(failure))
    assert_true(failure.value().is_transport())
    _ = serving.cancel()
    rt.shutdown()
    remove_tree(dir)


# Proves the host's own certificate is presented and recorded by the coordinator, and an answer closed without the TLS close is
# read by its length. Catches a certificate not presented, or a missing close notify taken for a failed answer.
def test_close_without_notify_is_still_read_by_length() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "mtls_drop")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var ca_path = pki.write_ca(dir, "client-ca.pem")
    var serving = serve_json(
        rt, pki.server_identity(_localhost()), Optional[String](ca_path), [JsonReply.http(200, NOTHING, CLOSE_DROP)]
    )
    var link = _link(
        _config(serving.endpoint(), pki.ca_sha256_hex()), _pki_dir(dir, pki.ca_pem()), FakeLookup.answering(_loopback()), RecordingLog()
    )
    _ = link.heartbeat(_identity(pair), _beat())
    var seen = serving.finish()
    assert_equal(len(seen), 1)
    assert_equal(len(seen[0].client_chain), 1)
    assert_true(seen[0].client_chain[0] == pair.cert_der)
    rt.shutdown()
    remove_tree(dir)


# Proves nothing listening at the address is a refused connection. Catches a refused connect read as another failure.
def test_nothing_listening_is_connection_refused() raises:
    var dir = scratch(test_tmpdir(), "mtls_refused")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var config = _config("https://localhost:" + String(closed_port()), pki.ca_sha256_hex())
    var link = _link(config, _pki_dir(dir, pki.ca_pem()), FakeLookup.answering(_loopback()), RecordingLog())
    var failure = _failure(link, pair)
    assert_true(Bool(failure))
    assert_equal(failure.value(), LinkError.transport(ErrorKind.CONNECTION_REFUSED))
    remove_tree(dir)


# Proves a first address that refuses is followed by the next within the call, the address that answered is remembered, and the
# line says so. Catches a heartbeat that gives up at its first address.
def test_a_json_heartbeat_whose_first_address_refuses_reaches_the_next() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "mtls_next")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var serving = serve_json(rt, pki.server_identity(_localhost()), None, [JsonReply.http(200, NOTHING)])
    var port = serving.port
    var log = RecordingLog()
    var config = _config(serving.endpoint(), pki.ca_sha256_hex())
    var reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback(2), _loopback(1)), log.copy())
    var link = Link(config, _pki_dir(dir, pki.ca_pem()), reach.copy(), FakeClock(), log.copy())
    _ = link.heartbeat(_identity(pair), _beat())
    assert_equal(String(reach.remembered().value()), "127.0.0.1:" + String(port))
    assert_equal(len(serving.finish()), 1)
    assert_equal(len(log.lines()), 0)
    rt.shutdown()
    remove_tree(dir)


# Proves a reply longer than the bound of a head and a body is refused as over the bound, read only up to one byte past it.
# Catches a reply read without a bound.
def test_a_reply_past_the_bound_is_refused_as_over_the_bound() raises:
    var rt = lane()
    var dir = scratch(test_tmpdir(), "mtls_over_bound")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var serving = serve_json(
        rt, pki.server_identity(_localhost()), None, [JsonReply.http(200, String(" ") * (HEAD_MAX + REPLY_MAX + 4096))]
    )
    var link = _link(
        _config(serving.endpoint(), pki.ca_sha256_hex()), _pki_dir(dir, pki.ca_pem()), FakeLookup.answering(_loopback()), RecordingLog()
    )
    var failure = _failure(link, pair)
    assert_true(Bool(failure))
    assert_equal(failure.value(), LinkError.bad_reply(ReplyFault.OVER_BOUND))
    _ = serving.cancel()
    rt.shutdown()
    remove_tree(dir)


# Proves a name that cannot be looked up, with no other address, is a transport error of the lookup's kind with nothing dialed,
# and a heartbeat that names a service the wire cannot carry is refused as unsendable before any lookup. Catches a dial
# made without an address, or an unsendable heartbeat sent.
def test_a_lookup_that_fails_and_a_heartbeat_that_cannot_be_sent_dial_nothing() raises:
    var dir = scratch(test_tmpdir(), "mtls_no_dial")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var config = _config("https://localhost:9", pki.ca_sha256_hex())
    var lookup = FakeLookup.failing(IoError.NOT_FOUND)
    var link = _link(config, _pki_dir(dir, pki.ca_pem()), lookup, RecordingLog())
    var failure = _failure(link, pair)
    assert_true(Bool(failure))
    assert_equal(failure.value(), LinkError.transport(ErrorKind.NOT_FOUND))
    var services = List[ServiceFacts]()
    services.append(ServiceFacts(ServiceName.parse("Web_1"), Version.parse("1.0"), Health.HEALTHY))
    var big = Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), services^, UInt64(0))
    var unsendable = error_of(link, _identity(pair), big)
    assert_true(Bool(unsendable))
    assert_equal(len(lookup.asked()), 1)
    remove_tree(dir)


# Proves an update the coordinator asked for that the loop is not given is logged once, and again when it changes. Catches a line
# at every heartbeat, or a changed update left unsaid.
def test_an_update_that_is_not_run_is_logged_once_and_again_when_it_changes() raises:
    var dir = scratch(test_tmpdir(), "mtls_note")
    var pki = TestPki()
    var log = RecordingLog()
    var link = _link(
        _config("https://localhost:9", pki.ca_sha256_hex()), _pki_dir(dir, pki.ca_pem()), FakeLookup.answering(_loopback()), log
    )
    var first = Update(Optional[String]("web"), WireVersion.parse("2.0"), String(NO_TERMS))
    var second = Update(Optional[String]("web"), WireVersion.parse("3.0"), String(NO_TERMS))
    link.note(Optional[Update](first.copy()))
    link.note(Optional[Update](first.copy()))
    assert_equal(len(log.lines()), 1)
    link.note(Optional[Update](second^))
    assert_equal(len(log.lines()), 2)
    link.note(Optional[Update]())
    link.note(Optional[Update](first^))
    assert_equal(len(log.lines()), 3)
    remove_tree(dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
