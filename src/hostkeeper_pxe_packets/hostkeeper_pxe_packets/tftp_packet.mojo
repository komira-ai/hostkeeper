# =============================================================================
# tftp_packet.mojo -- TFTP packets (RFC 1350) and the options of a read request (RFC 2347, 2348, 2349).
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/tftp/packet.rs: the limits, `ErrorCode`, `TftpError`, `TftpOptions`,
# `TftpRequest`, `parse_request`, `ClientPacket`, `data_packet` and `oack`.
#
# Where this differs from the Rust: the names `Options`, `Request` are `TftpOptions` and `TftpRequest` (Mojo has no module
# path to tell them from the DHCP side's names); `TftpError` is one struct of a `kind` with the fields of every kind, its
# `Display` is `write_to`; sizes and block numbers are `Int`s (a file's size is below 2^63).
# =============================================================================

from hostkeeper_pxe_packets._fmt import debug_str, lower_ascii

comptime MAX_REQUEST: Int = 512
"""The longest request read: RFC 2347 holds a request with its options to 512 bytes."""

comptime MAX_BLKSIZE: Int = 1468
"""The largest block size accepted: what fits a 1500-byte Ethernet frame (1500 less 20 bytes of IPv4 header, 8 of UDP and 4
of TFTP header), so no block is fragmented. A client that asks for more is given this (RFC 2348 lets the server answer a
smaller size)."""

comptime DEFAULT_BLKSIZE: Int = 512
"""The block size of RFC 1350, when no `blksize` is negotiated."""

comptime BLKSIZE_MIN: Int = 8
"""The smallest `blksize` RFC 2348 allows a client to ask for."""
comptime BLKSIZE_MAX: Int = 65464
"""The largest `blksize` RFC 2348 allows a client to ask for."""

comptime OP_RRQ: Int = 1
"""The opcode of a read request."""
comptime OP_WRQ: Int = 2
"""The opcode of a write request."""
comptime OP_DATA: Int = 3
"""The opcode of DATA."""
comptime OP_ACK: Int = 4
"""The opcode of ACK."""
comptime OP_ERROR: Int = 5
"""The opcode of ERROR."""
comptime OP_OACK: Int = 6
"""The opcode of OACK."""


def same_int(first: Optional[Int], second: Optional[Int]) -> Bool:
    """Whether two optional numbers are both none or both the same number."""
    if not first or not second:
        return not first and not second
    return first.value() == second.value()


def _be16(value: Int) -> List[UInt8]:
    """`value` (0 to 65535) as two bytes, the high one first."""
    var out = List[UInt8]()
    out.append(UInt8(value // 256))
    out.append(UInt8(value % 256))
    return out^


@fieldwise_init
struct ErrorCode(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The error codes of RFC 1350 this server sends."""

    var _index: Int

    comptime NOT_DEFINED = ErrorCode(0)
    """0, not defined: the message says what."""
    comptime FILE_NOT_FOUND = ErrorCode(1)
    """1, file not found."""
    comptime ACCESS_VIOLATION = ErrorCode(2)
    """2, access violation."""
    comptime ILLEGAL_OPERATION = ErrorCode(3)
    """4, illegal TFTP operation."""
    comptime UNKNOWN_TID = ErrorCode(4)
    """5, unknown transfer ID: a packet to a transfer's port from another client."""

    def value(self) -> Int:
        """The code on the wire."""
        if self._index == 0:
            return 0
        if self._index == 1:
            return 1
        if self._index == 2:
            return 2
        if self._index == 3:
            return 4
        return 5

    def message(self) -> String:
        """The message sent with the code. It names no file, MAC or platform: the reason is for the log, not the
        client."""
        if self._index == 0:
            return String("not served")
        if self._index == 1:
            return String("file not found")
        if self._index == 2:
            return String("access violation")
        if self._index == 3:
            return String("illegal TFTP operation")
        return String("unknown transfer ID")

    def packet(self) -> List[UInt8]:
        """The ERROR packet of this code and its message."""
        var out = _be16(OP_ERROR)
        out.extend(_be16(self.value()))
        var message = self.message()
        out.extend(message.as_bytes())
        out.append(0)
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def write_to(self, mut writer: Some[Writer]):
        """The name of the variant, as Rust's `{:?}` writes it."""
        if self._index == 0:
            writer.write("NotDefined")
        elif self._index == 1:
            writer.write("FileNotFound")
        elif self._index == 2:
            writer.write("AccessViolation")
        elif self._index == 3:
            writer.write("IllegalOperation")
        else:
            writer.write("UnknownTid")


struct TftpError(Copyable, Equatable, Movable, Writable):
    """Why a datagram is not a TFTP packet this crate reads."""

    comptime TRUNCATED: Int = 0
    """Too short to hold its opcode and the fields it needs (`size`)."""
    comptime OVERSIZED: Int = 1
    """A request longer than `MAX_REQUEST` (`size`)."""
    comptime NOT_REQUEST: Int = 2
    """Not a read or write request, on the server port (`size` is the opcode)."""
    comptime UNTERMINATED: Int = 3
    """A string field with no terminating NUL."""
    comptime NOT_TEXT: Int = 4
    """A string field that is not printable ASCII."""
    comptime NO_VALUE: Int = 5
    """An option name with no value (`name`)."""
    comptime DUPLICATE_OPTION: Int = 6
    """An option named twice (`name`)."""

    var kind: Int
    """Which error this is."""
    var size: Int
    """The length of `TRUNCATED` and `OVERSIZED`, the opcode of `NOT_REQUEST`."""
    var name: String
    """The option of `NO_VALUE` and `DUPLICATE_OPTION`."""

    def __init__(out self, kind: Int, size: Int, name: String):
        self.kind = kind
        self.size = size
        self.name = name.copy()

    @staticmethod
    def truncated(size: Int) -> Self:
        """A packet of `size` bytes, too short."""
        return Self(Self.TRUNCATED, size, String())

    @staticmethod
    def oversized(size: Int) -> Self:
        """A request of `size` bytes, more than `MAX_REQUEST`."""
        return Self(Self.OVERSIZED, size, String())

    @staticmethod
    def not_request(opcode: Int) -> Self:
        """The opcode `opcode` is not a request."""
        return Self(Self.NOT_REQUEST, opcode, String())

    @staticmethod
    def unterminated() -> Self:
        """A field with no terminating NUL."""
        return Self(Self.UNTERMINATED, 0, String())

    @staticmethod
    def not_text() -> Self:
        """A field that is not printable ASCII."""
        return Self(Self.NOT_TEXT, 0, String())

    @staticmethod
    def no_value(option: String) -> Self:
        """The option `option` has no value."""
        return Self(Self.NO_VALUE, 0, option)

    @staticmethod
    def duplicate_option(option: String) -> Self:
        """The option `option` is named twice."""
        return Self(Self.DUPLICATE_OPTION, 0, option)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.size == other.size and self.name == other.name

    def write_to(self, mut writer: Some[Writer]):
        """The Rust `Display`."""
        if self.kind == Self.TRUNCATED:
            writer.write("the packet is truncated: ", self.size, " bytes")
        elif self.kind == Self.OVERSIZED:
            writer.write("the request is oversized: ", self.size, " bytes, more than ", MAX_REQUEST)
        elif self.kind == Self.NOT_REQUEST:
            writer.write("opcode ", self.size, " is not a request")
        elif self.kind == Self.UNTERMINATED:
            writer.write("a field of the request has no terminating NUL")
        elif self.kind == Self.NOT_TEXT:
            writer.write("a field of the request is not printable ASCII")
        elif self.kind == Self.NO_VALUE:
            writer.write("the option ", debug_str(self.name), " has no value")
        else:
            writer.write("the option ", debug_str(self.name), " is named twice")


@fieldwise_init
struct TftpOptions(Copyable, Equatable, Movable, Writable):
    """The options of a read request this server takes; every other option is left out of the OACK, which RFC 2347 lets a
    server do."""

    var blksize: Optional[Int]
    """The block size the client asked for (RFC 2348), at most `MAX_BLKSIZE`; none when it asked for none or for a size
    outside 8..=65464."""
    var tsize: Bool
    """Whether the client asked for the transfer size (RFC 2349) with a decimal value."""

    @staticmethod
    def none() -> Self:
        """No option: what `Default` is in Rust."""
        return Self(Optional[Int](), False)

    def __eq__(self, other: Self) -> Bool:
        return same_int(self.blksize, other.blksize) and self.tsize == other.tsize

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        writer.write("Options { blksize: ")
        if self.blksize:
            writer.write("Some(", self.blksize.value(), ")")
        else:
            writer.write("None")
        writer.write(", tsize: ", self.tsize, " }")


struct TftpRequest(Copyable, Movable):
    """A request read from the server port."""

    var write: Bool
    """Whether it is a write request (WRQ), which is always refused."""
    var name: String
    """The file name, as the client sent it."""
    var mode: String
    """The transfer mode, as the client sent it."""
    var options: TftpOptions
    """The options this server takes."""

    def __init__(out self, write: Bool, name: String, mode: String, options: TftpOptions):
        self.write = write
        self.name = name.copy()
        self.mode = mode.copy()
        self.options = options.copy()


def decimal(value: String) -> Optional[Int]:
    """The number of a value of 1 to 9 ASCII digits; none for any other text (a sign, a space, a longer number)."""
    var bytes = value.as_bytes()
    if len(bytes) == 0 or len(bytes) > 9:
        return Optional[Int]()
    var number = 0
    for i in range(len(bytes)):
        var digit = Int(bytes[i])
        if digit < 48 or digit > 57:
            return Optional[Int]()
        number = number * 10 + (digit - 48)
    return Optional[Int](number)


def _fields(bytes: List[UInt8], start: Int) raises TftpError -> List[String]:
    """The NUL-terminated printable ASCII strings of `bytes` from `start`, which must end with a NUL."""
    var end = len(bytes)
    if end <= start or bytes[end - 1] != 0:
        raise TftpError.unterminated()
    end -= 1
    var out = List[String]()
    var field = String()
    for i in range(start, end):
        var byte = Int(bytes[i])
        if byte == 0:
            out.append(field.copy())
            field = String()
        elif byte >= 0x20 and byte < 0x7F:
            field += chr(byte)
        else:
            raise TftpError.not_text()
    out.append(field^)
    return out^


def _seen(names: List[String], name: String) -> Bool:
    """Whether `name` is one of `names`."""
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


def parse_request(bytes: List[UInt8]) raises TftpError -> TftpRequest:
    """Reads a request.

    Raises `TftpError` for a packet that is not a well-formed RRQ or WRQ: the first of these that holds, in the order of
    the Rust: oversized, truncated (under two bytes), not a request, a field with no NUL or that is not text, fewer than
    the two fields (name and mode), an option with no value, an option named twice (the name in lower case).
    """
    if len(bytes) > MAX_REQUEST:
        raise TftpError.oversized(len(bytes))
    if len(bytes) < 2:
        raise TftpError.truncated(len(bytes))
    var op = Int(bytes[0]) * 256 + Int(bytes[1])
    if op != OP_RRQ and op != OP_WRQ:
        raise TftpError.not_request(op)
    var fields = _fields(bytes, 2)
    if len(fields) < 2:
        raise TftpError.truncated(len(bytes))
    var options = TftpOptions.none()
    var seen = List[String]()
    var at = 2
    while at < len(fields):
        var sent = fields[at].copy()
        if at + 1 >= len(fields):
            raise TftpError.no_value(sent)
        var value = fields[at + 1].copy()
        at += 2
        var option = lower_ascii(sent)
        if _seen(seen, option):
            raise TftpError.duplicate_option(option)
        if option == "blksize":
            var size = decimal(value)
            if size and size.value() >= BLKSIZE_MIN and size.value() <= BLKSIZE_MAX:
                options.blksize = Optional[Int](min(size.value(), MAX_BLKSIZE))
            else:
                options.blksize = Optional[Int]()
        elif option == "tsize":
            options.tsize = Bool(decimal(value))
        seen.append(option^)
    return TftpRequest(op == OP_WRQ, fields[0], fields[1], options)


struct ClientPacket(Copyable, Equatable, Movable, Writable):
    """A packet from the client of a transfer."""

    comptime ACK: Int = 0
    """ACK of a block (0 acknowledges the OACK): `block`."""
    comptime ERROR: Int = 1
    """ERROR: the client ends the transfer, with `code` and `message`."""
    comptime ILLEGAL: Int = 2
    """Any other packet, or one too short for its opcode."""

    var kind: Int
    """Which packet this is."""
    var block: Int
    """The block `ACK` acknowledges."""
    var code: Int
    """The code of `ERROR`."""
    var message: String
    """The message of `ERROR`, with anything that is not printable ASCII replaced."""

    def __init__(out self, kind: Int, block: Int, code: Int, message: String):
        self.kind = kind
        self.block = block
        self.code = code
        self.message = message.copy()

    @staticmethod
    def ack(block: Int) -> Self:
        """The ACK of `block`."""
        return Self(Self.ACK, block, 0, String())

    @staticmethod
    def error(code: Int, message: String) -> Self:
        """The ERROR of `code` with `message`."""
        return Self(Self.ERROR, 0, code, message)

    @staticmethod
    def illegal() -> Self:
        """Any other packet."""
        return Self(Self.ILLEGAL, 0, 0, String())

    @staticmethod
    def parse(bytes: List[UInt8]) -> Self:
        """Reads a packet the client of a transfer sent: an ACK is exactly four bytes; an ERROR is at least four, and
        its message is the text up to the first NUL, with each byte that is not printable ASCII read as `?`."""
        if len(bytes) < 4:
            return Self.illegal()
        var op = Int(bytes[0]) * 256 + Int(bytes[1])
        var word = Int(bytes[2]) * 256 + Int(bytes[3])
        if op == OP_ACK and len(bytes) == 4:
            return Self.ack(word)
        if op == OP_ERROR:
            var message = String()
            var at = 4
            while at < len(bytes) and bytes[at] != 0:
                var byte = Int(bytes[at])
                if byte >= 0x20 and byte < 0x7F:
                    message += chr(byte)
                else:
                    message += "?"
                at += 1
            return Self.error(word, message)
        return Self.illegal()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.block == other.block
            and self.code == other.code
            and self.message == other.message
        )

    def write_to(self, mut writer: Some[Writer]):
        """A form for a failed assertion."""
        if self.kind == Self.ACK:
            writer.write("Ack(", self.block, ")")
        elif self.kind == Self.ERROR:
            writer.write("Error { code: ", self.code, ", message: ", debug_str(self.message), " }")
        else:
            writer.write("Illegal")


def data_packet(block: Int, payload: List[UInt8]) -> List[UInt8]:
    """The DATA packet of `block` carrying `payload`."""
    var out = _be16(OP_DATA)
    out.extend(_be16(block))
    out.extend(payload.copy())
    return out^


def _push_pair(mut out: List[UInt8], name: String, value: Int):
    """Appends `name`, a NUL, the decimal `value` and a NUL."""
    out.extend(name.as_bytes())
    out.append(0)
    var text = String(value)
    out.extend(text.as_bytes())
    out.append(0)


def oack(blksize: Optional[Int], tsize: Optional[Int]) -> List[UInt8]:
    """The OACK of the options taken (RFC 2347): `blksize` and `tsize`, in that order, with their values; only those that
    are given."""
    var out = _be16(OP_OACK)
    if blksize:
        _push_pair(out, "blksize", blksize.value())
    if tsize:
        _push_pair(out, "tsize", tsize.value())
    return out^
