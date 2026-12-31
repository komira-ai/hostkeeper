# =============================================================================
# test_call_bound.mojo -- the bound of one call of a link on the injected clock, and the rules of the fakes.
# =============================================================================
#
# A call has `CALL_SECS` seconds from after its lookup, on the link's clock; an address reached after they are used is not dialed
# and the call ends `TIMED_OUT`. A clock that moves a call's whole bound at every reading stands for a lookup, or an address
# before, that took all of it. No test sleeps or reads a real clock.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config import Version
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import join, mkdir_p, remove_tree, symlink, write_private
from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_testkit.tls_pki import TestPki

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.beat import Heartbeat, Platform, ServiceFacts
from hostkeeper_link.fakes import FakeLookup, RecordingLog, error_of, candidates_error_of
from hostkeeper_link.fakes_ports import FakeHalts, HeardCall, SinkRule, abort_of, clear_record, forced, service, update, verdict_of, version
from hostkeeper_link.grpc import GrpcMtlsLink
from hostkeeper_link.mtls import JsonMtlsLink
from hostkeeper_link.order import Outcome
from hostkeeper_link.ports import ClientIdentity, HeldHalt, LinkError
from hostkeeper_link.reach import Reach
from hostkeeper_link.trust import server_config
from hostkeeper_link.words import Feature
from hostkeeper_link.dial import CALL_SECS, dial_tls
from hostkeeper_link.port_traits import SockAddr4
from hostkeeper_link.stream_io import new_reactor
from hostkeeper_link.ports import TrustFault


struct Ticking(StepClock, Copyable, Movable):
    """A clock that moves `CALL_SECS` seconds, a call's whole bound, at every reading."""

    var _inner: FakeClock

    def __init__(out self):
        self._inner = FakeClock()

    def mono_secs(self) -> UInt64:
        self._inner.advance(CALL_SECS)
        return self._inner.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        return self._inner.boot_id()

    def sleep_secs(self, secs: UInt64):
        self._inner.sleep_secs(secs)


def _config(pin: String) raises -> DaemonConfig:
    return DaemonConfig.parse(
        "coordinator = \"https://localhost:9\"\nca_sha256 = \"" + pin + "\"\n"
        "release_channel = \"https://releases.example.com\"\n\n[trusted_signers]\norganisation = \"komira-ai\"\n"
        "workflow = \".github/workflows/release.yml\"\nrefs = [\"refs/tags/*\"]\nhosted_runner = true\n"
    )


def _beat() raises -> Heartbeat:
    return Heartbeat(Platform.LINUX_X86_64, Version.parse("0.9.0"), List[Feature](), List[ServiceFacts](), UInt64(0))


def _pki_dir(dir: String, ca_pem: String) raises -> String:
    var root = join(dir, "pki")
    mkdir_p(join(root, "gen-1"))
    write_private(join(join(root, "gen-1"), "ca.pem"), Span(ca_pem.as_bytes()))
    symlink("gen-1", join(root, "current"))
    return root^


def _loopback() -> IpAddr:
    return IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(1))


# Proves a call whose bound is used up before its first address is dialed ends `TIMED_OUT`, over both routes, with nothing dialed.
# Catches an address dialed past the bound of the call.
def test_a_call_whose_bound_is_used_up_dials_nothing_and_ends_timed_out() raises:
    var dir = scratch(test_tmpdir(), "bound_used")
    var pki = TestPki()
    var pair = pki.host_pair("web-1")
    var identity = ClientIdentity(List[UInt8](pair.cert_pem.as_bytes()), List[UInt8](pair.key_pem.as_bytes()))
    var config = _config(pki.ca_sha256_hex())
    var root = _pki_dir(dir, pki.ca_pem())
    var json_log = RecordingLog()
    var json_reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), json_log.copy())
    var json = JsonMtlsLink[FakeLookup, RecordingLog, Ticking](config, root, json_reach^, Ticking(), json_log^)
    var json_failure = error_of(json, identity, _beat())
    assert_true(Bool(json_failure))
    assert_equal(json_failure.value(), LinkError.transport(ErrorKind.TIMED_OUT))
    var grpc_log = RecordingLog()
    var grpc_reach = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), grpc_log.copy())
    var grpc = GrpcMtlsLink[FakeLookup, RecordingLog, Ticking](config, root, grpc_reach^, Ticking(), grpc_log^)
    var grpc_failure = error_of(grpc, identity, _beat())
    assert_true(Bool(grpc_failure))
    assert_equal(grpc_failure.value(), LinkError.transport(ErrorKind.TIMED_OUT))
    var good = Reach[FakeLookup, RecordingLog].new(config, FakeLookup.answering(_loopback()), RecordingLog())
    assert_false(Bool(candidates_error_of(good)))
    remove_tree(dir)


# Proves an IPv6 address is not dialed, and a bundle that is not a certificate is no trust. Catches a dial of a family komira's
# connector does not have, or a configuration made of garbage.
def test_an_ipv6_address_is_not_dialed_and_garbage_is_no_trust() raises:
    var pki = TestPki()
    var roots = pki.ca_pem()
    var config = server_config(roots, "http/1.1")
    var reactor = new_reactor()
    var v6 = SockAddr4(IpAddr.parse("::1").value().copy(), UInt16(443))
    var refused = False
    try:
        _ = dial_tls(config^, "localhost", v6, UInt64(1), reactor)
    except e:
        refused = e == LinkError.transport(ErrorKind.UNSUPPORTED)
    assert_true(refused)
    var untrusted = False
    try:
        _ = server_config("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n", "h2")
    except e:
        untrusted = e == LinkError.untrusted(TrustFault.NO_PINNED_CA)
    assert_true(untrusted)


# Proves the rules of the fake executor: a rule for forced orders, one for unforced orders, and one for a version are matched as
# they say; a verdict is the verdict of an order that names a version. Catches a rule that matches the wrong order.
def test_a_sink_rule_matches_only_the_orders_it_says() raises:
    var plain = update("o-1", 1, "x", "2.0")
    var pushed = forced("o-2", 1, "x", "2.0")
    var target = version("2.0")
    assert_true(SinkRule(Outcome.failed()).matches(plain, target))
    assert_false(SinkRule(Outcome.failed()).only_forced(True).matches(plain, target))
    assert_true(SinkRule(Outcome.failed()).only_forced(True).matches(pushed, target))
    assert_true(SinkRule(Outcome.failed()).only_forced(False).matches(plain, target))
    assert_false(SinkRule(Outcome.failed()).only_forced(False).matches(pushed, target))
    assert_false(SinkRule(Outcome.failed()).for_version("3.0").matches(plain, target))
    var raised = False
    try:
        _ = verdict_of(clear_record("o-3", "x"), Outcome.succeeded())
    except:
        raised = True
    assert_true(raised)
    assert_false(Bool(abort_of("o-4", "x").target()))


# Proves the fake held-halt store keeps the generation before the one heard for a halt held under none, and its record of a call
# is equal to another by service, before and generation. Catches a call recorded as another.
def test_the_fake_halt_store_keeps_the_generation_before() raises:
    var halts = FakeHalts()
    var name = service("x")
    halts.halt(name, HeldHalt(UInt64(0)))
    halts.heard(name, Optional[UInt64](5), 3)
    assert_equal(halts.held(name).value(), UInt64(5))
    assert_true(HeardCall("x", Optional[UInt64](1), 2) == HeardCall("x", Optional[UInt64](1), 2))
    assert_false(HeardCall("x", Optional[UInt64](1), 2) == HeardCall("x", Optional[UInt64](1), 3))
    assert_false(HeardCall("x", Optional[UInt64](1), 2) == HeardCall("y", Optional[UInt64](1), 2))
    assert_false(HeardCall("x", Optional[UInt64](1), 2) == HeardCall("x", Optional[UInt64](2), 2))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
