# =============================================================================
# test_shapes.mojo -- the values of the package: the text helpers, the address types, the maps, the splitting of a long option,
# and how each type writes itself when an assertion fails.
# =============================================================================
#
# New in the Mojo port: the Rust crate gets its `Display` and `Debug` from derives, its maps from `BTreeMap`, and its
# addresses from `std::net`, so none has a Rust test of its own; here each is held on its own. No file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Platform

from hostkeeper_pxe_packets._fmt import debug_str, eq_ignore_ascii_case, hex2, lower_ascii
from hostkeeper_pxe_packets.arch import ClientArch, LoaderNames, same_arch, same_platform
from hostkeeper_pxe_packets.dhcp import Ignored, Mode, Outcome, Port, Reply, ReplyTo, Server
from hostkeeper_pxe_packets.dhcp_learn import MAX_LEARNED, Bounded, Lease
from hostkeeper_pxe_packets.dhcp_packet import BootClass, MessageType, Packet, put
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.mac_map import AnswerSet, MacMap
from hostkeeper_pxe_packets.testkit import (
    DhcpClient,
    answers,
    assert_bytes,
    bs,
    both_sets,
    enrolled,
    offered,
    proxy,
    pxe_class,
    recorded,
    reply_of,
    reply_options,
    router,
    server,
    text,
)
from hostkeeper_pxe_packets.tftp import FileSet, Target, TftpRead, clean
from hostkeeper_pxe_packets.tftp_packet import ClientPacket, ErrorCode, TftpOptions, decimal, oack, same_int
from hostkeeper_pxe_packets.tftp_refused import Refused
from hostkeeper_pxe_packets.tftp_transfer import Aborted, TftpSend, TransferStep


def test_the_text_helpers_write_what_rust_writes() raises:
    """Proves a byte is two lower-case hex digits, a string is quoted as Rust's `{:?}` writes it (the controls, the quote and
    the backslash escaped, other text kept), and the ASCII case of a name folds only the letters. Catches a MAC digit
    written in capitals and a quoted name that lets a control character into a log line."""
    assert_equal(hex2(0), "00")
    assert_equal(hex2(171), "ab")
    assert_equal(hex2(255), "ff")
    var raw = "a" + chr(34) + "b" + chr(92) + chr(10) + chr(13) + chr(9) + chr(0) + chr(1) + chr(0x7F) + chr(0x9F) + chr(0xE9)
    assert_equal(debug_str(raw), '"a\\"b\\\\\\n\\r\\t\\0\\u{1}\\u{7f}\\u{9f}' + chr(0xE9) + '"')
    assert_equal(debug_str(String()), '""')
    assert_equal(lower_ascii("BlkSize+1" + chr(0xC9)), "blksize+1" + chr(0xC9))
    assert_true(eq_ignore_ascii_case("OCTET", "octet"))
    assert_false(eq_ignore_ascii_case("octet", "oct"))
    assert_false(eq_ignore_ascii_case("netascii", "octet"))


def test_an_address_is_four_octets_in_order() raises:
    """Proves an IPv4 address is four octets in order, written in dotted decimal, ordered octet by octet, and read back from
    four bytes of a packet. Catches octets in the wrong order and an address `0.0.0.0` that is not unspecified."""
    var address = Ipv4.of(192, 0, 2, 10)
    assert_bytes(address.octets(), bs(192, 0, 2, 10), "the octets")
    assert_equal(String(address), "192.0.2.10")
    assert_equal(address.value(), 3221225994)
    assert_true(Ipv4.of(192, 0, 2, 9) < address)
    assert_false(address < Ipv4.of(192, 0, 2, 9))
    assert_true(address != Ipv4.of(192, 0, 2, 11))
    assert_true(address == Ipv4(3221225994))
    assert_true(Ipv4.unspecified().is_unspecified())
    assert_false(address.is_unspecified())
    assert_equal(Ipv4.at(bs(9, 192, 0, 2, 10, 9), 1), address)


def test_a_mac_is_six_octets_in_order() raises:
    """Proves a MAC reads back from six bytes of a packet, orders octet by octet, and is distinct from its neighbour.
    Catches MACs compared in the wrong byte order, which would break the order of a map keyed by them."""
    var mac = Mac.of(0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x02)
    assert_equal(Mac.at(bs(1, 0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x02, 9), 1), mac)
    assert_true(mac < enrolled())
    assert_false(enrolled() < mac)
    assert_true(mac != enrolled())
    assert_true(Mac.of(0, 255, 255, 255, 255, 255) < Mac.of(1, 0, 0, 0, 0, 0))
    assert_true(mac.key() < enrolled().key())


def test_a_map_by_mac_keeps_its_keys_in_order() raises:
    """Proves a map by MAC finds each value however the keys were put, keeps one value for a key put twice, and says
    which MACs it does not hold. Catches a lookup that misses a key put out of order, and a duplicate key."""
    var records = MacMap[Platform]()
    assert_equal(len(records), 0)
    records.put(enrolled(), Platform.LINUX_ARM64)
    records.put(recorded(), Platform.LINUX_X86_64)
    records.put(Mac.of(0, 0, 0, 0, 0, 1), Platform.DARWIN_ARM64)
    records.put(recorded(), Platform.LINUX_ARM64)
    assert_equal(len(records), 3)
    assert_true(records.contains(recorded()))
    assert_false(records.contains(Mac.of(9, 9, 9, 9, 9, 9)))
    assert_equal(records.get(recorded()).value(), Platform.LINUX_ARM64)
    assert_equal(records.get(enrolled()).value(), Platform.LINUX_ARM64)
    assert_equal(records.get(Mac.of(0, 0, 0, 0, 0, 1)).value(), Platform.DARWIN_ARM64)
    assert_false(Bool(records.get(Mac.of(9, 9, 9, 9, 9, 9))))
    var aset = answers(Optional[Platform]())
    assert_true(aset.contains(recorded()))
    assert_equal(len(aset), 1)
    assert_equal(len(AnswerSet()), 0)


def test_a_bounded_map_drops_the_entry_inserted_longest_ago() raises:
    """Proves a bounded map holds at most `MAX_LEARNED` entries, drops the one inserted longest ago, and counts an entry
    inserted again as new. Catches an unbounded map and one that drops the entry with the lowest key."""
    var bounded = Bounded[Int]()
    for n in range(MAX_LEARNED):
        bounded.insert(n, n * 2)
    assert_equal(len(bounded), MAX_LEARNED)
    bounded.insert(MAX_LEARNED, 7)
    assert_equal(len(bounded), MAX_LEARNED)
    assert_false(Bool(bounded.get(0)))
    assert_equal(bounded.get(1).value(), 2)
    bounded.insert(1, 99)
    bounded.insert(MAX_LEARNED + 1, 5)
    assert_equal(len(bounded), MAX_LEARNED)
    assert_equal(bounded.get(1).value(), 99)
    assert_false(Bool(bounded.get(2)))
    assert_equal(bounded.get(MAX_LEARNED).value(), 7)


def test_a_long_option_is_split_in_parts_of_255_bytes() raises:
    """Proves an option of more than 255 bytes is written as several options of at most 255 bytes each (RFC 3396), and an
    empty value writes none. Catches a length byte that wraps, which a long boot-file URL would hit."""
    var out = List[UInt8]()
    put(out, 67, List[UInt8](length=300, fill=1))
    assert_equal(len(out), 304)
    assert_equal(Int(out[0]), 67)
    assert_equal(Int(out[1]), 255)
    assert_equal(Int(out[257]), 67)
    assert_equal(Int(out[258]), 45)
    put(out, 67, List[UInt8]())
    assert_equal(len(out), 304)
    put(out, 54, bs(192, 0, 2, 10))
    var tail = List[UInt8]()
    for i in range(304, len(out)):
        tail.append(out[i])
    assert_bytes(tail, bs(54, 4, 192, 0, 2, 10), "a short option")


def test_a_packet_reads_the_options_a_client_sends() raises:
    """Proves a read packet gives back the options a selecting REQUEST sends (the requested address, the server
    identifier, the relay and the message type), the class of each vendor class name, and the two forms of a reply it
    writes. Catches a vendor class that is matched too loosely or too strictly."""
    var packet = Packet.parse(DhcpClient.selecting(recorded()).bytes())
    assert_true(packet.is_request())
    assert_equal(packet.mac(), recorded())
    assert_equal(packet.message_type(), MessageType.REQUEST)
    assert_equal(packet.requested_address().value(), offered())
    assert_equal(packet.server_id().value(), router())
    assert_true(packet.relay().is_unspecified())
    assert_false(Bool(packet.arch()))
    assert_false(Bool(packet.boot_class()))
    assert_equal(BootClass.of(text("PXEClient")).value(), BootClass.PXE)
    assert_equal(BootClass.of(text("PXEClient:Arch")).value(), BootClass.PXE)
    assert_equal(BootClass.of(text("HTTPClient:x")).value(), BootClass.HTTP)
    assert_false(Bool(BootClass.of(text("PXECli"))))
    assert_false(Bool(BootClass.of(text("PXEClient-"))))
    assert_false(Bool(BootClass.of(List[UInt8]())))
    assert_equal(String(BootClass.PXE), "PXEClient")
    assert_equal(String(BootClass.HTTP), "HTTPClient")
    assert_equal(String(MessageType.DISCOVER), "DHCPDISCOVER")
    assert_equal(String(MessageType.REQUEST), "DHCPREQUEST")
    assert_equal(String(MessageType.other(4)), "DHCP message type 4")
    assert_true(MessageType.from_byte(3) == MessageType.REQUEST)
    assert_true(MessageType.REQUEST != MessageType.ACK)


def test_a_boot_file_longer_than_255_bytes_is_split_in_the_offer() raises:
    """Proves a boot file URL longer than 255 bytes is written in the `file` field cut to 127 bytes and in option 67 in
    parts, so the offer is longer than 300 bytes. Catches an offer that cuts the URL, or one that wraps the length."""
    var discover = DhcpClient(1, recorded()).plus(60, text("HTTPClient")).plus(93, bs(0, 16))
    var packet = Packet.parse(discover.bytes())
    var long_name = String()
    for _ in range(300):
        long_name += "u"
    var bytes = packet.reply(MessageType.OFFER, server(), BootClass.HTTP, long_name)
    assert_true(len(bytes) > 300)
    var options = reply_options(bytes)
    var count = len(options.codes)
    assert_equal(options.codes[count - 1], 67)
    assert_equal(len(options.values[count - 1]) + len(options.values[count - 2]), 300)
    assert_equal(Int(bytes[108 + 126]), 117)
    assert_equal(Int(bytes[108 + 127]), 0)


def test_each_type_writes_itself_for_a_failed_assertion() raises:
    """Proves the types of the package that the Rust crate prints with a derive write a readable form of each of their
    variants. Catches an assertion failure that says nothing of what differed."""
    assert_equal(String(Mode.PROXY), "proxy")
    assert_equal(String(Mode.ROUTER), "router")
    assert_equal(String(Port.DHCP), "DHCP")
    assert_equal(String(Port.PROXY_DHCP), "proxyDHCP")
    assert_equal(String(ReplyTo.BROADCAST), "Broadcast")
    assert_equal(String(ReplyTo.SENDER), "Sender")
    assert_true(Mode.PROXY != Mode.ROUTER)
    assert_true(Port.DHCP != Port.PROXY_DHCP)
    assert_true(ReplyTo.BROADCAST != ReplyTo.SENDER)
    assert_equal(String(Server(server(), 8080)), "192.0.2.10:8080")
    assert_true(Server(server(), 8080) != Server(server(), 8081))
    var lease = Lease(offered(), recorded(), Optional[ClientArch](ClientArch.ARM64_UEFI))
    assert_equal(String(lease), "Lease { address: 192.0.2.77, mac: 0c:c4:7a:1f:ab:02, arch: ClientArch(11) }")
    var bare = Lease(offered(), recorded(), Optional[ClientArch]())
    assert_equal(String(bare), "Lease { address: 192.0.2.77, mac: 0c:c4:7a:1f:ab:02, arch: None }")
    assert_true(lease != bare)
    var reply = Reply(recorded(), Platform.LINUX_X86_64, "shim", bs(1, 2, 3), ReplyTo.BROADCAST)
    assert_equal(
        String(reply),
        "Reply { mac: 0c:c4:7a:1f:ab:02, platform: linux-x86_64, boot_file: shim, bytes: 3 bytes, to: Broadcast }",
    )
    assert_true(reply != Reply(recorded(), Platform.LINUX_X86_64, "shim", bs(1, 2, 4), ReplyTo.BROADCAST))
    assert_true(reply != Reply(recorded(), Platform.LINUX_X86_64, "shim", bs(1, 2), ReplyTo.BROADCAST))
    assert_true(reply != Reply(recorded(), Platform.LINUX_ARM64, "shim", bs(1, 2, 3), ReplyTo.BROADCAST))
    assert_equal(String(Outcome.of_reply(reply.copy())), "Reply(" + String(reply) + ")")
    assert_equal(
        String(Outcome.discover(recorded(), Optional[ClientArch](ClientArch.new(9)))),
        "Discover { mac: 0c:c4:7a:1f:ab:02, arch: ClientArch(9) }",
    )
    assert_equal(
        String(Outcome.discover(recorded(), Optional[ClientArch]())), "Discover { mac: 0c:c4:7a:1f:ab:02, arch: None }"
    )
    assert_equal(String(Outcome.of_lease(bare.copy())), "Lease(" + String(bare) + ")")
    assert_equal(
        String(Outcome.of_ignored(Ignored.no_address(recorded()))),
        "Ignored(the request of 0c:c4:7a:1f:ab:02 names no address)",
    )
    assert_true(Outcome.discover(recorded(), Optional[ClientArch]()) != Outcome.discover(enrolled(), Optional[ClientArch]()))
    assert_equal(String(LoaderNames.of(Platform.LINUX_ARM64).value()), "LoaderNames { shim: hostkeeper/shimaa64.efi, grub: hostkeeper/grubaa64.efi }")
    assert_equal(String(both_sets()), "linux-x86_64,linux-arm64")
    assert_true(same_arch(Optional[ClientArch](), Optional[ClientArch]()))
    assert_false(same_arch(Optional[ClientArch](), Optional[ClientArch](ClientArch.new(1))))
    assert_false(same_platform(Optional[Platform](Platform.LINUX_ARM64), Optional[Platform](Platform.LINUX_X86_64)))
    assert_true(same_int(Optional[Int](1), Optional[Int](1)))
    assert_false(same_int(Optional[Int](1), Optional[Int]()))


def test_each_tftp_type_writes_itself_for_a_failed_assertion() raises:
    """Proves the TFTP types write a readable form of each variant, a client's packet is read as an ACK, an ERROR or
    neither, and the helpers of the reader (`decimal`, `clean`, `oack`) give their values. Catches an ACK of five bytes read
    as an ACK, and a decimal read from a sign."""
    assert_equal(String(ErrorCode.NOT_DEFINED), "NotDefined")
    assert_equal(String(ErrorCode.FILE_NOT_FOUND), "FileNotFound")
    assert_equal(String(ErrorCode.ACCESS_VIOLATION), "AccessViolation")
    assert_equal(String(ErrorCode.ILLEGAL_OPERATION), "IllegalOperation")
    assert_equal(String(ErrorCode.UNKNOWN_TID), "UnknownTid")
    assert_equal(String(TftpOptions(Optional[Int](8), True)), "Options { blksize: Some(8), tsize: True }")
    assert_equal(String(TftpOptions.none()), "Options { blksize: None, tsize: False }")
    assert_equal(String(ClientPacket.ack(3)), "Ack(3)")
    assert_equal(String(ClientPacket.error(8, "no")), 'Error { code: 8, message: "no" }')
    assert_equal(String(ClientPacket.illegal()), "Illegal")
    assert_true(ClientPacket.parse(bs(0, 4, 0, 7)) == ClientPacket.ack(7))
    assert_true(ClientPacket.parse(bs(0, 4, 0, 7, 0)) == ClientPacket.illegal())
    assert_true(ClientPacket.parse(bs(0, 5, 0, 1, 0x41, 0x0A, 0)) == ClientPacket.error(1, "A?"))
    assert_true(ClientPacket.parse(bs(0, 5, 0)) == ClientPacket.illegal())
    assert_true(ClientPacket.parse(bs(0, 3, 0, 1)) == ClientPacket.illegal())
    assert_equal(String(TftpSend.packet(bs(0, 6))), "Packet(2 bytes)")
    assert_equal(String(TftpSend.data(2, 512, 1024)), "Data { block: 2, start: 512, end: 1024 }")
    assert_true(TftpSend.packet(bs(0, 6)) != TftpSend.packet(bs(0, 7)))
    assert_true(TftpSend.packet(bs(0, 6)) != TftpSend.packet(bs(0)))
    assert_equal(String(Aborted.client_error(8, "no")), 'ClientError { code: 8, message: "no" }')
    assert_equal(String(Aborted.illegal(bs(1, 2))), "Illegal(2 bytes)")
    assert_equal(String(Aborted.gave_up()), "GaveUp")
    assert_equal(String(TransferStep.of_send(TftpSend.data(1, 0, 1))), "Send(Data { block: 1, start: 0, end: 1 })")
    assert_equal(String(TransferStep.wait()), "Wait")
    assert_equal(String(TransferStep.done()), "Done")
    assert_equal(String(TransferStep.of_aborted(Aborted.gave_up())), "Aborted(GaveUp)")
    assert_equal(String(Target.file("a")), 'File("a")')
    assert_equal(String(Target.generated("d", "n")), 'Generated { dir: "d", name: "n" }')
    assert_equal(
        String(Target.boot_efi(recorded(), Platform.LINUX_ARM64, "s")),
        'BootEfi { mac: 0c:c4:7a:1f:ab:02, platform: linux-arm64, shim: "s" }',
    )
    assert_equal(
        String(TftpRead(Target.file("a"), TftpOptions.none())),
        'Read { target: File("a"), options: Options { blksize: None, tsize: False } }',
    )
    var files = FileSet()
    files.add_file("a")
    files.add_generated_dir("d")
    assert_equal(String(files), "FileSet { files: 1, generated: 1 }")
    var other_files = FileSet()
    other_files.add_file("a")
    other_files.add_generated_dir("e")
    assert_true(files != other_files)
    var third = FileSet()
    third.add_file("b")
    third.add_generated_dir("d")
    assert_true(files != third)
    assert_true(files != FileSet())
    assert_equal(decimal("123").value(), 123)
    assert_false(Bool(decimal("")))
    assert_false(Bool(decimal("1a")))
    assert_false(Bool(decimal("1234567890")))
    assert_true(clean("grub/grub.cfg"))
    assert_false(clean("a/./b"))
    var want_oack = bs(0, 6)
    want_oack.extend(text("blksize"))
    want_oack.append(0)
    want_oack.extend(text("1468"))
    want_oack.append(0)
    want_oack.extend(text("tsize"))
    want_oack.append(0)
    want_oack.extend(text("3000"))
    want_oack.append(0)
    assert_bytes(oack(Optional[Int](1468), Optional[Int](3000)), want_oack, "the OACK")
    assert_bytes(oack(Optional[Int](), Optional[Int]()), bs(0, 6), "an empty OACK")
    assert_true(Refused.no_lease() != Refused.too_large(1, 2))


def test_the_testkit_refuses_what_a_test_must_not_accept() raises:
    """Proves the helpers tests share fail where a test must: a reply asked of an outcome that is not one, an option
    reader that finds bytes after the end option, and one that skips a pad byte. Catches a helper that lets a broken reply
    through."""
    var ignored = Outcome.of_ignored(Ignored.no_address(recorded()))
    var refused = String()
    try:
        _ = reply_of(ignored)
    except e:
        refused = String(e)
    assert_equal(refused, "expected a reply, got Ignored(the request of 0c:c4:7a:1f:ab:02 names no address)")
    var offer = reply_of(proxy(Port.DHCP, DhcpClient.discover(recorded(), pxe_class(), 7), answers(Optional[Platform]())))
    var padded = List[UInt8]()
    for i in range(240):
        padded.append(offer.bytes[i])
    padded.append(0)
    for i in range(240, len(offer.bytes)):
        padded.append(offer.bytes[i])
    var options = reply_options(padded)
    assert_true(options.has(54))
    assert_false(options.has(97))
    assert_false(options.contains(54, bs(1, 2, 3, 4)))
    assert_false(options.contains(54, bs(192, 0, 2, 11)))
    var dirty = offer.bytes.copy()
    dirty[len(dirty) - 1] = 1
    var message = String()
    try:
        _ = reply_options(dirty)
    except e:
        message = String(e)
    assert_equal(message, "only padding follows the end option")
    var plain = DhcpClient.discover(recorded(), pxe_class(), 7).without(53)
    assert_equal(len(plain.codes), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
