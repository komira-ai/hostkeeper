# =============================================================================
# tftp_transfer.mojo -- the transfer of one file to one client (RFC 1350, with the options of RFC 2347).
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/tftp/transfer.rs: `MAX_RETRANSMITS`, `TftpSend` (a packet a transfer
# sends), `Aborted` (how a transfer ended before its last block was acknowledged), `TransferStep` (what a transfer does
# next), `Started` (the pair `start_transfer` gives) and `Transfer`. `MAX_BLOCKS` and the `Refused` of a file that needs more
# are in `tftp_refused.mojo`.
#
# Where this differs from the Rust: `Send` is `TftpSend` and `Step` is `TransferStep`; each of `TftpSend`, `Aborted` and
# `TransferStep` is one struct of a `kind` with the fields of every kind (the fields a kind does not use hold fixed
# placeholders, so two values compare field by field); `Transfer::start` is the function `start_transfer`, and the `(Transfer, Send)` it gives is `Started`; sizes, offsets
# and block numbers are `Int`s.
# =============================================================================

from hostkeeper_pxe_packets.tftp_packet import (
    DEFAULT_BLKSIZE,
    ClientPacket,
    ErrorCode,
    TftpOptions,
    oack,
)
from hostkeeper_pxe_packets._fmt import debug_str
from hostkeeper_pxe_packets.tftp_refused import MAX_BLOCKS, Refused

comptime MAX_RETRANSMITS: Int = 5
"""How many times a packet is sent again, each on a timeout the caller's clock gives, before the transfer gives up."""

comptime _OACK: Int = 0
comptime _BLOCK: Int = 1
comptime _OVER: Int = 2


def _same_bytes(first: List[UInt8], second: List[UInt8]) -> Bool:
    """Whether the two lists hold the same bytes."""
    if len(first) != len(second):
        return False
    for i in range(len(first)):
        if first[i] != second[i]:
            return False
    return True


struct TftpSend(Copyable, Equatable, Movable, Writable):
    """A packet a transfer sends."""

    comptime PACKET: Int = 0
    """This packet (the OACK): `bytes`."""
    comptime DATA: Int = 1
    """The DATA of `block`: the bytes `start..end` of the file, put in `data_packet`."""

    var kind: Int
    """Which packet this is."""
    var bytes: List[UInt8]
    """The OACK of `PACKET`."""
    var block: Int
    """The block number of `DATA`."""
    var start: Int
    """The offset of the first byte of `DATA`."""
    var end: Int
    """The offset after the last byte of `DATA`; `end - start` is less than the block size only in the last block."""

    def __init__(out self, kind: Int, var bytes: List[UInt8], block: Int, start: Int, end: Int):
        self.kind = kind
        self.bytes = bytes^
        self.block = block
        self.start = start
        self.end = end

    @staticmethod
    def packet(var bytes: List[UInt8]) -> Self:
        """The packet `bytes` (the OACK)."""
        return Self(Self.PACKET, bytes^, 0, 0, 0)

    @staticmethod
    def data(block: Int, start: Int, end: Int) -> Self:
        """The DATA of `block`: the bytes `start..end` of the file."""
        return Self(Self.DATA, List[UInt8](), block, start, end)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and _same_bytes(self.bytes, other.bytes)
            and self.block == other.block
            and self.start == other.start
            and self.end == other.end
        )

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        if self.kind == Self.PACKET:
            writer.write("Packet(", len(self.bytes), " bytes)")
        else:
            writer.write("Data { block: ", self.block, ", start: ", self.start, ", end: ", self.end, " }")


struct Aborted(Copyable, Equatable, Movable, Writable):
    """How a transfer ended before its last block was acknowledged."""

    comptime CLIENT_ERROR: Int = 0
    """The client sent an ERROR, with `code` and `message`."""
    comptime ILLEGAL: Int = 1
    """The client sent a packet that is neither an ACK nor an ERROR; the ERROR (illegal TFTP operation) in `bytes` is the
    last packet to send it."""
    comptime GAVE_UP: Int = 2
    """A packet went unacknowledged after `MAX_RETRANSMITS` sends again."""

    var kind: Int
    """How the transfer ended."""
    var code: Int
    """The code of `CLIENT_ERROR`."""
    var message: String
    """The message of `CLIENT_ERROR`."""
    var bytes: List[UInt8]
    """The ERROR packet of `ILLEGAL`."""

    def __init__(out self, kind: Int, code: Int, message: String, var bytes: List[UInt8]):
        self.kind = kind
        self.code = code
        self.message = message.copy()
        self.bytes = bytes^

    @staticmethod
    def client_error(code: Int, message: String) -> Self:
        """The client sent an ERROR with `code` and `message`."""
        return Self(Self.CLIENT_ERROR, code, message, List[UInt8]())

    @staticmethod
    def illegal(var bytes: List[UInt8]) -> Self:
        """The client sent an illegal packet; `bytes` is the ERROR to send it."""
        return Self(Self.ILLEGAL, 0, String(), bytes^)

    @staticmethod
    def gave_up() -> Self:
        """No acknowledgement after the last send again."""
        return Self(Self.GAVE_UP, 0, String(), List[UInt8]())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.code == other.code
            and self.message == other.message
            and _same_bytes(self.bytes, other.bytes)
        )

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        if self.kind == Self.CLIENT_ERROR:
            writer.write("ClientError { code: ", self.code, ", message: ", debug_str(self.message), " }")
        elif self.kind == Self.ILLEGAL:
            writer.write("Illegal(", len(self.bytes), " bytes)")
        else:
            writer.write("GaveUp")


struct TransferStep(Copyable, Equatable, Movable, Writable):
    """What a transfer does next."""

    comptime SEND: Int = 0
    """Send `send`, and wait for its acknowledgement."""
    comptime WAIT: Int = 1
    """Send nothing: a duplicate or stray ACK (RFC 1123, the TFTP section: a duplicate ACK is not answered, so no block is
    sent twice for one timeout), or any packet or timeout after the transfer is over."""
    comptime DONE: Int = 2
    """The last block was acknowledged."""
    comptime ABORTED: Int = 3
    """The transfer ended, as `aborted` says."""

    var kind: Int
    """Which step this is."""
    var send: TftpSend
    """The packet of `SEND`."""
    var aborted: Aborted
    """How `ABORTED` ended."""

    def __init__(out self, kind: Int, var send: TftpSend, var aborted: Aborted):
        self.kind = kind
        self.send = send^
        self.aborted = aborted^

    @staticmethod
    def of_send(var send: TftpSend) -> Self:
        """Send `send`."""
        return Self(Self.SEND, send^, Aborted.gave_up())

    @staticmethod
    def wait() -> Self:
        """Send nothing."""
        return Self(Self.WAIT, TftpSend.data(0, 0, 0), Aborted.gave_up())

    @staticmethod
    def done() -> Self:
        """The last block was acknowledged."""
        return Self(Self.DONE, TftpSend.data(0, 0, 0), Aborted.gave_up())

    @staticmethod
    def of_aborted(var aborted: Aborted) -> Self:
        """The transfer ended."""
        return Self(Self.ABORTED, TftpSend.data(0, 0, 0), aborted^)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.send == other.send and self.aborted == other.aborted

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        if self.kind == Self.SEND:
            writer.write("Send(", self.send, ")")
        elif self.kind == Self.WAIT:
            writer.write("Wait")
        elif self.kind == Self.DONE:
            writer.write("Done")
        else:
            writer.write("Aborted(", self.aborted, ")")


struct Transfer(Copyable, Movable):
    """The transfer of a file of a known size."""

    var _blksize: Int
    var _size: Int
    var _last_block: Int
    var _state: Int
    """`_OACK`: the OACK was sent and ACK 0 is awaited; `_BLOCK`: the DATA of `_block` was sent and its ACK is awaited;
    `_OVER`: finished, either way."""
    var _block: Int
    var _last_sent: TftpSend
    var _retransmits: Int

    def __init__(out self, blksize: Int, size: Int, last_block: Int):
        self._blksize = blksize
        self._size = size
        self._last_block = last_block
        self._state = _OACK
        self._block = 0
        self._last_sent = TftpSend.packet(List[UInt8]())
        self._retransmits = 0

    def blksize(self) -> Int:
        """The block size of this transfer."""
        return self._blksize

    def _data(mut self, block: Int) -> TftpSend:
        """The DATA of `block`, now the block awaited."""
        var start = (block - 1) * self._blksize
        var end = min(start + self._blksize, self._size)
        self._state = _BLOCK
        self._block = block
        self._retransmits = 0
        return TftpSend.data(block, start, end)

    def on_packet(mut self, bytes: List[UInt8]) -> TransferStep:
        """The step for the packet `bytes` from the client."""
        if self._state == _OVER:
            return TransferStep.wait()
        var packet = ClientPacket.parse(bytes)
        if packet.kind == ClientPacket.ACK:
            var awaited = 0
            if self._state == _BLOCK:
                awaited = self._block
            if packet.block != awaited:
                return TransferStep.wait()
            if packet.block == self._last_block:
                self._state = _OVER
                return TransferStep.done()
            var next = self._data(packet.block + 1)
            self._last_sent = next.copy()
            return TransferStep.of_send(next^)
        self._state = _OVER
        if packet.kind == ClientPacket.ERROR:
            return TransferStep.of_aborted(Aborted.client_error(packet.code, packet.message))
        return TransferStep.of_aborted(Aborted.illegal(ErrorCode.ILLEGAL_OPERATION.packet()))

    def on_timeout(mut self) -> TransferStep:
        """The step when the last packet sent went unacknowledged for the caller's timeout: that packet again, or
        `Aborted.GAVE_UP` after `MAX_RETRANSMITS`."""
        if self._state == _OVER:
            return TransferStep.wait()
        if self._retransmits == MAX_RETRANSMITS:
            self._state = _OVER
            return TransferStep.of_aborted(Aborted.gave_up())
        self._retransmits += 1
        return TransferStep.of_send(self._last_sent.copy())


struct Started(Copyable, Movable):
    """The transfer `Transfer.start` made, and its first packet."""

    var transfer: Transfer
    """The transfer."""
    var first: TftpSend
    """Its first packet: the OACK, or the DATA of block 1."""

    def __init__(out self, var transfer: Transfer, var first: TftpSend):
        self.transfer = transfer^
        self.first = first^


def start_transfer(options: TftpOptions, size: Int) raises Refused -> Started:
    """The transfer of a file of `size` bytes for a request with `options`, and its first packet: an OACK when the request
    asked for an option this server takes (block 1 follows its ACK 0), DATA of block 1 otherwise: Rust's
    `Transfer::start`.

    Raises `Refused.TOO_LARGE` when the file needs more than `MAX_BLOCKS` blocks.
    """
    var blksize = DEFAULT_BLKSIZE
    if options.blksize:
        blksize = options.blksize.value()
    # Every whole block, then the short one (empty when `size` is a multiple of `blksize`).
    var last_block = size // blksize + 1
    if last_block > MAX_BLOCKS:
        raise Refused.too_large(size, blksize)
    var transfer = Transfer(blksize, size, last_block)
    var first = TftpSend.packet(List[UInt8]())
    if options.blksize or options.tsize:
        var tsize = Optional[Int]()
        if options.tsize:
            tsize = Optional[Int](size)
        first = TftpSend.packet(oack(options.blksize, tsize))
    else:
        first = transfer._data(1)
    transfer._last_sent = first.copy()
    return Started(transfer^, first^)
