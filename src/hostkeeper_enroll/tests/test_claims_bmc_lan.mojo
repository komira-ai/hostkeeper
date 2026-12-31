# =============================================================================
# test_claims_bmc_lan.mojo -- the BMC's LAN settings the daemon's heartbeat
# reports (`bmc_lan`), read through a fake `Ipmi` that answers by channel and
# parameter.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/bmc_lan.rs: the address of the
# channel that gave the MAC, the answers that are no address, and a BMC with no
# MAC or no address. The fake keeps what it was asked behind an `ArcPointer`, so
# the test keeps one handle and hands the other to `bmc_lan`.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from sync import SpinMutex

from hostkeeper_steps._sys import IoError

from hostkeeper_enroll.bmc import (
    BmcLan,
    Ipmi,
    Ipv4,
    LAN_IP_PARAMETER,
    LAN_MAC_PARAMETER,
    bmc_lan,
    parse_lan_ip,
)


struct _Answer(Copyable, Movable):
    var channel: UInt8
    var parameter: UInt8
    var bytes: List[UInt8]

    def __init__(out self, channel: UInt8, parameter: UInt8, var bytes: List[UInt8]):
        self.channel = channel
        self.parameter = parameter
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
    """A BMC that answers each (channel, parameter) as it was given, an error for any other, and records each question."""

    var _state: ArcPointer[_Cell]

    def __init__(out self, var answers: List[_Answer]):
        self._state = ArcPointer[_Cell](_Cell(answers^))

    def asked(self) -> List[Tuple[UInt8, UInt8]]:
        self._state[].lock.lock()
        var out = self._state[].asked.copy()
        self._state[].lock.unlock()
        return out^

    def lan_parameter(self, channel: UInt8, parameter: UInt8) raises IoError -> List[UInt8]:
        self._state[].lock.lock()
        self._state[].asked.append((channel, parameter))
        var found = Optional[List[UInt8]]()
        for i in range(len(self._state[].answers)):
            ref one = self._state[].answers[i]
            if one.channel == channel and one.parameter == parameter:
                found = Optional[List[UInt8]](one.bytes.copy())
        self._state[].lock.unlock()
        if not found:
            raise IoError.other("no such channel")
        return found.take()


def _answers() -> List[_Answer]:
    return List[_Answer]()


def _say(mut answers: List[_Answer], channel: UInt8, parameter: UInt8, data: List[UInt8]):
    answers.append(_Answer(channel, parameter, data.copy()))


def _answer(data: List[UInt8]) -> List[UInt8]:
    """A response with completion code 0, revision 0x11 and `data`."""
    var out: List[UInt8] = [0x00, 0x11]
    out.extend(Span(data))
    return out^


def _mac() -> List[UInt8]:
    return [0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x01]


def _ip() -> List[UInt8]:
    return [192, 0, 2, 12]


def _same_questions(asked: List[Tuple[UInt8, UInt8]], expected: List[Tuple[UInt8, UInt8]]) -> Bool:
    if len(asked) != len(expected):
        return False
    for i in range(len(asked)):
        if asked[i][0] != expected[i][0] or asked[i][1] != expected[i][1]:
            return False
    return True


# Proves the address is the one of the channel that gave the MAC, read from parameter 3, and that no channel after it is
# asked. Catches the address read from another parameter or another channel, the MAC of one channel paired with the
# address of another, and a BMC asked past the channel that answered.
def test_the_address_is_the_one_of_the_channel_that_gave_the_mac() raises:
    var answers = _answers()
    _say(answers, 1, LAN_IP_PARAMETER, _answer([192, 0, 2, 99]))
    _say(answers, 2, LAN_MAC_PARAMETER, _answer([0, 0, 0, 0, 0, 0]))
    _say(answers, 3, LAN_MAC_PARAMETER, _answer(_mac()))
    _say(answers, 3, LAN_IP_PARAMETER, _answer(_ip()))
    _say(answers, 4, LAN_MAC_PARAMETER, _answer([0x0C, 0xC4, 0x7A, 0, 0, 2]))
    _say(answers, 4, LAN_IP_PARAMETER, _answer([192, 0, 2, 13]))
    var bmc = FakeBmc(answers^)
    var got = bmc_lan(bmc.copy())
    assert_true(Bool(got))
    assert_true(got.value() == BmcLan(Ipv4(192, 0, 2, 12), String("0c:c4:7a:00:00:01")))
    var expected: List[Tuple[UInt8, UInt8]] = [
        (UInt8(1), LAN_MAC_PARAMETER),
        (UInt8(2), LAN_MAC_PARAMETER),
        (UInt8(3), LAN_MAC_PARAMETER),
        (UInt8(3), LAN_IP_PARAMETER),
    ]
    assert_true(_same_questions(bmc.asked(), expected))
    assert_equal(Int(LAN_IP_PARAMETER), 3)


# Proves a BMC with no MAC, one whose channel with the MAC gives no address, and one whose address is unset or refused are
# each no report. Catches a BMC with no usable address reported with an address anyway, or with another channel's, and a
# BMC that cannot be asked being asked for an address.
def test_no_mac_or_no_usable_address_is_no_report() raises:
    var none = FakeBmc(_answers())
    assert_false(Bool(bmc_lan(none.copy())))
    var asked = none.asked()
    assert_equal(len(asked), 11)
    for i in range(len(asked)):
        assert_equal(Int(asked[i][1]), Int(LAN_MAC_PARAMETER))

    var unasked_answers = _answers()
    _say(unasked_answers, 1, LAN_MAC_PARAMETER, _answer(_mac()))
    _say(unasked_answers, 2, LAN_IP_PARAMETER, _answer(_ip()))
    var unasked = FakeBmc(unasked_answers^)
    assert_false(Bool(bmc_lan(unasked.copy())))
    var expected: List[Tuple[UInt8, UInt8]] = [(UInt8(1), LAN_MAC_PARAMETER), (UInt8(1), LAN_IP_PARAMETER)]
    assert_true(_same_questions(unasked.asked(), expected))

    var unset_answers = _answers()
    _say(unset_answers, 1, LAN_MAC_PARAMETER, _answer(_mac()))
    _say(unset_answers, 1, LAN_IP_PARAMETER, _answer([0, 0, 0, 0]))
    assert_false(Bool(bmc_lan(FakeBmc(unset_answers^))))

    var refused_answers = _answers()
    _say(refused_answers, 1, LAN_MAC_PARAMETER, _answer(_mac()))
    _say(refused_answers, 1, LAN_IP_PARAMETER, [UInt8(0xC1)])
    assert_false(Bool(bmc_lan(FakeBmc(refused_answers^))))


# Proves only a complete answer with a usable address is an address, and the octets are read in order. Catches a refused
# command, a short or long response, or an address no BMC can be reached at (unset, loopback, link-local, multicast,
# broadcast) read as an address.
def test_only_a_complete_answer_with_a_usable_address_is_an_address() raises:
    var good = _answer(_ip())
    var got = parse_lan_ip(Span(good))
    assert_true(Bool(got))
    assert_true(got.value() == Ipv4(192, 0, 2, 12))
    assert_equal(String(got.value()), "192.0.2.12")
    var refused = good.copy()
    refused[0] = 0xC1
    assert_false(Bool(parse_lan_ip(Span(refused))))
    var short = List[UInt8]()
    for i in range(5):
        short.append(good[i])
    assert_false(Bool(parse_lan_ip(Span(short))))
    var long = good.copy()
    long.append(0)
    assert_false(Bool(parse_lan_ip(Span(long))))
    assert_false(Bool(parse_lan_ip(Span(List[UInt8]()))))
    var unusable: List[List[UInt8]] = [
        [0, 0, 0, 0],
        [127, 0, 0, 1],
        [169, 254, 0, 12],
        [224, 0, 0, 1],
        [255, 255, 255, 255],
    ]
    for i in range(len(unusable)):
        var response = _answer(unusable[i])
        assert_false(Bool(parse_lan_ip(Span(response))))
    var edge = _answer([10, 255, 255, 254])
    var last = parse_lan_ip(Span(edge))
    assert_true(Bool(last))
    assert_true(last.value() == Ipv4(10, 255, 255, 254))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
