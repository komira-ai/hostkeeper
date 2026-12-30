# =============================================================================
# test_ipmi_lan.mojo -- the BMC's LAN settings the daemon's heartbeat reports (`bmc_lan`), read through a fake `Ipmi` that answers
# by channel and parameter: the address of the channel that gave the MAC, the answers that are no address, a BMC with no MAC or no
# address, and the MAC and address a complete answer holds.
# =============================================================================
#
# The port of the tests of the stand-in this file tests, from crates/hostkeeper-enroll/tests/enroll/ (step H18 moves them back):
#   * bmc_lan.rs, whole (3 tests): the_address_is_the_one_of_the_channel_that_gave_the_mac,
#     no_mac_or_no_usable_address_is_no_report and only_a_complete_answer_with_a_usable_address_is_an_address;
#   * bmc.rs, 2 of 7 tests: only_a_complete_answer_with_a_mac_is_a_mac and, for its channels (the half that asserts the claim
#     stays with the claims), a_bmc_that_cannot_be_asked_leaves_the_claim_absent as
#     every_channel_of_ipmi_is_tried_before_giving_up.
# Not ported: the five other tests of bmc.rs, which read the claims of a Linux host (`LinuxClaims`, `Enroller`; step H18).
#
# Where the Mojo differs from the Rust: the fake is `testing_ipmi.FakeIpmi`, whose questions are (channel, parameter) pairs; an
# address is the package's own `Ipv4Addr`, which writes dotted decimal.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.ipmi_lan import (
    LAN_FIRST_CHANNEL,
    LAN_IP_PARAMETER,
    LAN_LAST_CHANNEL,
    LAN_MAC_PARAMETER,
    BmcLan,
    Ipv4Addr,
    bmc_lan,
    parse_lan_ip,
    parse_lan_mac,
)
from hostkeeper_daemon_health.testing_ipmi import FakeIpmi, bytes_of


def _answer(data: List[UInt8]) -> List[UInt8]:
    """A response with completion code 0, revision 0x11 and `data`."""
    var out = bytes_of(0x00, 0x11)
    out.extend(data.copy())
    return out^


def _mac() -> List[UInt8]:
    return bytes_of(0x0C, 0xC4, 0x7A, 0x00, 0x00, 0x01)


def _ip() -> List[UInt8]:
    return bytes_of(192, 0, 2, 12)


def _asked(bmc: FakeIpmi) -> String:
    var text = String()
    var asked = bmc.asked()
    for i in range(len(asked)):
        if i > 0:
            text += ","
        text += String(Int(asked[i][0])) + ":" + String(Int(asked[i][1]))
    return text^


# Proves the address is read from parameter 3 of the channel that gave the MAC, never another channel's, and the BMC is asked no
# further than that channel. Catches the address read from another parameter than 3, or from another channel than the one that gave
# the MAC, the MAC of one channel paired with the address of another, and a BMC asked past the channel that answered.
def test_the_address_is_the_one_of_the_channel_that_gave_the_mac() raises:
    var bmc = FakeIpmi()
    bmc.answer(1, LAN_IP_PARAMETER, _answer(bytes_of(192, 0, 2, 99)))
    bmc.answer(2, LAN_MAC_PARAMETER, _answer(bytes_of(0, 0, 0, 0, 0, 0)))
    bmc.answer(3, LAN_MAC_PARAMETER, _answer(_mac()))
    bmc.answer(3, LAN_IP_PARAMETER, _answer(_ip()))
    bmc.answer(4, LAN_MAC_PARAMETER, _answer(bytes_of(0x0C, 0xC4, 0x7A, 0, 0, 2)))
    bmc.answer(4, LAN_IP_PARAMETER, _answer(bytes_of(192, 0, 2, 13)))
    var lan = bmc_lan(bmc.copy())
    assert_true(Bool(lan))
    assert_true(lan.value() == BmcLan(Ipv4Addr(192, 0, 2, 12), "0c:c4:7a:00:00:01"))
    assert_equal(_asked(bmc), "1:5,2:5,3:5,3:3")
    assert_equal(Int(LAN_IP_PARAMETER), 3)
    assert_equal(Int(LAN_MAC_PARAMETER), 5)
    assert_equal(String(lan.value()), 'BmcLan { ip: 192.0.2.12, mac: "0c:c4:7a:00:00:01" }')
    assert_true(lan.value() != BmcLan(Ipv4Addr(192, 0, 2, 13), "0c:c4:7a:00:00:01"))
    assert_true(lan.value() != BmcLan(Ipv4Addr(192, 0, 2, 12), "0c:c4:7a:00:00:02"))


# Proves a BMC with no MAC, or whose channel with the MAC gives no address or one no BMC can be reached at, is no report, and a BMC
# that cannot be asked is not asked for an address. Catches a BMC reported with an address anyway (or with another channel's).
def test_no_mac_or_no_usable_address_is_no_report() raises:
    var none = FakeIpmi()
    assert_false(Bool(bmc_lan(none.copy())))
    var asked = none.asked()
    for i in range(len(asked)):
        assert_equal(Int(asked[i][1]), Int(LAN_MAC_PARAMETER))
    assert_equal(len(asked), 11)

    var unasked = FakeIpmi()
    unasked.answer(1, LAN_MAC_PARAMETER, _answer(_mac()))
    unasked.answer(2, LAN_IP_PARAMETER, _answer(_ip()))
    assert_false(Bool(bmc_lan(unasked.copy())))
    assert_equal(_asked(unasked), "1:5,1:3")

    var unset = FakeIpmi()
    unset.answer(1, LAN_MAC_PARAMETER, _answer(_mac()))
    unset.answer(1, LAN_IP_PARAMETER, _answer(bytes_of(0, 0, 0, 0)))
    assert_false(Bool(bmc_lan(unset.copy())))

    var refused = FakeIpmi()
    refused.answer(1, LAN_MAC_PARAMETER, _answer(_mac()))
    refused.answer(1, LAN_IP_PARAMETER, bytes_of(0xC1))
    assert_false(Bool(bmc_lan(refused.copy())))


# Proves a complete answer with a usable address is an address, its octets in order, and a refusal, a short or a long response, or
# an address no BMC can be reached at is none. Catches a refused command, a short or long response, or an address no BMC can be
# reached at read as an address, and the octets read in another order.
def test_only_a_complete_answer_with_a_usable_address_is_an_address() raises:
    var ip = parse_lan_ip(_answer(_ip()))
    assert_true(Bool(ip))
    assert_true(ip.value() == Ipv4Addr(192, 0, 2, 12))
    assert_true(ip.value() != Ipv4Addr(12, 2, 0, 192))
    var refused = _answer(_ip())
    refused[0] = 0xC1
    assert_false(Bool(parse_lan_ip(refused)))
    var short = _answer(_ip())
    _ = short.pop()
    assert_false(Bool(parse_lan_ip(short)))
    var long = _answer(_ip())
    long.append(0)
    assert_false(Bool(parse_lan_ip(long)))
    assert_false(Bool(parse_lan_ip(List[UInt8]())))
    var unusable: List[List[Int]] = [[0, 0, 0, 0], [127, 0, 0, 1], [169, 254, 0, 12], [224, 0, 0, 1], [255, 255, 255, 255]]
    for i in range(len(unusable)):
        var octets = bytes_of(unusable[i][0], unusable[i][1], unusable[i][2], unusable[i][3])
        assert_false(Bool(parse_lan_ip(_answer(octets))), String(i))
    var edge = parse_lan_ip(_answer(bytes_of(10, 255, 255, 254)))
    assert_true(Bool(edge))
    assert_true(edge.value() == Ipv4Addr(10, 255, 255, 254))
    var below = parse_lan_ip(_answer(bytes_of(223, 255, 255, 255)))
    assert_true(Bool(below), "the address under the multicast range is usable")
    var above = parse_lan_ip(_answer(bytes_of(240, 0, 0, 1)))
    assert_true(Bool(above), "the address over the multicast range is usable")
    var near = parse_lan_ip(_answer(bytes_of(169, 253, 0, 1)))
    assert_true(Bool(near), "the address next to the link-local range is usable")
    assert_equal(String(ip.value()), "192.0.2.12")


# Proves a complete answer with a MAC is a MAC in lower-case hex split by colons, and a refusal, a short or a long response, an empty
# one and the all-zero MAC are none. Catches a refused command, a short or long response, or an unconfigured channel read as a MAC.
def test_only_a_complete_answer_with_a_mac_is_a_mac() raises:
    var mac = parse_lan_mac(_answer(_mac()))
    assert_true(Bool(mac))
    assert_equal(mac.value(), "0c:c4:7a:00:00:01")
    var refused = _answer(_mac())
    refused[0] = 0xC1
    assert_false(Bool(parse_lan_mac(refused)))
    var short = _answer(_mac())
    _ = short.pop()
    assert_false(Bool(parse_lan_mac(short)))
    var long = _answer(_mac())
    long.append(0)
    assert_false(Bool(parse_lan_mac(long)))
    assert_false(Bool(parse_lan_mac(List[UInt8]())))
    assert_false(Bool(parse_lan_mac(_answer(bytes_of(0, 0, 0, 0, 0, 0)))))
    var last_octet = parse_lan_mac(_answer(bytes_of(0, 0, 0, 0, 0, 1)))
    assert_true(Bool(last_octet), "a MAC that is zero but for its last octet is a MAC")
    var first_octet = parse_lan_mac(_answer(bytes_of(1, 0, 0, 0, 0, 0)))
    assert_true(Bool(first_octet), "a MAC that is zero but for its first octet is a MAC")
    var ones = parse_lan_mac(_answer(bytes_of(0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF)))
    assert_true(Bool(ones))
    assert_equal(ones.value(), "ff:ff:ff:ff:ff:ff")


# Proves a BMC that cannot be asked is asked every channel of IPMI, 1 to 11, once, before giving up. Catches a reader that stops at
# the first channel that does not answer.
def test_every_channel_of_ipmi_is_tried_before_giving_up() raises:
    var bmc = FakeIpmi()
    assert_false(Bool(bmc_lan(bmc.copy())))
    var asked = bmc.asked()
    assert_equal(len(asked), Int(LAN_LAST_CHANNEL) - Int(LAN_FIRST_CHANNEL) + 1)
    for i in range(len(asked)):
        assert_equal(Int(asked[i][0]), i + 1)
    assert_equal(Int(LAN_LAST_CHANNEL), 11)
    assert_equal(bmc.count(), 11)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
