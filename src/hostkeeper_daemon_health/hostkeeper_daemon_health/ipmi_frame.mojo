# =============================================================================
# ipmi_frame.mojo -- the bytes the Linux IPMI device takes and gives: the request block, the address, the receive block.
# =============================================================================
#
# The framing of crates/hostkeeper-daemon/src/ipmi.rs, which the Rust leaves to `ipmi_rs::File`: the `ioctl`s of
# `/dev/ipmi0` (linux/ipmi.h) take two blocks of bytes, each holding the addresses of other buffers.
#
#   * `IPMICTL_SEND_COMMAND` (`_IOR('i', 13, struct ipmi_req)`) takes a 40-byte `ipmi_req`: the address of the destination
#     (`addr`, offset 0) and its length (`addr_len`, 8), the message id (`msgid`, 16), and the message: network function
#     (24), command (25), data length (26) and the address of its data (`data`, 32).
#   * `IPMICTL_RECEIVE_MSG_TRUNC` (`_IOWR('i', 11, struct ipmi_recv)`) takes and fills a 48-byte `ipmi_recv`: the type of
#     the message (`recv_type`, offset 0), the address buffer and its length (8, 16), the message id (24) and the message
#     (network function 32, command 33, data length 34, the address of its data buffer 40).
#   * The destination is a `struct ipmi_system_interface_addr`: `addr_type` 0x0c (4 bytes), `channel` 0xf (2) and `lun` (1),
#     padded to 8 bytes.
#
# The addresses are not in the blocks built here: `komira`'s `libc.ioctl_calls` writes the address of each attached buffer
# at its offset for the call and zeroes it again, so no pointer is held by anything of this package. Everything here is a pure
# function of bytes, tested directly; `ipmi_device` makes the calls.
#
# A response is the message the device hands back: its network function must be a response's (odd), and its data (the
# completion code, then the response data) must not be empty.
#
# Deviations from the Rust:
#   * The layouts are those of a 64-bit Linux (both release architectures): pointers are 8 bytes, integers little-endian.
#   * The request always goes to the BMC itself on logical unit 0 (`RequestTargetAddress::Bmc(LogicalUnit::Zero)`), the only
#     target the Rust ever sends to; the IPMB address of ipmi-rs (`IpmiIpmbAddr`) and the `IPMICTL_GET_MY_ADDRESS` call that
#     only re-targets a request addressed to the host's own IPMB address are not ported.
#   * The errors of a response that cannot be made are ipmi-rs's texts: `Error while creating response. NotAResponse` and
#     `... NotEnoughData`; the third variant of ipmi-rs's enum (`InvalidCmd`) is never made and is not ported.
# =============================================================================

from hostkeeper_steps._sys import IoError

comptime SEND_BLOCK_LEN: Int = 40
"""The size of an `ipmi_req`."""
comptime SEND_ADDR_AT: Int = 0
"""Where the address of the destination goes in an `ipmi_req`."""
comptime SEND_DATA_AT: Int = 32
"""Where the address of the message data goes in an `ipmi_req`."""
comptime RECV_BLOCK_LEN: Int = 48
"""The size of an `ipmi_recv`."""
comptime RECV_ADDR_AT: Int = 8
"""Where the address of the address buffer goes in an `ipmi_recv`."""
comptime RECV_DATA_AT: Int = 40
"""Where the address of the data buffer goes in an `ipmi_recv`."""
comptime ADDR_LEN: Int = 8
"""The size of an `ipmi_system_interface_addr`."""
comptime RECV_DATA_LEN: Int = 1024
"""The size of the buffer the answer's data is received into (what the Rust gives `ipmi_rs`)."""
comptime SYSTEM_INTERFACE_ADDR_TYPE: Int = 0x0C
"""`IPMI_SYSTEM_INTERFACE_ADDR_TYPE`."""
comptime BMC_CHANNEL: Int = 0x0F
"""`IPMI_BMC_CHANNEL`."""


def bytes_text(bytes: List[UInt8]) -> String:
    """`bytes` as Rust's `Debug` writes a `Vec<u8>`: `[1, 2, 3]`."""
    var out = String("[")
    for i in range(len(bytes)):
        if i > 0:
            out += ", "
        out += String(Int(bytes[i]))
    out += "]"
    return out^


def _put_u16(mut bytes: List[UInt8], at: Int, value: UInt16):
    bytes[at] = UInt8(value & 0xFF)
    bytes[at + 1] = UInt8(value >> 8)


def _put_u32(mut bytes: List[UInt8], at: Int, value: UInt32):
    for i in range(4):
        bytes[at + i] = UInt8((value >> UInt32(8 * i)) & 0xFF)


def _put_u64(mut bytes: List[UInt8], at: Int, value: UInt64):
    for i in range(8):
        bytes[at + i] = UInt8((value >> UInt64(8 * i)) & 0xFF)


def _get_u16(bytes: List[UInt8], at: Int) -> UInt16:
    return UInt16(bytes[at]) | (UInt16(bytes[at + 1]) << 8)


def _get_u64(bytes: List[UInt8], at: Int) -> UInt64:
    var value = UInt64(0)
    for i in range(8):
        value |= UInt64(bytes[at + i]) << UInt64(8 * i)
    return value


def _twos_complement(value: Int64) -> UInt64:
    """The 64 bits of `value`: the bits a C `long` of that value holds."""
    if value >= 0:
        return UInt64(value)
    return UInt64.max - UInt64(-(value + 1))


def _signed(bits: UInt64) -> Int64:
    """The `long` the 64 bits `bits` hold."""
    if bits <= UInt64(Int64.max):
        return Int64(bits)
    return -Int64(UInt64.max - bits) - 1


struct IpmiRequest(Copyable, Equatable, Movable, Writable):
    """One request to the BMC itself, on logical unit 0: a network function, a command and its data."""

    var netfn: UInt8
    """The network function, as a request's (even) value."""
    var cmd: UInt8
    """The command."""
    var data: List[UInt8]
    """The request data."""

    def __init__(out self, netfn: UInt8, cmd: UInt8, var data: List[UInt8]):
        self.netfn = netfn
        self.cmd = cmd
        self.data = data^

    def __eq__(self, other: Self) -> Bool:
        return self.netfn == other.netfn and self.cmd == other.cmd and self.data == other.data

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("IpmiRequest { netfn: ", Int(self.netfn), ", cmd: ", Int(self.cmd), ", data: ", bytes_text(self.data), " }")


struct IpmiResponse(Copyable, Equatable, Movable, Writable):
    """One response of the BMC: its message (network function, command, the completion code and the data after it) and the
    message id it answers."""

    var seq: Int64
    """The message id of the request it answers."""
    var netfn: UInt8
    """The network function, as a response's (odd) value."""
    var cmd: UInt8
    """The command."""
    var data: List[UInt8]
    """The completion code, then the response data; never empty."""

    def __init__(out self, seq: Int64, netfn: UInt8, cmd: UInt8, var data: List[UInt8]):
        self.seq = seq
        self.netfn = netfn
        self.cmd = cmd
        self.data = data^

    @staticmethod
    def of(netfn: UInt8, cmd: UInt8, var data: List[UInt8], seq: Int64) -> Optional[IpmiResponse]:
        """The response of the message, none when its data holds no completion code (`Response::new`)."""
        if len(data) == 0:
            return Optional[IpmiResponse]()
        return Optional[IpmiResponse](IpmiResponse(seq, netfn, cmd, data^))

    def cc(self) -> UInt8:
        """The completion code."""
        return self.data[0]

    def body(self) -> List[UInt8]:
        """The response data after the completion code."""
        var out = List[UInt8]()
        for i in range(1, len(self.data)):
            out.append(self.data[i])
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.seq == other.seq and self.netfn == other.netfn and self.cmd == other.cmd and self.data == other.data
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "IpmiResponse { seq: ", self.seq, ", netfn: ", Int(self.netfn), ", cmd: ", Int(self.cmd), ", data: ", bytes_text(self.data), " }"
        )


def bmc_address(lun: UInt8) -> List[UInt8]:
    """The `ipmi_system_interface_addr` of the BMC's logical unit `lun`: type 0x0c, channel 0xf, the unit, one byte of padding."""
    var addr = List[UInt8](length=ADDR_LEN, fill=UInt8(0))
    _put_u32(addr, 0, UInt32(SYSTEM_INTERFACE_ADDR_TYPE))
    _put_u16(addr, 4, UInt16(BMC_CHANNEL))
    addr[6] = lun
    return addr^


struct SendFrame(Movable):
    """What one `IPMICTL_SEND_COMMAND` takes: the `ipmi_req` block (its two addresses zero), the address buffer to attach at
    `SEND_ADDR_AT` and the message data to attach at `SEND_DATA_AT` (empty: attach none, the data length is 0)."""

    var block: List[UInt8]
    """The `ipmi_req`."""
    var addr: List[UInt8]
    """The destination."""
    var data: List[UInt8]
    """The message data."""

    def __init__(out self, var block: List[UInt8], var addr: List[UInt8], var data: List[UInt8]):
        self.block = block^
        self.addr = addr^
        self.data = data^


def encode_send(netfn: UInt8, cmd: UInt8, var data: List[UInt8], msg_id: Int64) -> SendFrame:
    """The frame of a request to the BMC itself (logical unit 0): the `ipmi_req` of `netfn`, `cmd` and `data` under the message
    id `msg_id`. A length of data past 65535 bytes is cut to 16 bits as C's `unsigned short` would; no request is that long."""
    var block = List[UInt8](length=SEND_BLOCK_LEN, fill=UInt8(0))
    _put_u32(block, 8, UInt32(ADDR_LEN))
    _put_u64(block, 16, _twos_complement(msg_id))
    block[24] = netfn
    block[25] = cmd
    _put_u16(block, 26, UInt16(len(data) & 0xFFFF))
    return SendFrame(block^, bmc_address(0), data^)


struct RecvFrame(Movable):
    """What one `IPMICTL_RECEIVE_MSG_TRUNC` takes: the `ipmi_recv` block (the address length and the data length set, the
    rest zero), the address buffer to attach at `RECV_ADDR_AT` and the data buffer to attach at `RECV_DATA_AT`."""

    var block: List[UInt8]
    """The `ipmi_recv`."""
    var addr: List[UInt8]
    """The room for the sender's address."""
    var data: List[UInt8]
    """The room for the message data."""

    def __init__(out self, var block: List[UInt8], var addr: List[UInt8], var data: List[UInt8]):
        self.block = block^
        self.addr = addr^
        self.data = data^


def new_recv_frame() -> RecvFrame:
    """The frame a receive starts from: room for a BMC address and `RECV_DATA_LEN` bytes of data."""
    var block = List[UInt8](length=RECV_BLOCK_LEN, fill=UInt8(0))
    _put_u32(block, 16, UInt32(ADDR_LEN))
    _put_u16(block, 34, UInt16(RECV_DATA_LEN))
    return RecvFrame(
        block^, List[UInt8](length=ADDR_LEN, fill=UInt8(0)), List[UInt8](length=RECV_DATA_LEN, fill=UInt8(0))
    )


def decode_recv(block: List[UInt8], data: List[UInt8]) raises IoError -> IpmiResponse:
    """The response the device left in `block` (an `ipmi_recv` as the kernel filled it) and `data` (the buffer its message
    data went to): its network function, command, message id and the first `data length` bytes of `data` (at most the buffer).
    A message whose network function is not a response's, or that holds no completion code, is an error with ipmi-rs's text."""
    var netfn = block[32]
    if netfn % 2 != 1:
        raise IoError.other("Error while creating response. NotAResponse")
    var length = Int(_get_u16(block, 34))
    if length > len(data):
        length = len(data)
    var message = List[UInt8]()
    for i in range(length):
        message.append(data[i])
    var made = IpmiResponse.of(netfn, block[33], message^, _signed(_get_u64(block, 24)))
    if not made:
        raise IoError.other("Error while creating response. NotEnoughData")
    return made.value().copy()
