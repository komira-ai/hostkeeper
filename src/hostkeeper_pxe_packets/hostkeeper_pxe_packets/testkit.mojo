# =============================================================================
# testkit.mojo -- packets as a client sends them, built byte by byte, and a reader of the options of a reply.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/tests/packets/build.rs, which the tests of this package (and of `pxe`, which
# serves these packets) share: the constants of the tests (the server, the router, the offered address, the two MACs, the two
# vendor classes, the message types a client sends), `DhcpClient` (a client's packet field by field, so that a test can
# break any field), `both_sets`, `answers`, `service`, `proxy` and `reply_of`, and `reply_options`, which reads the options
# of a reply here and not with `Packet.parse`, so that a test of the crate's reader and writer is not held to the crate's own
# reading. Helpers for bytes (`bs`, `text`, `be16`, `cat`, `assert_bytes`) are here too.
#
# Where this differs from the Rust: the options a `DhcpClient` holds are two lists (the codes, and the values), in order;
# `with` is `plus` (`with` is a Mojo keyword); a panic of a Rust helper is a raised `Error`; `reply_options` gives an
# `OptionList`.
# =============================================================================

from std.testing import assert_equal
from hostkeeper_wire import Platform

from hostkeeper_pxe_packets.arch import BootSets
from hostkeeper_pxe_packets.dhcp import DhcpService, Mode, Outcome, Port, Reply, Server
from hostkeeper_pxe_packets.ipv4 import Ipv4
from hostkeeper_pxe_packets.mac import Mac
from hostkeeper_pxe_packets.mac_map import AnswerSet

comptime HTTP_PORT: Int = 8080
"""The HTTP port of every test."""

comptime DISCOVER: Int = 1
"""The DHCP message type DISCOVER."""
comptime REQUEST: Int = 3
"""The DHCP message type REQUEST."""
comptime RELEASE: Int = 7
"""The DHCP message type RELEASE."""
comptime INFORM: Int = 8
"""The DHCP message type INFORM."""


def server() -> Ipv4:
    """The server of every test: a documentation address, 192.0.2.10."""
    return Ipv4.of(192, 0, 2, 10)


def router() -> Ipv4:
    """Another DHCP server: the router, 192.0.2.1."""
    return Ipv4.of(192, 0, 2, 1)


def offered() -> Ipv4:
    """The address the router offers, 192.0.2.77."""
    return Ipv4.of(192, 0, 2, 77)


def recorded() -> Mac:
    """The MAC of the record of the tests, 0c:c4:7a:1f:ab:02."""
    return Mac.of(0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x02)


def enrolled() -> Mac:
    """Another MAC, 0c:c4:7a:1f:ab:03."""
    return Mac.of(0x0C, 0xC4, 0x7A, 0x1F, 0xAB, 0x03)


def bs(*values: Int) -> List[UInt8]:
    """The bytes given, each 0 to 255."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def text(value: String) -> List[UInt8]:
    """The bytes of `value`."""
    var out = List[UInt8]()
    out.extend(value.as_bytes())
    return out^


def be16(value: Int) -> List[UInt8]:
    """`value` (0 to 65535) as two bytes, the high one first."""
    return bs(value // 256, value % 256)


def cat(first: List[UInt8], second: List[UInt8]) -> List[UInt8]:
    """The bytes of `first` and then those of `second`."""
    var out = first.copy()
    out.extend(second.copy())
    return out^


def zeros(count: Int) -> List[UInt8]:
    """`count` zero bytes."""
    return List[UInt8](length=count, fill=0)


def pxe_class() -> List[UInt8]:
    """The vendor class of a PXE client of architecture 7."""
    return text("PXEClient:Arch:00007:UNDI:003016")


def http_class() -> List[UInt8]:
    """The vendor class of an HTTP boot client of architecture 16."""
    return text("HTTPClient:Arch:00016:UNDI:003001")


def assert_bytes(got: List[UInt8], want: List[UInt8], what: String) raises:
    """Fails unless the two lists hold the same bytes, naming the first byte that differs."""
    assert_equal(len(got), len(want), what + ": the length")
    for i in range(len(got)):
        assert_equal(Int(got[i]), Int(want[i]), what + ": the byte at " + String(i))


def slice_of(bytes: List[UInt8], first: Int, end: Int) -> List[UInt8]:
    """The bytes of `bytes` from `first` up to, not including, `end`."""
    var out = List[UInt8]()
    for i in range(first, end):
        out.append(bytes[i])
    return out^


struct DhcpClient(Copyable, Movable):
    """A client's packet, field by field."""

    var op: Int
    """The `op` field."""
    var htype: Int
    """The `htype` field."""
    var hlen: Int
    """The `hlen` field."""
    var xid: List[UInt8]
    """The `xid` field, four bytes."""
    var flags: List[UInt8]
    """The `flags` field, two bytes."""
    var ciaddr: Ipv4
    """The `ciaddr` field."""
    var giaddr: Ipv4
    """The `giaddr` field."""
    var mac: Mac
    """The first six bytes of `chaddr`."""
    var cookie: List[UInt8]
    """The magic cookie, four bytes."""
    var codes: List[Int]
    """The codes of the options, in order."""
    var values: List[List[UInt8]]
    """The values of the options, in order, each written as code, length, value."""
    var end: Bool
    """Whether the end option follows the options."""

    def __init__(out self, message_type: Int, mac: Mac):
        """A packet of `message_type` from `mac`, with no other option."""
        self.op = 1
        self.htype = 1
        self.hlen = 6
        self.xid = bs(0xDE, 0xAD, 0xBE, 0xEF)
        self.flags = bs(0x80, 0x00)
        self.ciaddr = Ipv4.unspecified()
        self.giaddr = Ipv4.unspecified()
        self.mac = mac
        self.cookie = bs(99, 130, 83, 99)
        self.codes = List[Int]()
        self.values = List[List[UInt8]]()
        self.codes.append(53)
        self.values.append(bs(message_type))
        self.end = True

    @staticmethod
    def discover(mac: Mac, vendor_class: List[UInt8], arch: Int) -> Self:
        """A PXE client's DISCOVER: vendor class `vendor_class`, option 93 `arch`."""
        return Self(DISCOVER, mac).plus(60, vendor_class).plus(93, be16(arch))

    @staticmethod
    def proxy_request(mac: Mac, vendor_class: List[UInt8], arch: Int) -> Self:
        """A PXE client's REQUEST to the proxy on UDP 4011, from the address the router gave."""
        var packet = Self(REQUEST, mac).plus(60, vendor_class).plus(93, be16(arch))
        packet.ciaddr = offered()
        packet.flags = bs(0, 0)
        return packet^

    @staticmethod
    def selecting(mac: Mac) -> Self:
        """A selecting REQUEST, broadcast to the router: options 50 and 54."""
        return Self(REQUEST, mac).plus(50, offered().octets()).plus(54, router().octets())

    def plus(self, code: Int, value: List[UInt8]) -> Self:
        """This packet with the option `code` of `value` appended."""
        var out = self.copy()
        out.codes.append(code)
        out.values.append(value.copy())
        return out^

    def without(self, code: Int) -> Self:
        """This packet with every option `code` removed."""
        var out = self.copy()
        out.codes = List[Int]()
        out.values = List[List[UInt8]]()
        for i in range(len(self.codes)):
            if self.codes[i] != code:
                out.codes.append(self.codes[i])
                out.values.append(self.values[i].copy())
        return out^

    def bytes(self) -> List[UInt8]:
        """The packet as a client sends it: 236 bytes of header, the cookie, the options, and the end option."""
        var out = zeros(236)
        out[0] = UInt8(self.op)
        out[1] = UInt8(self.htype)
        out[2] = UInt8(self.hlen)
        var ciaddr = self.ciaddr.octets()
        var giaddr = self.giaddr.octets()
        var chaddr = self.mac.octets()
        for i in range(4):
            out[4 + i] = self.xid[i]
            out[12 + i] = ciaddr[i]
            out[24 + i] = giaddr[i]
        out[10] = self.flags[0]
        out[11] = self.flags[1]
        for i in range(6):
            out[28 + i] = chaddr[i]
        out.extend(self.cookie.copy())
        for i in range(len(self.codes)):
            out.append(UInt8(self.codes[i]))
            out.append(UInt8(len(self.values[i])))
            out.extend(self.values[i].copy())
        if self.end:
            out.append(255)
        return out^


def both_sets() raises -> BootSets:
    """Both boot sets."""
    var platforms = List[Platform]()
    platforms.append(Platform.LINUX_X86_64)
    platforms.append(Platform.LINUX_ARM64)
    return BootSets.new(platforms)


def answers(platform: Optional[Platform]) -> AnswerSet:
    """The answer set of the recorded MAC with `platform`."""
    var out = AnswerSet()
    out.put(recorded(), platform.copy())
    return out^


def service(mode: Mode) -> DhcpService:
    """A service of `mode` naming the test server."""
    return DhcpService(mode, Server(server(), HTTP_PORT))


def proxy(port: Port, packet: DhcpClient, aset: AnswerSet) raises -> Outcome:
    """The proxy-mode outcome of `packet` on `port`, against `aset` and both boot sets."""
    var dhcp = service(Mode.PROXY)
    return dhcp.on_packet(port, packet.bytes(), aset, both_sets())


def reply_of(outcome: Outcome) raises -> Reply:
    """The reply of an outcome that must be one."""
    if outcome.kind != Outcome.REPLY:
        raise Error("expected a reply, got " + String(outcome))
    return outcome.reply.copy()


struct OptionList(Copyable, Movable):
    """The options of a reply, in order, each with its code and its value."""

    var codes: List[Int]
    """The codes, in order."""
    var values: List[List[UInt8]]
    """The values, in order. Parts of a split option stay separate entries."""

    def __init__(out self):
        """No option."""
        self.codes = List[Int]()
        self.values = List[List[UInt8]]()

    def contains(self, code: Int, value: List[UInt8]) -> Bool:
        """Whether an option `code` of exactly `value` is there."""
        for i in range(len(self.codes)):
            if self.codes[i] == code and len(self.values[i]) == len(value):
                var same = True
                for j in range(len(value)):
                    if self.values[i][j] != value[j]:
                        same = False
                if same:
                    return True
        return False

    def has(self, code: Int) -> Bool:
        """Whether any option `code` is there."""
        for i in range(len(self.codes)):
            if self.codes[i] == code:
                return True
        return False


def reply_options(bytes: List[UInt8]) raises -> OptionList:
    """The options of a reply, in order, read here and not by the crate: from byte 240, stopping at the end option, skipping
    pad; fails unless the cookie is there and only zero bytes follow the end option."""
    assert_bytes(slice_of(bytes, 236, 240), bs(99, 130, 83, 99), "the magic cookie")
    var out = OptionList()
    var at = 240
    while True:
        var code = Int(bytes[at])
        if code == 255:
            break
        if code == 0:
            at += 1
        else:
            var length = Int(bytes[at + 1])
            out.codes.append(code)
            out.values.append(slice_of(bytes, at + 2, at + 2 + length))
            at += 2 + length
    for i in range(at + 1, len(bytes)):
        if bytes[i] != 0:
            raise Error("only padding follows the end option")
    return out^
