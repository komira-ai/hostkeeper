# =============================================================================
# test_messages.mojo -- the reasons `serve` logs, each by exact equality: what a person reads when a machine got no answer.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/messages.rs (each_dhcp_reason_reads_as_logged,
# each_tftp_reason_reads_as_logged). Every text is the Rust test's, character for character. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import ClientArch
from hostkeeper_pxe_packets.dhcp import Ignored, Mode, Port
from hostkeeper_pxe_packets.dhcp_packet import MAX_PACKET, DhcpError, MessageType
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.testkit import recorded, router
from hostkeeper_pxe_packets.tftp_packet import TftpError
from hostkeeper_pxe_packets.tftp_refused import Refused


def _says(ignored: Ignored, want: String) raises:
    assert_equal(String(ignored), want)


def _refused_says(refused: Refused, want: String) raises:
    assert_equal(String(refused), want)


def test_each_dhcp_reason_reads_as_logged() raises:
    """Proves each reason a DHCP datagram is ignored reads, by exact equality, as the text `serve` logs, and the two
    message types a reply carries read as DHCPOFFER and DHCPACK. Catches a reason that names the wrong field, drops the
    MAC, or is reworded where a person reads it in the log."""
    var mac = recorded()
    _says(
        Ignored.malformed(DhcpError.truncated(3)),
        "the packet is truncated: 3 bytes, fewer than the 240 of the header and the magic cookie",
    )
    _says(
        Ignored.malformed(DhcpError.oversized(MAX_PACKET + 1)),
        "the packet is oversized: 1473 bytes, more than 1472",
    )
    _says(Ignored.malformed(DhcpError.no_cookie()), "the packet has no DHCP magic cookie")
    _says(
        Ignored.malformed(DhcpError.not_ethernet(6, 6)),
        "the hardware address is not Ethernet: htype 6, hlen 6",
    )
    _says(Ignored.malformed(DhcpError.option_truncated(60)), "option 60 runs past the end of the packet")
    _says(
        Ignored.malformed(DhcpError.bad_option(93, 3)),
        "option 93 has 3 bytes, which its definition does not allow",
    )
    _says(Ignored.malformed(DhcpError.no_message_type()), "the packet has no DHCP message type (option 53)")
    _says(Ignored.not_request(mac), "a BOOTREPLY from 0c:c4:7a:1f:ab:02, not a client's request")
    _says(
        Ignored.not_answered(mac, MessageType.REQUEST, Port.DHCP, Mode.PROXY),
        "a DHCPREQUEST from 0c:c4:7a:1f:ab:02 on the DHCP port is not answered in proxy mode",
    )
    _says(
        Ignored.not_answered(mac, MessageType.DISCOVER, Port.PROXY_DHCP, Mode.ROUTER),
        "a DHCPDISCOVER from 0c:c4:7a:1f:ab:02 on the proxyDHCP port is not answered in router mode",
    )
    _says(
        Ignored.not_answered(mac, MessageType.other(8), Port.DHCP, Mode.PROXY),
        "a DHCP message type 8 from 0c:c4:7a:1f:ab:02 on the DHCP port is not answered in proxy mode",
    )
    _says(
        Ignored.relayed(mac, Ipv4.of(198, 51, 100, 1)),
        "a packet from 0c:c4:7a:1f:ab:02 forwarded by the relay 198.51.100.1",
    )
    _says(Ignored.not_network_boot(mac), "0c:c4:7a:1f:ab:02 is not a network-boot client")
    _says(Ignored.not_in_answer_set(mac), "0c:c4:7a:1f:ab:02 is not in the answer set")
    _says(Ignored.no_platform(mac), "0c:c4:7a:1f:ab:02 states no architecture and its record no platform")
    _says(
        Ignored.unsupported_arch(mac, ClientArch.new(0)),
        "0c:c4:7a:1f:ab:02 states the architecture 0, which is not installed",
    )
    _says(
        Ignored.platform_disagrees(mac, Platform.LINUX_ARM64, Platform.LINUX_X86_64),
        "the record of 0c:c4:7a:1f:ab:02 is linux-arm64, and its firmware states linux-x86_64",
    )
    _says(
        Ignored.no_boot_set(mac, Platform.LINUX_ARM64),
        "0c:c4:7a:1f:ab:02 is linux-arm64, which has no boot set",
    )
    _says(
        Ignored.other_server(mac, router()),
        "the request of 0c:c4:7a:1f:ab:02 names the server 192.0.2.1",
    )
    _says(Ignored.no_address(mac), "the request of 0c:c4:7a:1f:ab:02 names no address")
    assert_equal(String(MessageType.OFFER), "DHCPOFFER")
    assert_equal(String(MessageType.ACK), "DHCPACK")


def test_each_tftp_reason_reads_as_logged() raises:
    """Proves each reason a TFTP request is refused reads, by exact equality, as the text `serve` logs, the quoted names
    in the Rust `{:?}` form. Catches a reason that drops the name or the MAC it is about, quotes it wrongly, or is reworded
    where a person reads it in the log."""
    var mac = recorded()
    _refused_says(Refused.malformed(TftpError.truncated(1)), "the packet is truncated: 1 bytes")
    _refused_says(
        Refused.malformed(TftpError.oversized(513)), "the request is oversized: 513 bytes, more than 512"
    )
    _refused_says(Refused.malformed(TftpError.not_request(4)), "opcode 4 is not a request")
    _refused_says(
        Refused.malformed(TftpError.unterminated()), "a field of the request has no terminating NUL"
    )
    _refused_says(Refused.malformed(TftpError.not_text()), "a field of the request is not printable ASCII")
    _refused_says(
        Refused.malformed(TftpError.no_value("blksize")), 'the option "blksize" has no value'
    )
    _refused_says(
        Refused.malformed(TftpError.duplicate_option("tsize")), 'the option "tsize" is named twice'
    )
    _refused_says(Refused.write_request("grub/grub.cfg"), 'a write request for "grub/grub.cfg"')
    _refused_says(Refused.bad_mode("netascii"), 'the mode "netascii": only octet is served')
    _refused_says(
        Refused.unsafe_name("../etc/passwd"),
        'the name "../etc/passwd" is not a relative path of plain components',
    )
    _refused_says(Refused.unknown("/etc/passwd"), '"/etc/passwd" is not served')
    _refused_says(Refused.no_lease(), "hostkeeper/boot.efi from an address with no lease")
    _refused_says(
        Refused.no_platform(mac),
        "hostkeeper/boot.efi for 0c:c4:7a:1f:ab:02, which stated no architecture and has no record platform",
    )
    _refused_says(
        Refused.unsupported_arch(mac, ClientArch.new(10)),
        "hostkeeper/boot.efi for 0c:c4:7a:1f:ab:02, whose architecture 10 is not installed",
    )
    _refused_says(
        Refused.no_boot_set(mac, Platform.LINUX_X86_64),
        "hostkeeper/boot.efi for 0c:c4:7a:1f:ab:02, which is linux-x86_64, with no boot set",
    )
    _refused_says(Refused.too_large(33_553_920, 512), "33553920 bytes need more than 65535 blocks of 512")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
