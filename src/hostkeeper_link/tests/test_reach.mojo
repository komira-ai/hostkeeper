# =============================================================================
# test_reach.mojo -- the addresses the coordinator's name is dialed at, and the one it was last reached at.
# =============================================================================
#
# The port of the reach tests of crates/hostkeeper-link/tests/heartbeat/reach.rs that do not need a connection: the order of
# the candidates, each address once, the remembered address, the configured one, and the exact line logged at each change of
# how the coordinator is reached. A handshake completing is the call of `Reach.reached()`. The tests that dial live in
# test_mtls_link and test_grpc_link_routes.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import IoError

from hostkeeper_link.fakes import candidates_error_of, Asked, FakeLookup, LOOKUP_FAILED, RecordingLog
from hostkeeper_link.port_traits import SockAddr4
from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.ports import LinkError
from hostkeeper_link.reach import Candidate, Reach, Source, ipv4_be, link_error_of, socket_text


def _refused() -> Int:
    """ECONNREFUSED on this platform: 111 on Linux, 61 on a Mac."""
    comptime if CompilationTarget.is_macos():
        return 61
    else:
        return 111


comptime NAME = "coordinator.example.com"
comptime PORT = UInt16(8443)


def _config(extra: String) raises -> DaemonConfig:
    return DaemonConfig.parse(
        "coordinator = \"https://" + NAME + ":8443\"\n" + extra + "ca_sha256 = \"" + String("ab") * 32 + "\"\n"
        "release_channel = \"https://releases.example.com\"\n\n[trusted_signers]\norganisation = \"komira-ai\"\n"
        "workflow = \".github/workflows/release.yml\"\nrefs = [\"refs/tags/*\"]\nhosted_runner = true\n"
    )


def _ip(a: Int, b: Int, c: Int, d: Int) -> IpAddr:
    return IpAddr.v4(UInt8(a), UInt8(b), UInt8(c), UInt8(d))


def _list(*ips: IpAddr) -> List[IpAddr]:
    var out = List[IpAddr]()
    for i in range(len(ips)):
        out.append(ips[i].copy())
    return out^


def _at(ip: IpAddr) -> SockAddr4:
    return SockAddr4(ip.copy(), PORT)


def _shown(candidates: List[Candidate]) -> List[String]:
    var out = List[String]()
    for i in range(len(candidates)):
        out.append(String(candidates[i].addr))
    return out^


def _reach(extra: String, lookup: FakeLookup, log: RecordingLog) raises -> Reach[FakeLookup, RecordingLog]:
    return Reach[FakeLookup, RecordingLog].new(_config(extra), lookup.copy(), log.copy())


def _not_looked_up() -> String:
    return "its name cannot be looked up: " + LOOKUP_FAILED


# Proves a heartbeat goes to the last address reached while the name cannot be looked up, with one line saying so, and a lookup
# that answers again is said once more; the first reach through the name says nothing. Catches an address forgotten when the
# resolver fails, or a line at every heartbeat.
def test_heartbeats_go_to_the_last_address_reached_while_the_name_cannot_be_looked_up() raises:
    var lookup = FakeLookup.answering(_ip(192, 0, 2, 1))
    var log = RecordingLog()
    var reach = _reach("", lookup, log)
    var first = reach.candidates()
    reach.reached(first[0])
    assert_equal(String(reach.remembered().value()), "192.0.2.1:8443")
    assert_equal(len(log.lines()), 0)
    lookup.fail(IoError.OTHER)
    for _ in range(2):
        var candidates = reach.candidates()
        assert_equal(_shown(candidates)[0], "192.0.2.1:8443")
        reach.reached(candidates[0])
    lookup.answer(_list(_ip(192, 0, 2, 1)))
    var again = reach.candidates()
    reach.reached(again[0])
    var asked = lookup.asked()
    assert_equal(len(asked), 4)
    assert_true(asked[0] == Asked(NAME, PORT))
    var lines = log.lines()
    assert_equal(len(lines), 2)
    assert_equal(
        lines[0],
        "the coordinator " + NAME + " answers at 192.0.2.1:8443, the last address that answered as it (" + _not_looked_up() + ")",
    )
    assert_equal(lines[1], "the coordinator " + NAME + " answers at 192.0.2.1:8443")


# Proves a name that cannot be looked up from the start is dialed at the config's coordinator_ip on the URL's port, said once
# though it is also the address remembered; with no such address the lookup's error is raised, and a name with no address is not
# found. Catches coordinator_ip ignored, a line repeated, or a silent empty list.
def test_a_name_that_cannot_be_looked_up_from_the_start_is_dialed_at_coordinator_ip() raises:
    var lookup = FakeLookup.failing(IoError.OTHER)
    var log = RecordingLog()
    var reach = _reach("coordinator_ip = \"192.0.2.7\"\n", lookup, log)
    for _ in range(2):
        var candidates = reach.candidates()
        assert_equal(len(candidates), 1)
        assert_equal(String(candidates[0].addr), "192.0.2.7:8443")
        assert_true(candidates[0].source == Source.CONFIGURED)
        reach.reached(candidates[0])
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "the coordinator " + NAME + " answers at 192.0.2.7:8443, the daemon config's coordinator_ip (" + _not_looked_up() + ")",
    )
    var bare_log = RecordingLog()
    var bare = _reach("", FakeLookup.failing(IoError.OTHER), bare_log)
    var refused = candidates_error_of(bare)
    assert_true(refused and refused.value().kind == IoError.OTHER)
    assert_false(Bool(bare.remembered()))
    assert_equal(len(bare_log.lines()), 0)
    var empty = _reach("", FakeLookup.answering_list(List[IpAddr]()), RecordingLog())
    var none = candidates_error_of(empty)
    assert_true(none and none.value().kind == IoError.NOT_FOUND)


# Proves a new address of the name is dialed first but remembered only once its handshake completes: while it is refused the
# remembered one stays, and the line says no address its name looks up to answered as it. Catches an address taken from the
# lookup before it proved to be the coordinator.
def test_a_new_address_of_the_name_is_taken_only_once_its_handshake_completes() raises:
    var lookup = FakeLookup.answering(_ip(192, 0, 2, 1))
    var log = RecordingLog()
    var reach = _reach("", lookup, log)
    var first = reach.candidates()
    reach.reached(first[0])
    lookup.answer([_ip(192, 0, 2, 2)])
    var second = reach.candidates()
    assert_equal(_shown(second)[0], "192.0.2.2:8443")
    assert_equal(_shown(second)[1], "192.0.2.1:8443")
    reach.reached(second[1])
    assert_equal(String(reach.remembered().value()), "192.0.2.1:8443")
    var third = reach.candidates()
    reach.reached(third[0])
    assert_equal(String(reach.remembered().value()), "192.0.2.2:8443")
    var lines = log.lines()
    assert_equal(len(lines), 2)
    assert_equal(
        lines[0],
        "the coordinator " + NAME + " answers at 192.0.2.1:8443, the last address that answered as it (no address its name looks up to answered as it)",
    )
    assert_equal(lines[1], "the coordinator " + NAME + " answers at 192.0.2.2:8443")


# Proves the order: the name's addresses (the remembered one first when it is one of them), the remembered address, the
# configured one, each once at its first place; a resolver that turns the order keeps the name reached where it was, saying
# nothing; an address remembered from an earlier run is dialed when the name cannot be looked up, and said as remembered.
# Catches an address dialed twice or an order that follows the resolver's.
def test_addresses_are_dialed_name_first_then_remembered_then_configured_each_once() raises:
    var two = _list(_ip(192, 0, 2, 1), _ip(192, 0, 2, 2))
    var wide = _reach("coordinator_ip = \"192.0.2.8\"\n", FakeLookup.answering_list(two), RecordingLog())
    var seen = wide.remembering(_at(_ip(192, 0, 2, 9))).candidates()
    var want = ["192.0.2.1:8443", "192.0.2.2:8443", "192.0.2.9:8443", "192.0.2.8:8443"]
    assert_equal(len(seen), 4)
    for i in range(4):
        assert_equal(_shown(seen)[i], want[i])
    var once = _reach("coordinator_ip = \"192.0.2.1\"\n", FakeLookup.answering_list(two), RecordingLog())
    var dedup = once.remembering(_at(_ip(192, 0, 2, 2))).candidates()
    assert_equal(len(dedup), 2)
    assert_equal(_shown(dedup)[0], "192.0.2.2:8443")
    assert_equal(_shown(dedup)[1], "192.0.2.1:8443")

    var lookup = FakeLookup.answering_list(two)
    var log = RecordingLog()
    var turning = _reach("", lookup, log)
    var one = turning.candidates()
    turning.reached(one[0])
    lookup.answer([_ip(192, 0, 2, 2), _ip(192, 0, 2, 1)])
    var turned = turning.candidates()
    assert_equal(_shown(turned)[0], "192.0.2.1:8443")
    turning.reached(turned[0])
    assert_equal(len(log.lines()), 0)

    var earlier_log = RecordingLog()
    var earlier = _reach("", FakeLookup.failing(IoError.OTHER), earlier_log)
    var remembered = earlier.remembering(_at(_ip(192, 0, 2, 9))).candidates()
    assert_equal(len(remembered), 1)
    assert_true(remembered[0].source == Source.REMEMBERED)
    earlier.reached(remembered[0])
    assert_equal(
        earlier_log.lines()[0],
        "the coordinator " + NAME + " answers at 192.0.2.9:8443, the last address that answered as it (" + _not_looked_up() + ")",
    )


# Proves a URL whose host is an address is that address and nothing is looked up. Catches a literal sent to the resolver.
def test_an_address_host_is_not_looked_up() raises:
    var lookup = FakeLookup.failing(IoError.OTHER)
    var text = "coordinator = \"https://192.0.2.5:9443\"\nca_sha256 = \"" + String("ab") * 32 + "\"\nrelease_channel = \"https://releases.example.com\"\n\n[trusted_signers]\norganisation = \"komira-ai\"\nworkflow = \".github/workflows/release.yml\"\nrefs = [\"refs/tags/*\"]\nhosted_runner = true\n"
    var reach = Reach[FakeLookup, RecordingLog].new(DaemonConfig.parse(text), lookup.copy(), RecordingLog())
    var candidates = reach.candidates()
    assert_equal(String(candidates[0].addr), "192.0.2.5:9443")
    assert_equal(len(lookup.asked()), 0)


# Proves a lookup's failure is the link's transport error of the kind of the file layer's (not found, permission denied, invalid
# data), or else of the operating-system number it carries, or other. Catches a lookup that failed told as another kind.
def test_a_failed_lookup_is_the_transport_error_of_its_kind() raises:
    assert_equal(link_error_of(IoError.own(IoError.NOT_FOUND, "x")), LinkError.transport(ErrorKind.NOT_FOUND))
    assert_equal(link_error_of(IoError.os(_refused())), LinkError.transport(ErrorKind.CONNECTION_REFUSED))
    assert_equal(link_error_of(IoError.own(IoError.OTHER, "x")), LinkError.transport(ErrorKind.OTHER))


# Proves an address is written as a socket address is, an IPv6 one in brackets, and only an IPv4 address has the number komira
# dials (127.0.0.1 is 0x0100007F). Catches an IPv6 address dialed as an IPv4 one.
def test_a_socket_address_is_written_with_its_port_and_only_ipv4_has_a_dial_number() raises:
    var v4 = SockAddr4(IpAddr.v4(127, 0, 0, 1), UInt16(8443))
    assert_equal(socket_text(v4), "127.0.0.1:8443")
    assert_equal(Int(ipv4_be(v4.ip)), 0x0100007F)
    var v6 = SockAddr4(IpAddr.parse("::1").value().copy(), UInt16(443))
    assert_equal(socket_text(v6), "[::1]:443")
    assert_equal(Int(ipv4_be(v6.ip)), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
