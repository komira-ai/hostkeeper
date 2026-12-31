# =============================================================================
# test_malformed.mojo -- truncated, oversized and malformed DHCP packets: refused by name, in each mode and on each port, and
# never answered or learned from.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/malformed.rs (a_malformed_packet_is_refused_by_name_in_each_mode,
# a_packet_at_either_bound_is_read, options_end_at_the_end_option_or_the_last_byte). The sixteen malformed packets and their
# errors are the Rust test's, in its order. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.dhcp import Ignored, Mode, Outcome, Port
from hostkeeper_pxe_packets.dhcp_packet import MAX_PACKET, DhcpError, Packet
from hostkeeper_pxe_packets.testkit import (
    DISCOVER,
    DhcpClient,
    answers,
    bs,
    both_sets,
    offered,
    pxe_class,
    recorded,
    reply_of,
    service,
    slice_of,
)


@fieldwise_init
struct _Case(Copyable, Movable):
    var what: String
    var bytes: List[UInt8]
    var error: DhcpError


def _padded(n: Int) -> List[UInt8]:
    """A well-formed DISCOVER with `n` bytes of pad options before its end option."""
    var bytes = DhcpClient.discover(recorded(), pxe_class(), 7).bytes()
    var end = bytes.pop()
    for _ in range(n):
        bytes.append(0)
    bytes.append(end)
    return bytes^


def _discover() -> DhcpClient:
    return DhcpClient.discover(recorded(), pxe_class(), 7)


def _bad_length(code: Int, value: List[UInt8]) -> List[UInt8]:
    return _discover().without(code).plus(code, value).bytes()


def _malformed() raises -> List[_Case]:
    """The malformed packets, each with the error it is refused with."""
    var no_cookie = _discover()
    no_cookie.cookie = bs(99, 130, 83, 98)
    var token_ring = _discover()
    token_ring.htype = 6
    var long_hlen = _discover()
    long_hlen.hlen = 16
    var past_end = _discover().bytes()
    _ = past_end.pop()
    past_end.extend(bs(60, 9, 80))
    var no_length = _discover().bytes()
    _ = no_length.pop()
    no_length.append(60)
    var full = _padded(MAX_PACKET - len(_padded(0)))
    var oversized = _padded(MAX_PACKET - len(_padded(0)) + 1)
    assert_equal(len(full), MAX_PACKET)
    var short = slice_of(_discover().bytes(), 0, 239)
    var cases = List[_Case]()
    cases.append(_Case("an empty datagram", List[UInt8](), DhcpError.truncated(0)))
    cases.append(_Case("a truncated header", short^, DhcpError.truncated(239)))
    cases.append(_Case("one byte over the bound", oversized^, DhcpError.oversized(MAX_PACKET + 1)))
    cases.append(_Case("a wrong magic cookie", no_cookie.bytes(), DhcpError.no_cookie()))
    cases.append(_Case("a hardware type that is not Ethernet", token_ring.bytes(), DhcpError.not_ethernet(6, 6)))
    cases.append(_Case("a hardware length that is not 6", long_hlen.bytes(), DhcpError.not_ethernet(1, 16)))
    cases.append(_Case("an option past the end", past_end^, DhcpError.option_truncated(60)))
    cases.append(_Case("an option with no length", no_length^, DhcpError.option_truncated(60)))
    cases.append(_Case("a message type of two bytes", _bad_length(53, bs(1, 1)), DhcpError.bad_option(53, 2)))
    cases.append(_Case("an option 93 of one byte", _bad_length(93, bs(7)), DhcpError.bad_option(93, 1)))
    cases.append(_Case("an option 93 of three bytes", _bad_length(93, bs(0, 7, 0)), DhcpError.bad_option(93, 3)))
    cases.append(_Case("an empty option 93", _bad_length(93, List[UInt8]()), DhcpError.bad_option(93, 0)))
    cases.append(_Case("an option 50 of three bytes", _bad_length(50, bs(192, 0, 2)), DhcpError.bad_option(50, 3)))
    cases.append(
        _Case("an option 54 of five bytes", _bad_length(54, bs(192, 0, 2, 1, 0)), DhcpError.bad_option(54, 5))
    )
    cases.append(
        _Case("an option 97 of sixteen bytes", _bad_length(97, List[UInt8](length=16, fill=0)), DhcpError.bad_option(97, 16))
    )
    cases.append(_Case("no message type", _discover().without(53).bytes(), DhcpError.no_message_type()))
    return cases^


def _parse_error(bytes: List[UInt8]) raises -> DhcpError:
    """The error `Packet.parse` refuses `bytes` with."""
    try:
        _ = Packet.parse(bytes)
    except e:
        return e.copy()
    raise Error("the packet was read")


def test_a_malformed_packet_is_refused_by_name_in_each_mode() raises:
    """Proves each of sixteen malformed packets is refused with its own named error by the reader, and in each mode and on
    each port answered with that error as the reason and learned from by no one. Catches a short, long, foreign or
    badly-optioned datagram that gets an answer, or a reason that names the wrong option or length."""
    var cases = _malformed()
    assert_equal(len(cases), 16)
    for i in range(len(cases)):
        var what = cases[i].what.copy()
        assert_equal(_parse_error(cases[i].bytes), cases[i].error, what)
        for mode_index in range(2):
            var mode = Mode.PROXY
            if mode_index == 1:
                mode = Mode.ROUTER
            for port_index in range(2):
                var port = Port.DHCP
                if port_index == 1:
                    port = Port.PROXY_DHCP
                var dhcp = service(mode)
                var got = dhcp.on_packet(port, cases[i].bytes, answers(Optional[Platform]()), both_sets())
                assert_equal(got, Outcome.of_ignored(Ignored.malformed(cases[i].error)), what)
                assert_false(Bool(dhcp.lease(offered())), what)


def test_a_packet_at_either_bound_is_read() raises:
    """Proves the bounds themselves are packets: 240 bytes (the header and the cookie) reads to the message type check,
    and `MAX_PACKET` bytes reads and is answered. Catches a bound off by one at either end."""
    var header_only = slice_of(DhcpClient(DISCOVER, recorded()).bytes(), 0, 240)
    assert_equal(_parse_error(header_only), DhcpError.no_message_type())
    var full = _padded(MAX_PACKET - len(_padded(0)))
    var dhcp = service(Mode.PROXY)
    var offer = reply_of(dhcp.on_packet(Port.DHCP, full, answers(Optional[Platform]()), both_sets()))
    assert_equal(offer.mac, recorded())


def test_options_end_at_the_end_option_or_the_last_byte() raises:
    """Proves options after the end option are not read, and a packet whose options run to its last byte with no end option
    is read to there. Catches an option after the end that replaces the architecture, and a packet with no end option that
    is refused."""
    var after_end = DhcpClient.discover(recorded(), pxe_class(), 7).bytes()
    after_end.extend(bs(93, 2, 0, 11))
    var packet = Packet.parse(after_end)
    assert_equal(packet.arch().value().value(), 7)
    var no_end = DhcpClient.discover(recorded(), pxe_class(), 11)
    no_end.end = False
    var read = Packet.parse(no_end.bytes())
    assert_equal(read.arch().value().value(), 11)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
