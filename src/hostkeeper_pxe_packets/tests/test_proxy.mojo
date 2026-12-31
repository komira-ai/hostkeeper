# =============================================================================
# test_proxy.mojo -- proxy mode: who gets an offer or an ACK, and what it says.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/proxy.rs (the_offer_to_a_pxe_client_is_exactly_the_proxy_offer,
# each_architecture_gets_the_shim_of_its_platform_in_each_class, a_bare_or_split_vendor_class_is_a_network_boot_client,
# the_first_value_of_option_93_is_the_architecture, option_97_is_echoed_only_when_sent,
# a_request_to_4011_in_the_set_gets_an_ack_with_the_offer_boot_file, a_request_to_4011_for_a_mac_not_in_the_set_gets_nothing,
# a_request_to_4011_naming_another_server_gets_nothing, nothing_is_sent_for_a_packet_the_design_does_not_answer,
# a_client_with_no_option_93_takes_its_record_platform, each_packet_is_answered_from_the_set_passed_with_it). The 300-byte
# offer of the first test is the packet golden, written out byte for byte as the Rust test writes it; the twenty-three
# refusals of `nothing_is_sent...` are the Rust table in its order. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import BootSets, ClientArch
from hostkeeper_pxe_packets.dhcp import Ignored, Mode, Outcome, Port, ReplyTo
from hostkeeper_pxe_packets.dhcp_packet import BootClass, DhcpError, MessageType, Packet
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac_map import AnswerSet
from hostkeeper_pxe_packets.testkit import (
    HTTP_PORT,
    INFORM,
    RELEASE,
    REQUEST,
    DhcpClient,
    answers,
    assert_bytes,
    both_sets,
    enrolled,
    http_class,
    offered,
    proxy,
    pxe_class,
    recorded,
    reply_of,
    reply_options,
    router,
    server,
    service,
    slice_of,
    text,
    zeros,
    bs,
)

comptime X86_SHIM = "hostkeeper/shimx64.efi"
comptime ARM_SHIM = "hostkeeper/shimaa64.efi"


def _x86() -> Optional[Platform]:
    return Optional[Platform](Platform.LINUX_X86_64)


def _arm() -> Optional[Platform]:
    return Optional[Platform](Platform.LINUX_ARM64)


def _none() -> Optional[Platform]:
    return Optional[Platform]()


def test_the_offer_to_a_pxe_client_is_exactly_the_proxy_offer() raises:
    """Proves the offer to a PXE client of architecture 7 is, byte for byte, a BOOTREPLY with the client's xid, flags and
    chaddr, no address, this server as `siaddr`, the shim in the `file` field, then options 53 (offer), 54, 60
    (`PXEClient`), 43 (discovery control 8) and 67, padded to 300 bytes, broadcast. Catches a proxy that hands out an
    address and fights the router, and one whose offer a firmware would not take for a proxy offer."""
    var discover = DhcpClient.discover(recorded(), pxe_class(), 7)
    var offer = reply_of(proxy(Port.DHCP, discover, answers(_x86())))
    var want = bs(2, 1, 6, 0, 0xDE, 0xAD, 0xBE, 0xEF, 0, 0, 0x80, 0)
    want.extend(zeros(4))  # ciaddr
    want.extend(zeros(4))  # yiaddr: no address
    want.extend(server().octets())  # siaddr
    want.extend(zeros(4))  # giaddr
    want.extend(recorded().octets())
    want.extend(zeros(10))
    want.extend(zeros(64))  # sname
    var file = text(X86_SHIM)
    file.resize(128, UInt8(0))
    want.extend(file.copy())
    want.extend(bs(99, 130, 83, 99))
    want.extend(bs(53, 1, 2))
    want.extend(bs(54, 4))
    want.extend(server().octets())
    want.extend(bs(60, 9))
    want.extend(text("PXEClient"))
    want.extend(bs(43, 4, 6, 1, 8, 255))
    want.extend(bs(67, 22))
    want.extend(text(X86_SHIM))
    want.append(255)
    want.resize(300, UInt8(0))
    assert_equal(len(offer.bytes), 300)
    assert_bytes(offer.bytes, want, "the offer")
    assert_equal(offer.to, ReplyTo.BROADCAST)
    assert_equal(offer.mac, recorded())
    assert_equal(offer.platform, Platform.LINUX_X86_64)
    assert_equal(offer.boot_file, X86_SHIM)


def test_each_architecture_gets_the_shim_of_its_platform_in_each_class() raises:
    """Proves architectures 7, 9 and 16 get the x86-64 shim and 11 and 19 the arm64 shim, as a TFTP name for `PXEClient`
    and an `http://` URL for `HTTPClient`, and each offer gives no address, reads back as an offer from this server, and
    echoes the class name, discovery control and boot file in its options. Catches an arm64 machine sent the x86-64 shim,
    and an HTTP boot client sent a TFTP name."""
    var archs = bs(7, 9, 16, 11, 19)
    for index in range(5):
        var arch = Int(archs[index])
        var platform = Platform.LINUX_X86_64
        var shim = String(X86_SHIM)
        if arch == 11 or arch == 19:
            platform = Platform.LINUX_ARM64
            shim = String(ARM_SHIM)
        for class_index in range(2):
            var vendor = pxe_class()
            var name = String("PXEClient")
            var boot_file = shim.copy()
            if class_index == 1:
                vendor = http_class()
                name = String("HTTPClient")
                boot_file = "http://192.0.2.10:" + String(HTTP_PORT) + "/" + shim
            var discover = DhcpClient.discover(recorded(), vendor, arch)
            var offer = reply_of(proxy(Port.DHCP, discover, answers(_none())))
            assert_equal(offer.platform, platform, "arch " + String(arch))
            assert_equal(offer.boot_file, boot_file, "arch " + String(arch))
            assert_bytes(slice_of(offer.bytes, 16, 20), zeros(4), "yiaddr, arch " + String(arch))
            var read = Packet.parse(offer.bytes)
            assert_false(read.is_request())
            assert_equal(read.message_type(), MessageType.OFFER)
            assert_equal(read.server_id().value(), server())
            var options = reply_options(offer.bytes)
            assert_true(options.contains(60, text(name)), name)
            assert_true(options.contains(43, bs(6, 1, 8, 255)), name)
            assert_true(options.contains(67, text(boot_file)), boot_file)


def test_a_bare_or_split_vendor_class_is_a_network_boot_client() raises:
    """Proves a vendor class that is the bare class name counts, and so does one split over two option 60 parts (RFC
    3396). Catches a client that sends `HTTPClient` with no suffix refused, and a split class read as two classes."""
    var bare = DhcpClient.discover(recorded(), text("HTTPClient"), 19)
    var offer = reply_of(proxy(Port.DHCP, bare, answers(_none())))
    assert_equal(offer.boot_file, "http://192.0.2.10:" + String(HTTP_PORT) + "/" + String(ARM_SHIM))
    var split = (
        DhcpClient(1, recorded()).plus(60, text("PXECli")).plus(93, bs(0, 9)).plus(60, text("ent:Arch:00009"))
    )
    offer = reply_of(proxy(Port.DHCP, split, answers(_none())))
    assert_equal(offer.boot_file, X86_SHIM)
    var read = Packet.parse(split.bytes())
    assert_equal(read.boot_class().value(), BootClass.PXE)


def test_the_first_value_of_option_93_is_the_architecture() raises:
    """Proves with several values in option 93 the first is the client's architecture. Catches the last value, or the
    second, taken for it."""
    var discover = DhcpClient(1, recorded()).plus(60, pxe_class()).plus(93, bs(0, 11, 0, 7))
    var offer = reply_of(proxy(Port.DHCP, discover, answers(_none())))
    assert_equal(offer.boot_file, ARM_SHIM)
    var read = Packet.parse(discover.bytes())
    assert_equal(read.arch().value(), ClientArch.ARM64_UEFI)


def test_option_97_is_echoed_only_when_sent() raises:
    """Proves the client's machine identifier (option 97) is echoed when it sent one, and absent when it did not. Catches an
    identifier invented for a client that sent none, and one dropped from the offer of a client that did."""
    var uuid = bs(0)
    for value in range(1, 17):
        uuid.append(UInt8(value))
    var with_uuid = DhcpClient.discover(recorded(), pxe_class(), 7).plus(97, uuid)
    var offer = reply_of(proxy(Port.DHCP, with_uuid, answers(_none())))
    assert_true(reply_options(offer.bytes).contains(97, uuid))
    var without = DhcpClient.discover(recorded(), pxe_class(), 7)
    offer = reply_of(proxy(Port.DHCP, without, answers(_none())))
    assert_false(reply_options(offer.bytes).has(97))


def test_a_request_to_4011_in_the_set_gets_an_ack_with_the_offer_boot_file() raises:
    """Proves a REQUEST on UDP 4011 for a MAC in the set gets an ACK with the same boot file as the offer, its `ciaddr`
    echoed, no address, its flags echoed, sent back to its sender, both with option 54 naming this server and with no
    option 54. Catches an ACK that names another boot file than the offer, or is sent to the broadcast address."""
    for class_index in range(2):
        var vendor = pxe_class()
        if class_index == 1:
            vendor = http_class()
        var aset = answers(_arm())
        var offer = reply_of(proxy(Port.DHCP, DhcpClient.discover(recorded(), vendor, 11), aset))
        for request_index in range(2):
            var request = DhcpClient.proxy_request(recorded(), vendor, 11)
            if request_index == 1:
                request = request.plus(54, server().octets())
            var ack = reply_of(proxy(Port.PROXY_DHCP, request, aset))
            assert_equal(ack.boot_file, offer.boot_file)
            assert_equal(ack.to, ReplyTo.SENDER)
            assert_bytes(slice_of(ack.bytes, 12, 16), bs(192, 0, 2, 77), "ciaddr echoed")
            assert_bytes(slice_of(ack.bytes, 16, 20), zeros(4), "yiaddr")
            assert_bytes(slice_of(ack.bytes, 10, 12), bs(0, 0), "flags echoed")
            var read = Packet.parse(ack.bytes)
            assert_equal(read.message_type(), MessageType.ACK)
            var options = reply_options(ack.bytes)
            assert_true(options.contains(67, text(offer.boot_file)))


def test_a_request_to_4011_for_a_mac_not_in_the_set_gets_nothing() raises:
    """Proves a REQUEST on UDP 4011 for a MAC not in the answer set gets nothing, with the reason. Catches an ACK sent to
    a host that is enrolled."""
    var request = DhcpClient.proxy_request(enrolled(), pxe_class(), 7)
    assert_equal(
        proxy(Port.PROXY_DHCP, request, answers(_none())),
        Outcome.of_ignored(Ignored.not_in_answer_set(enrolled())),
    )


def test_a_request_to_4011_naming_another_server_gets_nothing() raises:
    """Proves a REQUEST on UDP 4011 whose option 54 names another server gets nothing, with the reason. Catches an ACK
    sent for a request the client made to the router."""
    var request = DhcpClient.proxy_request(recorded(), pxe_class(), 7).plus(54, router().octets())
    assert_equal(
        proxy(Port.PROXY_DHCP, request, answers(_none())),
        Outcome.of_ignored(Ignored.other_server(recorded(), router())),
    )


struct _Case(Copyable, Movable):
    var what: String
    var port: Port
    var packet: DhcpClient
    var aset: AnswerSet
    var boot: BootSets
    var want: Ignored

    def __init__(
        out self,
        what: String,
        port: Port,
        var packet: DhcpClient,
        var aset: AnswerSet,
        var boot: BootSets,
        var want: Ignored,
    ):
        self.what = what.copy()
        self.port = port
        self.packet = packet^
        self.aset = aset^
        self.boot = boot^
        self.want = want^


def _arm_only() raises -> BootSets:
    var platforms = List[Platform]()
    platforms.append(Platform.LINUX_ARM64)
    return BootSets.new(platforms)


def _disc(arch: Int) -> DhcpClient:
    return DhcpClient.discover(recorded(), pxe_class(), arch)


def test_nothing_is_sent_for_a_packet_the_design_does_not_answer() raises:
    """Proves a packet the design gives no offer gets none, with its reason: a MAC not in the set, an ordinary client, a
    BIOS or 32-bit ARM client, a platform with no boot set, a record typed with the wrong platform, a relayed packet, a
    BOOTREPLY, and each message type or port that proxy mode does not answer. Catches an install offered to an enrolled
    host, an ordinary client or the installer's own DHCP, a BIOS or 32-bit ARM client, a platform with no boot set, a
    record typed with the wrong platform, and a relayed packet answered on the wrong segment."""
    var relay = Ipv4.of(198, 51, 100, 1)
    var relayed = _disc(7)
    relayed.giaddr = relay
    var reply_op = _disc(7)
    reply_op.op = 2
    var cases = List[_Case]()
    cases.append(
        _Case(
            "a MAC not in the set",
            Port.DHCP,
            DhcpClient.discover(enrolled(), pxe_class(), 7),
            answers(_x86()),
            both_sets(),
            Ignored.not_in_answer_set(enrolled()),
        )
    )
    cases.append(
        _Case(
            "the empty answer set",
            Port.DHCP,
            _disc(7),
            AnswerSet(),
            both_sets(),
            Ignored.not_in_answer_set(recorded()),
        )
    )
    cases.append(
        _Case(
            "no vendor class",
            Port.DHCP,
            _disc(7).without(60),
            answers(_x86()),
            both_sets(),
            Ignored.not_network_boot(recorded()),
        )
    )
    cases.append(
        _Case(
            "an ordinary client's vendor class",
            Port.DHCP,
            _disc(7).without(60).plus(60, text("MSFT 5.0")),
            answers(_x86()),
            both_sets(),
            Ignored.not_network_boot(recorded()),
        )
    )
    cases.append(
        _Case(
            "a class name with more letters",
            Port.DHCP,
            _disc(7).without(60).plus(60, text("PXEClientX")),
            answers(_x86()),
            both_sets(),
            Ignored.not_network_boot(recorded()),
        )
    )
    cases.append(
        _Case(
            "a class name in another case",
            Port.DHCP,
            _disc(7).without(60).plus(60, text("pxeclient")),
            answers(_x86()),
            both_sets(),
            Ignored.not_network_boot(recorded()),
        )
    )
    cases.append(
        _Case(
            "architecture 0, legacy BIOS",
            Port.DHCP,
            _disc(0),
            answers(_none()),
            both_sets(),
            Ignored.unsupported_arch(recorded(), ClientArch.new(0)),
        )
    )
    cases.append(
        _Case(
            "architecture 10, 32-bit ARM UEFI",
            Port.DHCP,
            _disc(10),
            answers(_none()),
            both_sets(),
            Ignored.unsupported_arch(recorded(), ClientArch.new(10)),
        )
    )
    cases.append(
        _Case(
            "an unlisted architecture",
            Port.DHCP,
            _disc(0xFFFF),
            answers(_x86()),
            both_sets(),
            Ignored.unsupported_arch(recorded(), ClientArch.new(0xFFFF)),
        )
    )
    cases.append(
        _Case(
            "an architecture with no boot set",
            Port.DHCP,
            _disc(9),
            answers(_none()),
            _arm_only(),
            Ignored.no_boot_set(recorded(), Platform.LINUX_X86_64),
        )
    )
    cases.append(
        _Case(
            "a record platform with no boot set, no option 93",
            Port.DHCP,
            _disc(9).without(93),
            answers(_x86()),
            _arm_only(),
            Ignored.no_boot_set(recorded(), Platform.LINUX_X86_64),
        )
    )
    cases.append(
        _Case(
            "a record whose platform disagrees",
            Port.DHCP,
            _disc(7),
            answers(_arm()),
            both_sets(),
            Ignored.platform_disagrees(recorded(), Platform.LINUX_ARM64, Platform.LINUX_X86_64),
        )
    )
    cases.append(
        _Case(
            "a Mac's record platform",
            Port.DHCP,
            _disc(19),
            answers(Optional[Platform](Platform.DARWIN_ARM64)),
            both_sets(),
            Ignored.platform_disagrees(recorded(), Platform.DARWIN_ARM64, Platform.LINUX_ARM64),
        )
    )
    cases.append(
        _Case(
            "no architecture and no record platform",
            Port.DHCP,
            _disc(7).without(93),
            answers(_none()),
            both_sets(),
            Ignored.no_platform(recorded()),
        )
    )
    cases.append(
        _Case(
            "a relayed DISCOVER",
            Port.DHCP,
            relayed^,
            answers(_x86()),
            both_sets(),
            Ignored.relayed(recorded(), relay),
        )
    )
    cases.append(
        _Case(
            "a BOOTREPLY",
            Port.DHCP,
            reply_op^,
            answers(_x86()),
            both_sets(),
            Ignored.not_request(recorded()),
        )
    )
    cases.append(
        _Case(
            "a REQUEST on the DHCP port",
            Port.DHCP,
            DhcpClient.proxy_request(recorded(), pxe_class(), 7),
            answers(_x86()),
            both_sets(),
            Ignored.not_answered(recorded(), MessageType.REQUEST, Port.DHCP, Mode.PROXY),
        )
    )
    cases.append(
        _Case(
            "a DISCOVER on the proxyDHCP port",
            Port.PROXY_DHCP,
            _disc(7),
            answers(_x86()),
            both_sets(),
            Ignored.not_answered(recorded(), MessageType.DISCOVER, Port.PROXY_DHCP, Mode.PROXY),
        )
    )
    cases.append(
        _Case(
            "an INFORM",
            Port.DHCP,
            DhcpClient(INFORM, recorded()).plus(60, pxe_class()),
            answers(_x86()),
            both_sets(),
            Ignored.not_answered(recorded(), MessageType.other(INFORM), Port.DHCP, Mode.PROXY),
        )
    )
    cases.append(
        _Case(
            "a RELEASE on the proxyDHCP port",
            Port.PROXY_DHCP,
            DhcpClient(RELEASE, recorded()).plus(60, pxe_class()),
            answers(_x86()),
            both_sets(),
            Ignored.not_answered(recorded(), MessageType.other(RELEASE), Port.PROXY_DHCP, Mode.PROXY),
        )
    )
    cases.append(
        _Case(
            "a REQUEST to 4011 whose platform disagrees",
            Port.PROXY_DHCP,
            DhcpClient.proxy_request(recorded(), pxe_class(), 11),
            answers(_x86()),
            both_sets(),
            Ignored.platform_disagrees(recorded(), Platform.LINUX_X86_64, Platform.LINUX_ARM64),
        )
    )
    cases.append(
        _Case(
            "a packet with no message type (BOOTP)",
            Port.DHCP,
            DhcpClient(REQUEST, recorded()).without(53),
            answers(_x86()),
            both_sets(),
            Ignored.malformed(DhcpError.no_message_type()),
        )
    )
    assert_equal(len(cases), 22)
    for i in range(len(cases)):
        var dhcp = service(Mode.PROXY)
        var got = dhcp.on_packet(cases[i].port, cases[i].packet.bytes(), cases[i].aset, cases[i].boot)
        assert_equal(got, Outcome.of_ignored(cases[i].want.copy()), cases[i].what)


def test_a_client_with_no_option_93_takes_its_record_platform() raises:
    """Proves a client that states no architecture is placed by its record's platform. Catches a record's platform ignored
    where the firmware states nothing."""
    var discover = DhcpClient.discover(recorded(), pxe_class(), 7).without(93)
    var offer = reply_of(proxy(Port.DHCP, discover, answers(_arm())))
    assert_equal(offer.platform, Platform.LINUX_ARM64)
    assert_equal(offer.boot_file, ARM_SHIM)


def test_each_packet_is_answered_from_the_set_passed_with_it() raises:
    """Proves the answer set is the one passed with each packet: a MAC answered once is not answered when the next set
    leaves it out, and the run keeps no set of its own and learns nothing in proxy mode. Catches a service that remembers
    the sets it was given."""
    var dhcp = service(Mode.PROXY)
    var discover = DhcpClient.discover(recorded(), pxe_class(), 7).bytes()
    var first = dhcp.on_packet(Port.DHCP, discover, answers(_none()), both_sets())
    assert_true(first.kind == Outcome.REPLY, String(first))
    var next = dhcp.on_packet(Port.DHCP, discover, AnswerSet(), both_sets())
    assert_equal(next, Outcome.of_ignored(Ignored.not_in_answer_set(recorded())))
    assert_false(Bool(dhcp.lease(offered())), "proxy mode learns nothing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
