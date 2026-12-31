# =============================================================================
# dhcp_packet.mojo -- a DHCP packet (RFC 2131, options of RFC 2132) as this crate reads and writes it.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/dhcp/packet.rs: the limits and the option codes, `DhcpError` (why a
# datagram is not a packet this crate reads), `MessageType`, `BootClass`, `Packet` (`parse`, the accessors and `reply`, the
# 300-byte proxy offer or ACK) and `put` (an option split in parts of at most 255 bytes, RFC 3396).
#
# Where this differs from the Rust:
#   - `DhcpError` is one struct of a `kind` with the fields of every kind; `Display` is `write_to`.
#   - `MessageType` is the option 53 byte itself (the Rust enum's `Other(n)` is any byte but 1, 2, 3 and 5), so the
#     `ReplyKind` of the Rust crate is `MessageType.OFFER` or `MessageType.ACK`.
#   - The options are the two lists `_codes` (ascending, each once) and `_values`, the `BTreeMap<u8, Vec<u8>>`.
#   - A packet is not `Equatable`: nothing compares two of them.
# =============================================================================

from hostkeeper_pxe_packets.arch import ClientArch
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac

comptime MAX_PACKET: Int = 1472
"""The longest packet read: the UDP payload of a 1500-byte Ethernet frame (1500 less 20 bytes of IPv4 header and 8 of
UDP). A network-boot client sends far less; a longer datagram is refused as oversized, so a caller reads into a buffer at
least one byte longer than this."""

comptime HEADER: Int = 236
"""The fixed BOOTP header before the magic cookie (RFC 2131 section 2)."""
comptime MIN_PACKET: Int = 240
"""The shortest packet: the header and the cookie."""
comptime MIN_REPLY: Int = 300
"""The shortest reply sent: the BOOTP minimum of RFC 1542 section 2.1, which older PXE ROMs hold servers to."""

comptime OPT_PAD: Int = 0
"""Option 0: pad."""
comptime OPT_VENDOR_OPTIONS: Int = 43
"""Option 43: the vendor options (the PXE sub-options)."""
comptime OPT_REQUESTED_ADDRESS: Int = 50
"""Option 50: the requested address."""
comptime OPT_MESSAGE_TYPE: Int = 53
"""Option 53: the DHCP message type."""
comptime OPT_SERVER_ID: Int = 54
"""Option 54: the server identifier."""
comptime OPT_VENDOR_CLASS: Int = 60
"""Option 60: the vendor class."""
comptime OPT_BOOT_FILE: Int = 67
"""Option 67: the boot file name."""
comptime OPT_CLIENT_ARCH: Int = 93
"""Option 93: the client system architecture."""
comptime OPT_CLIENT_UUID: Int = 97
"""Option 97: the client machine identifier."""
comptime OPT_END: Int = 255
"""Option 255: end."""


def cookie() -> List[UInt8]:
    """The magic cookie that starts the options (RFC 2131 section 3): 99, 130, 83, 99."""
    var out = List[UInt8]()
    out.append(99)
    out.append(130)
    out.append(83)
    out.append(99)
    return out^


def put(mut out: List[UInt8], code: Int, value: List[UInt8]):
    """Appends option `code` with `value`, split into parts of at most 255 bytes (RFC 3396); an empty value appends
    nothing."""
    var at = 0
    while at < len(value):
        var part = min(255, len(value) - at)
        out.append(UInt8(code))
        out.append(UInt8(part))
        for i in range(part):
            out.append(value[at + i])
        at += part


struct DhcpError(Copyable, Equatable, Movable, Writable):
    """Why a datagram is not a DHCP packet this crate reads."""

    comptime TRUNCATED: Int = 0
    """Shorter than the header and the magic cookie."""
    comptime OVERSIZED: Int = 1
    """Longer than `MAX_PACKET`."""
    comptime NO_COOKIE: Int = 2
    """The magic cookie is not the one RFC 2131 gives."""
    comptime NOT_ETHERNET: Int = 3
    """`htype` and `hlen` are not those of Ethernet (1 and 6)."""
    comptime OPTION_TRUNCATED: Int = 4
    """An option's length runs past the end of the packet."""
    comptime BAD_OPTION: Int = 5
    """An option this crate reads has a length its RFC does not allow."""
    comptime NO_MESSAGE_TYPE: Int = 6
    """No option 53: a BOOTP packet, not DHCP."""

    var kind: Int
    """Which error this is."""
    var size: Int
    """The length of the datagram of `TRUNCATED` and `OVERSIZED`."""
    var htype: Int
    """The `htype` field of `NOT_ETHERNET`."""
    var hlen: Int
    """The `hlen` field of `NOT_ETHERNET`."""
    var code: Int
    """The option code of `OPTION_TRUNCATED` and `BAD_OPTION`."""
    var len: Int
    """The length of `BAD_OPTION`, after the parts of a split option are joined."""

    def __init__(out self, kind: Int, size: Int, htype: Int, hlen: Int, code: Int, len: Int):
        self.kind = kind
        self.size = size
        self.htype = htype
        self.hlen = hlen
        self.code = code
        self.len = len

    @staticmethod
    def truncated(size: Int) -> Self:
        """A datagram of `size` bytes, fewer than the header and the cookie."""
        return Self(Self.TRUNCATED, size, 0, 0, 0, 0)

    @staticmethod
    def oversized(size: Int) -> Self:
        """A datagram of `size` bytes, more than `MAX_PACKET`."""
        return Self(Self.OVERSIZED, size, 0, 0, 0, 0)

    @staticmethod
    def no_cookie() -> Self:
        """No magic cookie."""
        return Self(Self.NO_COOKIE, 0, 0, 0, 0, 0)

    @staticmethod
    def not_ethernet(htype: Int, hlen: Int) -> Self:
        """A hardware address that is not Ethernet's."""
        return Self(Self.NOT_ETHERNET, 0, htype, hlen, 0, 0)

    @staticmethod
    def option_truncated(code: Int) -> Self:
        """Option `code` runs past the end of the packet."""
        return Self(Self.OPTION_TRUNCATED, 0, 0, 0, code, 0)

    @staticmethod
    def bad_option(code: Int, len: Int) -> Self:
        """Option `code` has `len` bytes, which its definition does not allow."""
        return Self(Self.BAD_OPTION, 0, 0, 0, code, len)

    @staticmethod
    def no_message_type() -> Self:
        """No option 53."""
        return Self(Self.NO_MESSAGE_TYPE, 0, 0, 0, 0, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.size == other.size
            and self.htype == other.htype
            and self.hlen == other.hlen
            and self.code == other.code
            and self.len == other.len
        )

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`."""
        if self.kind == Self.TRUNCATED:
            writer.write(
                "the packet is truncated: ",
                self.size,
                " bytes, fewer than the 240 of the header and the magic cookie",
            )
        elif self.kind == Self.OVERSIZED:
            writer.write("the packet is oversized: ", self.size, " bytes, more than ", MAX_PACKET)
        elif self.kind == Self.NO_COOKIE:
            writer.write("the packet has no DHCP magic cookie")
        elif self.kind == Self.NOT_ETHERNET:
            writer.write("the hardware address is not Ethernet: htype ", self.htype, ", hlen ", self.hlen)
        elif self.kind == Self.OPTION_TRUNCATED:
            writer.write("option ", self.code, " runs past the end of the packet")
        elif self.kind == Self.BAD_OPTION:
            writer.write("option ", self.code, " has ", self.len, " bytes, which its definition does not allow")
        else:
            writer.write("the packet has no DHCP message type (option 53)")


@fieldwise_init
struct MessageType(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The DHCP message type of option 53: the byte itself. 1, 2, 3 and 5 are the four this crate names; any other value
    is "other"."""

    var byte: Int
    """The option 53 value."""

    comptime DISCOVER = MessageType(1)
    """1."""
    comptime OFFER = MessageType(2)
    """2: DHCPOFFER, the proxy reply to a DISCOVER."""
    comptime REQUEST = MessageType(3)
    """3."""
    comptime ACK = MessageType(5)
    """5: DHCPACK, the proxy reply to a REQUEST on UDP 4011."""

    @staticmethod
    def other(byte: Int) -> Self:
        """Any other value."""
        return Self(byte)

    @staticmethod
    def from_byte(byte: Int) -> Self:
        """The message type of option 53's value."""
        return Self(byte)

    def __eq__(self, other: Self) -> Bool:
        return self.byte == other.byte

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`: `DHCPDISCOVER`, `DHCPOFFER`, `DHCPREQUEST`, `DHCPACK` or `DHCP message type <n>`."""
        if self.byte == 1:
            writer.write("DHCPDISCOVER")
        elif self.byte == 2:
            writer.write("DHCPOFFER")
        elif self.byte == 3:
            writer.write("DHCPREQUEST")
        elif self.byte == 5:
            writer.write("DHCPACK")
        else:
            writer.write("DHCP message type ", self.byte)


@fieldwise_init
struct BootClass(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The network-boot class of a client, from the start of its vendor class (option 60)."""

    var _index: Int

    comptime PXE = BootClass(0)
    """`PXEClient`: UEFI PXE, which loads its boot file by TFTP."""
    comptime HTTP = BootClass(1)
    """`HTTPClient`: UEFI HTTP boot, which loads its boot file from an `http://` URL."""

    def name(self) -> String:
        """The class name a reply carries in option 60."""
        if self._index == 0:
            return String("PXEClient")
        return String("HTTPClient")

    @staticmethod
    def of(vendor_class: List[UInt8]) -> Optional[BootClass]:
        """The class of a vendor class: one that is the class name, or starts with it and a `:`
        (`PXEClient:Arch:00007:UNDI:003016`). Case matters, as in the PXE specification. `PXEClient` is tried first."""
        var classes = List[BootClass]()
        classes.append(BootClass.PXE)
        classes.append(BootClass.HTTP)
        for i in range(len(classes)):
            var class_name = classes[i].name()
            var name = class_name.as_bytes()
            var n = len(name)
            if len(vendor_class) < n:
                continue
            var same = True
            for j in range(n):
                if vendor_class[j] != name[j]:
                    same = False
                    break
            if same and (len(vendor_class) == n or vendor_class[n] == 58):
                return Optional[BootClass](classes[i])
        return Optional[BootClass]()

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def write_to(self, mut writer: Some[Writer]):
        """The class name."""
        writer.write(self.name())


def _read_options(bytes: List[UInt8], mut codes: List[Int], mut values: List[List[UInt8]]) raises DhcpError:
    """The options after the cookie. A split option (RFC 3396) is joined in order; pad (0) is skipped; reading stops at
    end (255), or at the end of the packet when there is none. The `sname` and `file` fields are not read for options
    (option 52, overload, is not followed): a client whose option 93 is there states no architecture, and is placed as
    one that states none."""
    var at = MIN_PACKET
    while at < len(bytes):
        var code = Int(bytes[at])
        if code == OPT_END:
            break
        if code == OPT_PAD:
            at += 1
            continue
        if at + 1 >= len(bytes):
            raise DhcpError.option_truncated(code)
        var length = Int(bytes[at + 1])
        if at + 2 + length > len(bytes):
            raise DhcpError.option_truncated(code)
        var index = 0
        while index < len(codes) and codes[index] < code:
            index += 1
        if index == len(codes) or codes[index] != code:
            codes.insert(index, code)
            values.insert(index, List[UInt8]())
        for i in range(length):
            values[index].append(bytes[at + 2 + i])
        at += 2 + length


def _check_lengths(codes: List[Int], values: List[List[UInt8]]) raises DhcpError:
    """Checks the length of each option this crate reads, in ascending order of code."""
    for i in range(len(codes)):
        var code = codes[i]
        var length = len(values[i])
        var fits = True
        if code == OPT_MESSAGE_TYPE:
            fits = length == 1
        elif code == OPT_REQUESTED_ADDRESS or code == OPT_SERVER_ID:
            fits = length == 4
        elif code == OPT_CLIENT_ARCH:
            fits = length >= 2 and length % 2 == 0
        elif code == OPT_CLIENT_UUID:
            fits = length == 17
        if not fits:
            raise DhcpError.bad_option(code, length)


struct Packet(Copyable, Movable):
    """A BOOTREQUEST read from a client (`op` 1). A packet whose `op` is not 1 reads as a `Packet` too;
    `is_request` says which."""

    var _op: Int
    var _xid: List[UInt8]
    var _flags: List[UInt8]
    var _ciaddr: Ipv4
    var _giaddr: Ipv4
    var _chaddr: List[UInt8]
    var _message_type: MessageType
    var _codes: List[Int]
    var _values: List[List[UInt8]]

    def __init__(
        out self,
        op: Int,
        var xid: List[UInt8],
        var flags: List[UInt8],
        ciaddr: Ipv4,
        giaddr: Ipv4,
        var chaddr: List[UInt8],
        message_type: MessageType,
        var codes: List[Int],
        var values: List[List[UInt8]],
    ):
        self._op = op
        self._xid = xid^
        self._flags = flags^
        self._ciaddr = ciaddr
        self._giaddr = giaddr
        self._chaddr = chaddr^
        self._message_type = message_type
        self._codes = codes^
        self._values = values^

    @staticmethod
    def parse(bytes: List[UInt8]) raises DhcpError -> Self:
        """Reads a DHCP packet.

        Raises `DhcpError` for a truncated, oversized or malformed packet: the first of these that holds, in the order of
        the Rust: truncated, oversized, no cookie, not Ethernet, an option past the end, an option of a length its RFC
        does not allow (the lowest code first), no message type.
        """
        if len(bytes) < MIN_PACKET:
            raise DhcpError.truncated(len(bytes))
        if len(bytes) > MAX_PACKET:
            raise DhcpError.oversized(len(bytes))
        var magic = cookie()
        for i in range(4):
            if bytes[HEADER + i] != magic[i]:
                raise DhcpError.no_cookie()
        var htype = Int(bytes[1])
        var hlen = Int(bytes[2])
        if htype != 1 or hlen != 6:
            raise DhcpError.not_ethernet(htype, hlen)
        var codes = List[Int]()
        var values = List[List[UInt8]]()
        _read_options(bytes, codes, values)
        _check_lengths(codes, values)
        var message_type = MessageType.from_byte(0)
        var found = False
        for i in range(len(codes)):
            if codes[i] == OPT_MESSAGE_TYPE:
                message_type = MessageType.from_byte(Int(values[i][0]))
                found = True
        if not found:
            raise DhcpError.no_message_type()
        var xid = List[UInt8]()
        for i in range(4, 8):
            xid.append(bytes[i])
        var chaddr = List[UInt8]()
        for i in range(28, 44):
            chaddr.append(bytes[i])
        var flags = List[UInt8]()
        flags.append(bytes[10])
        flags.append(bytes[11])
        return Self(
            Int(bytes[0]),
            xid^,
            flags^,
            Ipv4.at(bytes, 12),
            Ipv4.at(bytes, 24),
            chaddr^,
            message_type,
            codes^,
            values^,
        )

    def _option(self, code: Int) -> Optional[List[UInt8]]:
        """A copy of the value of option `code`, if the packet has it."""
        for i in range(len(self._codes)):
            if self._codes[i] == code:
                return Optional[List[UInt8]](self._values[i].copy())
        return Optional[List[UInt8]]()

    def is_request(self) -> Bool:
        """Whether `op` is 1, BOOTREQUEST: a packet from a client."""
        return self._op == 1

    def mac(self) -> Mac:
        """The client's hardware address (`chaddr`)."""
        return Mac.at(self._chaddr, 0)

    def message_type(self) -> MessageType:
        """The DHCP message type (option 53)."""
        return self._message_type

    def relay(self) -> Ipv4:
        """The relay agent's address (`giaddr`); unspecified when no relay forwarded the packet."""
        return self._giaddr

    def boot_class(self) -> Optional[BootClass]:
        """The network-boot class of the vendor class (option 60), if it is one."""
        var value = self._option(OPT_VENDOR_CLASS)
        if not value:
            return Optional[BootClass]()
        return BootClass.of(value.value())

    def arch(self) -> Optional[ClientArch]:
        """The architecture of option 93: its first value, when it has one."""
        var value = self._option(OPT_CLIENT_ARCH)
        if not value:
            return Optional[ClientArch]()
        var first = value.value().copy()
        return Optional[ClientArch](ClientArch(Int(first[0]) * 256 + Int(first[1])))

    def requested_address(self) -> Optional[Ipv4]:
        """The requested address (option 50)."""
        var value = self._option(OPT_REQUESTED_ADDRESS)
        if not value:
            return Optional[Ipv4]()
        return Optional[Ipv4](Ipv4.at(value.value(), 0))

    def server_id(self) -> Optional[Ipv4]:
        """The server identifier (option 54): the server a REQUEST is for."""
        var value = self._option(OPT_SERVER_ID)
        if not value:
            return Optional[Ipv4]()
        return Optional[Ipv4](Ipv4.at(value.value(), 0))

    def reply(self, kind: MessageType, server: Ipv4, boot_class: BootClass, boot_file: String) -> List[UInt8]:
        """The proxy reply to this packet: a BOOTREPLY of `kind` that gives no address (`yiaddr` 0), with `siaddr` and
        option 54 `server`, the class name in option 60, the client's option 97 when it sent one, option 43 with PXE
        discovery control 8 (use the boot file of this reply, without boot server discovery), and `boot_file` in option
        67 and in the `file` field. `ciaddr` is the request's (0 in a DISCOVER, the client's address in a REQUEST to UDP
        4011). Padded to the BOOTP minimum of 300 bytes."""
        var out = List[UInt8](length=HEADER, fill=0)
        out[0] = 2
        out[1] = 1
        out[2] = 6
        for i in range(4):
            out[4 + i] = self._xid[i]
        out[10] = self._flags[0]
        out[11] = self._flags[1]
        var ciaddr = self._ciaddr.octets()
        var siaddr = server.octets()
        for i in range(4):
            out[12 + i] = ciaddr[i]
            out[20 + i] = siaddr[i]
        for i in range(16):
            out[28 + i] = self._chaddr[i]
        var file = List[UInt8]()
        file.extend(boot_file.as_bytes())
        # The `file` field holds 128 bytes and ends with a NUL; option 67 holds the whole name.
        for i in range(min(len(file), HEADER - 1 - 108)):
            out[108 + i] = file[i]
        out.extend(cookie())
        var kind_value = List[UInt8]()
        kind_value.append(UInt8(kind.byte))
        put(out, OPT_MESSAGE_TYPE, kind_value)
        put(out, OPT_SERVER_ID, siaddr)
        var class_text = boot_class.name()
        var class_name = List[UInt8]()
        class_name.extend(class_text.as_bytes())
        put(out, OPT_VENDOR_CLASS, class_name)
        var uuid = self._option(OPT_CLIENT_UUID)
        if uuid:
            put(out, OPT_CLIENT_UUID, uuid.value())
        # PXE 2.1 vendor options: sub-option 6, PXE_DISCOVERY_CONTROL, of one byte 8; then end.
        var vendor = List[UInt8]()
        vendor.append(6)
        vendor.append(1)
        vendor.append(8)
        vendor.append(UInt8(OPT_END))
        put(out, OPT_VENDOR_OPTIONS, vendor)
        put(out, OPT_BOOT_FILE, file)
        out.append(UInt8(OPT_END))
        if len(out) < MIN_REPLY:
            out.resize(MIN_REPLY, UInt8(OPT_PAD))
        return out^

