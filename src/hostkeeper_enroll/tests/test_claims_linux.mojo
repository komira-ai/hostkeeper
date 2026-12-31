# =============================================================================
# test_claims_linux.mojo -- the claims of a Linux host, read from a scratch tree,
# and the BMC MAC claim read through a fake `Ipmi`.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/bmc.rs and of the three claims
# tests of host.rs (the key-drawing tests of host.rs are in test_key). The tree of
# files is made in the scratch directory of a `World`; the host's own files are
# only named, never read. The BMC fake answers by channel and records each
# question behind an `ArcPointer`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from sync import SpinMutex

from hostkeeper_steps._sys import IoError, join, mkdir_p, write_private
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_enroll.bmc import Ipmi, LAN_CHANNEL_FIRST, LAN_CHANNEL_LAST, LAN_MAC_PARAMETER, NoIpmi, parse_lan_mac
from hostkeeper_enroll.claims import ClaimsSource, LinuxClaims
from hostkeeper_enroll.enroller import Enroller
from hostkeeper_enroll.enroller_types import Outcome, Ports
from hostkeeper_enroll.fakes import FakeManaged, SharedEntropy, World
from hostkeeper_enroll.fakes_coordinator import FakeCoordinator, FakeWall
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.wire import Claims


struct _Answer(Copyable, Movable):
    var channel: UInt8
    var bytes: List[UInt8]

    def __init__(out self, channel: UInt8, var bytes: List[UInt8]):
        self.channel = channel
        self.bytes = bytes^


struct _Cell(Movable):
    var lock: SpinMutex
    var answers: List[_Answer]
    var asked: List[Tuple[UInt8, UInt8]]

    def __init__(out self, var answers: List[_Answer]):
        self.lock = SpinMutex()
        self.answers = answers^
        self.asked = List[Tuple[UInt8, UInt8]]()


struct FakeBmc(Copyable, Ipmi, Movable):
    """A BMC that answers each channel as it was given (an error for a channel not named), and records each (channel,
    parameter) it was asked."""

    var _state: ArcPointer[_Cell]

    def __init__(out self, var answers: List[_Answer]):
        self._state = ArcPointer[_Cell](_Cell(answers^))

    def asked(self) -> List[Tuple[UInt8, UInt8]]:
        self._state[].lock.lock()
        var out = self._state[].asked.copy()
        self._state[].lock.unlock()
        return out^

    def channels(self) -> List[Int]:
        """The channels asked, in order."""
        var out = List[Int]()
        var asked = self.asked()
        for i in range(len(asked)):
            out.append(Int(asked[i][0]))
        return out^

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        self._state[].lock.lock()
        self._state[].asked.append((channel, parameter))
        var found = Optional[List[UInt8]]()
        for i in range(len(self._state[].answers)):
            ref one = self._state[].answers[i]
            if one.channel == channel:
                found = Optional[List[UInt8]](one.bytes.copy())
        self._state[].lock.unlock()
        if not found:
            raise IoError.other("no such channel")
        return found.take()


def _answer(mac: List[UInt8]) -> List[UInt8]:
    """A response with completion code 0, revision 0x11 and `mac`."""
    var out: List[UInt8] = [0x00, 0x11]
    out.extend(Span(mac))
    return out^


def _mac() -> List[UInt8]:
    return [0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x01]


def _range(first: Int, last: Int) -> List[Int]:
    var out = List[Int]()
    for i in range(first, last + 1):
        out.append(i)
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _put(root: String, dirs: String, name: String, bytes: List[UInt8]) raises:
    """Writes `bytes` to `<root>/<dirs>/<name>`, making the directories."""
    var dir = root.copy()
    var parts = dirs.split("/")
    for i in range(len(parts)):
        dir = join(dir, String(parts[i]))
        mkdir_p(dir)
    write_private(join(dir, name), Span(bytes))


def _source(root: String) -> LinuxClaims[NoIpmi]:
    return LinuxClaims[NoIpmi].new(
        join(join(root, "etc"), "machine-id"),
        join(join(root, "dmi"), "product_serial"),
        join(join(root, "dmi"), "product_uuid"),
        join(root, "net"),
    )


def _bmc_source(root: String, var bmc: FakeBmc) -> LinuxClaims[FakeBmc]:
    return LinuxClaims[FakeBmc].new(
        join(join(root, "etc"), "machine-id"),
        join(join(root, "dmi"), "product_serial"),
        join(join(root, "dmi"), "product_uuid"),
        join(root, "net"),
    ).with_ipmi(bmc^)


def _claims_with(world: World, bmc: FakeBmc) raises -> Claims:
    """The claims of a host with no files to read, whose BMC is `bmc`."""
    try:
        return _bmc_source(world.dir, bmc.copy()).claims()
    except e:
        raise Error("Linux claims are never an error: " + String(e))


# Proves a claim read from the BMC is read from parameter 5 of channel one, spelt in lower case, and that no channel
# after the one that answered is asked. Catches the BMC MAC read from another parameter, a BMC asked past the channel
# that answered, and a MAC spelt in another case than the one the coordinator compares.
def test_a_bmc_that_answers_on_channel_one_gives_the_claim_in_lower_case() raises:
    var world = World.new("bmc_one")
    var answers = List[_Answer]()
    answers.append(_Answer(1, _answer([0x0C, 0xC4, 0x7A, 0xAB, 0xCD, 0xEF])))
    var bmc = FakeBmc(answers^)
    var claims = _claims_with(world, bmc)
    assert_true(Bool(claims.bmc_mac))
    assert_equal(claims.bmc_mac.value(), "0c:c4:7a:ab:cd:ef")
    var asked = bmc.asked()
    assert_equal(len(asked), 1)
    assert_equal(Int(asked[0][0]), 1)
    assert_equal(Int(asked[0][1]), Int(LAN_MAC_PARAMETER))
    assert_equal(Int(LAN_MAC_PARAMETER), 5)


# Proves the first channel that answers with a MAC gives the claim, whichever it is, and that a channel without a MAC (an
# error, a refusal, an unconfigured all-zero MAC) does not end the search. Catches a BMC whose LAN channel is not 1
# claiming nothing.
def test_the_first_channel_that_answers_with_a_mac_gives_the_claim() raises:
    var world = World.new("bmc_later")
    var answers = List[_Answer]()
    answers.append(_Answer(2, [UInt8(0xCC)]))
    answers.append(_Answer(3, _answer([0, 0, 0, 0, 0, 0])))
    answers.append(_Answer(8, _answer(_mac())))
    answers.append(_Answer(9, _answer([0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x02])))
    var bmc = FakeBmc(answers^)
    var claims = _claims_with(world, bmc)
    assert_true(Bool(claims.bmc_mac))
    assert_equal(claims.bmc_mac.value(), "0c:c4:7a:00:00:01")
    assert_true(bmc.channels() == _range(1, 8))


# Proves a host whose BMC cannot be asked still makes its other claims, with the BMC claim absent, after every channel is
# tried. Catches a host with no BMC failing the request instead of leaving the claim absent, and a channel of IPMI not
# being tried before giving up.
def test_a_bmc_that_cannot_be_asked_leaves_the_claim_absent() raises:
    var world = World.new("bmc_none")
    _put(world.dir, "etc", "machine-id", _bytes_of("0123456789abcdef0123456789abcdef\n"))
    var bmc = FakeBmc(List[_Answer]())
    var claims = _claims_with(world, bmc)
    assert_false(Bool(claims.bmc_mac))
    assert_equal(claims.machine_id.value(), "0123456789abcdef0123456789abcdef")
    assert_true(bmc.channels() == _range(1, 11))
    assert_equal(LAN_CHANNEL_FIRST, 1)
    assert_equal(LAN_CHANNEL_LAST, 11)


# Proves only a complete answer with a MAC is a MAC, and that the all-ones MAC is one (the Rust `parse_lan_mac` refuses only
# all zeros). Catches a refused command, a short or long response, or an all-zero (unconfigured) channel read as a MAC, and
# the all-ones MAC refused.
def test_only_a_complete_answer_with_a_mac_is_a_mac() raises:
    var good = _answer(_mac())
    var got = parse_lan_mac(Span(good))
    assert_true(Bool(got))
    assert_equal(got.value(), "0c:c4:7a:00:00:01")
    var refused = good.copy()
    refused[0] = 0xC1
    assert_false(Bool(parse_lan_mac(Span(refused))))
    var short = List[UInt8]()
    for i in range(7):
        short.append(good[i])
    assert_false(Bool(parse_lan_mac(Span(short))))
    var long = good.copy()
    long.append(0)
    assert_false(Bool(parse_lan_mac(Span(long))))
    assert_false(Bool(parse_lan_mac(Span(List[UInt8]()))))
    var zero = _answer([0, 0, 0, 0, 0, 0])
    assert_false(Bool(parse_lan_mac(Span(zero))))
    var ones = _answer([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF])
    var all_ones = parse_lan_mac(Span(ones))
    assert_true(Bool(all_ones))
    assert_equal(all_ones.value(), "ff:ff:ff:ff:ff:ff")


comptime _BmcEnroller = Enroller[
    FakeCoordinator, PkiDir, LinuxClaims[FakeBmc], SharedEntropy, FakeWall, FakeClock, FakeManaged
]
comptime _BmcPorts = Ports[FakeCoordinator, PkiDir, LinuxClaims[FakeBmc], SharedEntropy, FakeWall, FakeClock, FakeManaged]


# Proves the BMC MAC read on the host is the claim in the enrollment request the coordinator receives. Catches the BMC
# MAC read but dropped on the way to the coordinator.
def test_the_bmc_mac_reaches_the_enrollment_request() raises:
    var world = World.new("bmc_request")
    var answers = List[_Answer]()
    answers.append(_Answer(1, _answer(_mac())))
    var ports = _BmcPorts(
        world.coordinator.copy(),
        PkiDir.new(world.pki()),
        _bmc_source(world.dir, FakeBmc(answers^)),
        world.entropy.copy(),
        world.wall.copy(),
        world.clock.copy(),
        Optional[FakeManaged](world.managed.copy()),
    )
    var enroller = _BmcEnroller.open(world.settings(), ports^)
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.PENDING)
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 1)
    assert_true(Bool(enrolls[0].claims.bmc_mac))
    assert_equal(enrolls[0].claims.bmc_mac.value(), "0c:c4:7a:00:00:01")


# Proves two sources are the same only with the same files and both with a reader or both without, and that a source
# prints its files and whether it has a reader. Catches a source with a BMC taken for one without, and the reader missing
# from what a source prints.
def test_a_source_keeps_the_files_and_the_reader_it_was_given() raises:
    var host = LinuxClaims[FakeBmc].host()
    var with_first = LinuxClaims[FakeBmc].host().with_ipmi(FakeBmc(List[_Answer]()))
    var with_second = LinuxClaims[FakeBmc].host().with_ipmi(FakeBmc(List[_Answer]()))
    assert_true(with_first == with_second)
    assert_false(with_first == host)
    assert_false(host == with_first)
    assert_true(host == LinuxClaims[FakeBmc].host())
    assert_false(host.has_ipmi())
    assert_true(with_first.has_ipmi())
    var elsewhere = LinuxClaims[FakeBmc].new(String("/a"), String("/b"), String("/c"), String("/d"))
    assert_false(elsewhere == host)
    assert_true(String(host).find("ipmi: false").or_else(-1) >= 0)
    assert_true(String(with_first).find("ipmi: true").or_else(-1) >= 0)


# Proves Linux claims are trimmed, sorted, without duplicates and without loopback, an interface without an address file
# being skipped. Catches claims read untrimmed, a loopback or duplicate address claimed, or addresses in the order the
# directory lists them (which would change the request between restarts).
def test_linux_claims_are_trimmed_sorted_and_without_loopback() raises:
    var world = World.new("claims")
    var root = world.dir.copy()
    _put(root, "etc", "machine-id", _bytes_of("0123456789abcdef0123456789abcdef\n"))
    _put(root, "dmi", "product_serial", _bytes_of("  SN-42 \n"))
    _put(root, "dmi", "product_uuid", _bytes_of("4c4c4544-0000-1000-8000-000000000001\n"))
    _put(root, "net/eth1", "address", _bytes_of("02:00:00:00:00:02\n"))
    _put(root, "net/eth0", "address", _bytes_of("02:00:00:00:00:01\n"))
    _put(root, "net/bond0", "address", _bytes_of("02:00:00:00:00:01\n"))
    _put(root, "net/lo", "address", _bytes_of("00:00:00:00:00:00\n"))
    mkdir_p(join(join(root, "net"), "tun0"))
    var got = _source(root).claims()
    var expected = Claims()
    expected.machine_id = Optional[String]("0123456789abcdef0123456789abcdef")
    expected.product_serial = Optional[String]("SN-42")
    expected.product_uuid = Optional[String]("4c4c4544-0000-1000-8000-000000000001")
    expected.network_addresses = ["02:00:00:00:00:01", "02:00:00:00:00:02"]
    assert_true(got == expected)
    assert_equal(len(got.network_addresses), 2)


# Proves a claim that cannot be read is absent, not an error: no files at all, a blank file, bytes that are not text, a
# directory where a file should be, and a net that is a file. Catches a claim that cannot be read failing the request.
def test_an_unreadable_claim_is_absent() raises:
    var world = World.new("no_claims")
    var root = world.dir.copy()
    assert_true(_source(root).claims() == Claims())
    _put(root, "etc", "machine-id", _bytes_of("   \n"))
    _put(root, "dmi", "product_serial", [UInt8(0xFF), UInt8(0xFE), UInt8(0x00)])
    mkdir_p(join(join(root, "dmi"), "product_uuid"))
    write_private(join(root, "net"), Span(_bytes_of("not a directory")))
    assert_true(_source(root).claims() == Claims())


# Proves the host's claims are read from the files the design names, and from no others. Catches the host's claims being
# read from anywhere else.
def test_the_host_claims_are_read_from_the_host_files() raises:
    var host = String(LinuxClaims[NoIpmi].host())
    var paths = List[String]()
    paths.append("/etc/machine-id")
    paths.append("/sys/class/dmi/id/product_serial")
    paths.append("/sys/class/dmi/id/product_uuid")
    paths.append("/sys/class/net")
    for i in range(len(paths)):
        assert_true(host.find(String('"') + paths[i] + '"').or_else(-1) >= 0)
    assert_true(LinuxClaims[NoIpmi].host() == LinuxClaims[NoIpmi].host())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
