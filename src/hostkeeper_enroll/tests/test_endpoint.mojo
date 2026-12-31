# =============================================================================
# test_endpoint.mojo -- the coordinator's endpoint, the probe of its CA, and the calls that must send nothing.
# =============================================================================
#
# crates/hostkeeper-enroll/src/grpc/tests.rs, the parts that need no coordinator: `an_endpoint_is_a_host_and_a_port`,
# `a_client_shows_its_coordinator_pin_and_bound`, `a_call_before_the_ca_was_read_sends_nothing` and
# `an_unreachable_coordinator_is_a_transport_error_and_clears_the_trust`; and the tests of the probe that stands where
# probe_tests.rs stood (probe.mojo says why). Nothing here dials a coordinator: a call that must dial nothing is made to the
# address of a port nobody listens on, and a dial would then be an error of another text.
# =============================================================================

from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_steps._sys import mkdir_p
from hostkeeper_steps.fakes import scratch
from hostkeeper_testkit.loopback import closed_port
from hostkeeper_testkit.tls_pki import TestPki

from hostkeeper_enroll.grpc import GrpcEnroll, GrpcError, parse_target
from hostkeeper_enroll.probe import FakeProbe, StoreProbe, no_pinned_ca_readable
from hostkeeper_enroll.store_types import CurrentPaths
from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.wire import (
    Claims,
    CoordinatorEnroll,
    EnrollRequest,
    HostId,
    Poll,
    RenewRequest,
    RequestId,
    TransportError,
)

comptime TIMEOUT_US = Int64(30_000_000)
comptime NOT_READ = "the coordinator's CA has not been read: presented_ca_der comes first"


def _pin_of(ca: Span[UInt8, _]) -> Sha256Hex:
    return Sha256Hex.parse(sha256_hex(ca)).value().copy()


def _nowhere() -> CurrentPaths:
    """Files that are never read."""
    return CurrentPaths("cert.pem", "ca.pem", "key")


def _endpoint_error(text: String) -> String:
    return (
        'the coordinator endpoint "'
        + text
        + '" is not host:port, or an https:// URL of a host with an optional port, with a DNS name or an IP address as the host'
    )


def _refused(text: String) raises:
    """Asserts that `text` is no endpoint, with the message of the Rust error."""
    var seen = String()
    try:
        _ = parse_target(text)
    except e:
        seen = String(e)
    assert_equal(seen, _endpoint_error(text))
    var made = String()
    try:
        _ = GrpcEnroll[FakeProbe].new(text, FakeProbe(), _pin_of(String("a CA").as_bytes()), _nowhere(), TIMEOUT_US)
    except e:
        made = String(e)
    assert_equal(made, _endpoint_error(text))


def _accepted(text: String, shown: String, host: String, port: Int, https: Bool) raises:
    var target = parse_target(text)
    assert_equal(target.shown, shown)
    assert_equal(target.host, host)
    assert_equal(Int(target.port), port)
    assert_equal(target.https, https)


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _repeat(unit: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += unit
    return out^


# Proves an endpoint is a host and a port: a bare host with no port, a scheme other than https, a user, a path, a query, a space,
# an empty port and a host that is no name are refused with the error text; host:port, the same under https://, a bracketed
# address, and an https:// URL with no port (443, with or without a final slash) are taken, and show their host and port.
# Catches an endpoint taken that is not one, or one refused, and a port or a host that is read wrongly.
def test_an_endpoint_is_a_host_and_a_port() raises:
    for text in [
        "",
        "has space:1",
        "127.0.0.1",
        "127.0.0.1:x",
        "http://127.0.0.1:1",
        "user@127.0.0.1:1",
        "127.0.0.1:1/path",
        "127.0.0.1:1?query",
        "-x:1",
        "https://127.0.0.1/path",
        "https://user@127.0.0.1",
        "https://",
        "https:///",
        "https://:443",
        "[::1:8443",
        "[::1]x:8443",
        "localhost:1:2",
    ]:
        _refused(String(text))
    _accepted("127.0.0.1:8443", "127.0.0.1:8443", "127.0.0.1", 8443, False)
    _accepted("https://127.0.0.1:8443", "127.0.0.1:8443", "127.0.0.1", 8443, True)
    _accepted("[::1]:8443", "[::1]:8443", "::1", 8443, False)
    _accepted("localhost:1", "localhost:1", "localhost", 1, False)
    _accepted("localhost:1/", "localhost:1", "localhost", 1, False)
    _accepted("https://coordinator.example", "coordinator.example:443", "coordinator.example", 443, True)
    _accepted("https://coordinator.example/", "coordinator.example:443", "coordinator.example", 443, True)
    _accepted("https://[::1]", "[::1]:443", "::1", 443, True)


# Proves a port is a whole number from 0 to 65535 written in digits, and that an empty port is none.
# Catches a port that wraps, a sign or a letter taken as part of one, and a missing number read as 443.
def test_a_port_is_a_number_up_to_65535() raises:
    _accepted("localhost:0", "localhost:0", "localhost", 0, False)
    _accepted("localhost:65535", "localhost:65535", "localhost", 65535, False)
    _accepted("https://localhost:7", "localhost:7", "localhost", 7, True)
    for text in ["localhost:65536", "localhost:", "localhost:-1", "localhost:+1", "localhost:1x", "localhost:99999999999999999999", "https://localhost:"]:
        _refused(String(text))


# Proves a host is an IP address, or a DNS name as rustls-pki-types reads one: letters, digits, `_`, `-` and dots; labels of 1 to 63
# bytes that neither start nor end with `-`; one trailing dot; a whole name of at most 253 bytes; a last label that is not all
# digits (so four numbers with a fifth are no name and no address).
# Catches a name refused that rustls takes, and a name taken that rustls refuses.
def test_a_host_follows_the_rule_of_rustls_pki_types() raises:
    var label63 = _repeat("a", 63)
    var label64 = _repeat("a", 64)
    for name in [
        "one.example",
        "one.example.",
        "a_b.example",
        "a-b.example",
        "UPPER.Example",
        "localhost",
        "192.0.2.4",
        "x1",
        "1x.example",
        "0.example",
        label63 + ".example",
    ]:
        _ = parse_target(String(name) + ":1")
    # a 253-byte name: three labels of 63 bytes, one of 61, and the dots between them
    var longest = label63 + "." + label63 + "." + label63 + "." + _repeat("a", 61)
    assert_equal(longest.byte_length(), 253)
    _ = parse_target(longest + ":1")
    for name in [
        "one..example",
        ".example",
        "-one.example",
        "one-.example",
        "one.-example",
        "one.example-",
        label64 + ".example",
        label63 + "." + label63 + "." + label63 + "." + _repeat("a", 62),
        "1.2.3.4.5",
        "1.2.3",
        "one.2",
        "bad name",
        "café.example",
        "one.example..",
        ".",
        "a:b",
    ]:
        _refused(String(name) + ":1")


# Proves a client shows its coordinator, its pin and its bound alone.
# Catches a client whose text leaks the files it presents or the CA it trusts.
def test_a_client_shows_its_coordinator_pin_and_bound() raises:
    var pin = _pin_of(String("a CA").as_bytes())
    var client = GrpcEnroll[FakeProbe].new(
        "localhost:8443", FakeProbe(), pin.copy(), CurrentPaths("/secret/cert", "/secret/ca", "/secret/key"), TIMEOUT_US
    )
    assert_equal(String(client), "GrpcEnroll { target: localhost:8443, pin: " + pin.as_str() + ", timeout_us: 30000000, .. }")


def _store_with(ca_pem: String, name: String) raises -> String:
    """A pki directory of a scratch whose current generation holds `ca_pem` as its CA bundle."""
    var root = scratch(test_tmpdir(), name)
    mkdir_p(root + "/current")
    Path(root + "/current/ca.pem").write_text(ca_pem)
    return root^


# Proves the store probe gives the DER of the certificate of the current CA file whose SHA-256 is the pin.
# Catches a probe that gives another certificate, or the file's text or its first block unchecked.
def test_the_store_probe_gives_the_certificate_of_the_pinned_hash() raises:
    var pki = TestPki()
    var root = _store_with(pki.ca_pem(), "probe_pinned")
    var probe = StoreProbe.new(root, Sha256Hex.parse(pki.ca_sha256_hex()).value().copy())
    assert_true(_same(probe.ca_der(), pki.ca_der()))


# Proves the store probe picks the pinned CA from a bundle of several.
# Catches a probe that takes the first or the last certificate and not the pinned one.
def test_the_store_probe_finds_the_pinned_ca_among_others() raises:
    var pki = TestPki()
    var other = TestPki()
    var bundle = other.ca_pem() + pki.ca_pem() + TestPki().ca_pem()
    var root = _store_with(bundle, "probe_among")
    var probe = StoreProbe.new(root, Sha256Hex.parse(pki.ca_sha256_hex()).value().copy())
    assert_true(_same(probe.ca_der(), pki.ca_der()))


# Proves a bundle without the pinned CA is refused with the one text that names the gap, word for word.
# Catches a probe that gives a CA the pin does not name, or an error that does not say why a host cannot enroll.
def test_the_store_probe_refuses_a_bundle_without_the_pinned_ca_with_the_gap_text() raises:
    var pki = TestPki()
    var root = _store_with(TestPki().ca_pem(), "probe_other")
    var probe = StoreProbe.new(root, Sha256Hex.parse(pki.ca_sha256_hex()).value().copy())
    var seen = String()
    try:
        _ = probe.ca_der()
    except e:
        seen = e.message
    assert_equal(
        seen,
        "the coordinator's CA cannot be read from its handshake: komira's TLS client gives no peer certificate chain, and the pki"
        " directory holds no certificate with the pinned SHA-256",
    )
    assert_equal(seen, no_pinned_ca_readable())


# Proves a missing store, a store with no CA file, an empty file and a file that is no PEM are each the same refusal.
# Catches a probe that raises another text for a case, or lets a read error through as it is.
def test_the_store_probe_refuses_a_missing_or_unreadable_bundle() raises:
    var pin = Sha256Hex.parse(TestPki().ca_sha256_hex()).value().copy()
    var base = scratch(test_tmpdir(), "probe_unreadable")
    mkdir_p(base + "/bare/current")
    var probes = List[StoreProbe]()
    probes.append(StoreProbe.new(base + "/none", pin.copy()))
    probes.append(StoreProbe.new(base + "/bare", pin.copy()))
    probes.append(StoreProbe.new(_store_with("", "probe_empty"), pin.copy()))
    probes.append(StoreProbe.new(_store_with("not a certificate\n", "probe_text"), pin.copy()))
    for i in range(len(probes)):
        var seen = String()
        try:
            _ = probes[i].ca_der()
        except e:
            seen = e.message
        assert_equal(seen, no_pinned_ca_readable())


# Proves the fake probe gives the CA it was given, a later `fail` makes it raise, a later `give` makes it give again, copies share
# the state, and a probe given nothing raises.
# Catches a fake whose answer a test cannot change after a client took it.
def test_the_fake_probe_answers_as_it_is_set() raises:
    var probe = FakeProbe()
    var empty = String()
    try:
        _ = probe.ca_der()
    except e:
        empty = e.message
    assert_equal(empty, "the fake probe was given no CA")
    var ca = List[UInt8]()
    ca.append(UInt8(1))
    ca.append(UInt8(2))
    var held = probe.copy()
    probe.give(Span(ca))
    assert_true(_same(held.ca_der(), ca))
    probe.fail("no route")
    var failed = String()
    try:
        _ = held.ca_der()
    except e:
        failed = e.message
    assert_equal(failed, "no route")
    probe.give(Span(ca))
    assert_true(_same(held.ca_der(), ca))
    assert_equal(probe.reads(), 4)
    var given = FakeProbe.giving(Span(ca))
    assert_true(_same(given.ca_der(), ca))


def _bare_request() -> EnrollRequest:
    var csr = List[UInt8]()
    csr.append(UInt8(7))
    return EnrollRequest(csr^, Claims(), String(), Optional[HostId](), None)


def _unsigned() -> Poll:
    return Poll(RequestId.of_spki(String("a key").as_bytes()), List[UInt8](), List[UInt8]())


def _renew_request() -> RenewRequest:
    var csr = List[UInt8]()
    csr.append(UInt8(9))
    return RenewRequest(HostId.new("web-1").value().copy(), csr^)


def _enroll_error(mut client: GrpcEnroll[FakeProbe]) -> String:
    try:
        _ = client.enroll(_bare_request())
    except e:
        return e.message
    return String()


def _poll_error(mut client: GrpcEnroll[FakeProbe]) -> String:
    try:
        _ = client.poll(_unsigned())
    except e:
        return e.message
    return String()


def _renew_error(mut client: GrpcEnroll[FakeProbe]) -> String:
    try:
        _ = client.renew(_renew_request())
    except e:
        return e.message
    return String()


# Proves a call made before the coordinator's CA was read is a transport error that says so, for each of the three calls, and
# dials nothing (the address is a closed port, where a dial would be an error of another text) and asks the probe nothing.
# Catches a call that reaches the network before the CA is read, or an error that does not say what to do first.
def test_a_call_before_the_ca_was_read_sends_nothing() raises:
    var probe = FakeProbe()
    var client = GrpcEnroll[FakeProbe].new(
        "localhost:" + String(closed_port()), probe.copy(), _pin_of(String("a CA").as_bytes()), _nowhere(), TIMEOUT_US
    )
    assert_equal(_enroll_error(client), NOT_READ)
    assert_equal(_poll_error(client), NOT_READ)
    assert_equal(_renew_error(client), NOT_READ)
    assert_equal(probe.reads(), 0)


# Proves a probe that gives a CA other than the pinned one has it returned for the enroller to refuse, and that the calls after it
# send nothing: that CA is trusted by nothing.
# Catches a client that trusts a CA the pin does not name, or hides it from the enroller.
def test_a_ca_other_than_the_pinned_one_is_returned_and_trusted_by_nothing() raises:
    var pinned = TestPki()
    var presented = TestPki()
    var probe = FakeProbe.giving(Span(presented.ca_der()))
    var client = GrpcEnroll[FakeProbe].new(
        "localhost:" + String(closed_port()), probe^, Sha256Hex.parse(pinned.ca_sha256_hex()).value().copy(), _nowhere(), TIMEOUT_US
    )
    assert_true(_same(client.presented_ca_der(), presented.ca_der()))
    assert_false(Bool(client.trusted))
    assert_equal(_enroll_error(client), NOT_READ)


# Proves a coordinator that cannot be reached is a transport error naming it, once the pinned CA is read; that a later probe that
# fails says it could not read the CA and clears the trust, so the call after it is the one that says the CA was not read.
# Catches an unreachable coordinator reported as anything else, and a CA of an earlier probe still trusted after a failed one.
def test_an_unreachable_coordinator_is_a_transport_error_and_clears_the_trust() raises:
    var pki = TestPki()
    var port = closed_port()
    var probe = FakeProbe.giving(Span(pki.ca_der()))
    var client = GrpcEnroll[FakeProbe].new(
        "localhost:" + String(port), probe.copy(), Sha256Hex.parse(pki.ca_sha256_hex()).value().copy(), _nowhere(), TIMEOUT_US
    )
    assert_true(_same(client.presented_ca_der(), pki.ca_der()))
    assert_true(Bool(client.trusted))
    var said = _enroll_error(client)
    assert_true(said.startswith("cannot connect to localhost:" + String(port) + ": "), said)
    probe.fail("no route")
    var failed = String()
    try:
        _ = client.presented_ca_der()
    except e:
        failed = e.message
    assert_equal(failed, "cannot read the CA of localhost:" + String(port) + ": no route")
    assert_false(Bool(client.trusted))
    assert_equal(_poll_error(client), NOT_READ)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
