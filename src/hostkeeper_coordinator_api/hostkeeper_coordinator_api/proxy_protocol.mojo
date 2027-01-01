# =============================================================================
# proxy_protocol.mojo -- the PROXY protocol header a trusted proxy sends first, and the sources the flag `--heartbeat-proxy-protocol-from` names.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/proxy_protocol.rs. A TCP passthrough in front of the heartbeat listener (a load balancer that does not end
# the TLS) hides the host's address; it can send a PROXY protocol header, version 1 (text) or version 2 (binary), before the handshake, and the listener
# reads it from the connections of the proxies it is told to trust and from no other. `read_header` reads exactly the header and not one byte past it (the
# TLS handshake follows), `version_1` and `version_2` say what a header names, `ProxySource` is one value of the flag (an address or a network) and `Proxies`
# the list of them.
#
# Differences from the Rust, stated:
#   * The Rust reads an `AsyncRead` and the Io refusal carries the `std::io::Error` (`early eof`, `unexpected end of file`, tokio's words). Here the stream is a
#     `ByteSource` whose `read_exact` raises `ProxyRefused.io(reason)`, and the reason is the source's own.
#   * The Rust `ProxySource` holds an `IpAddr`; here it holds the 4 or 16 bytes of the network and its prefix, since komira's `IpAddr` prints and compares no
#     address (`ip_text` writes one the way Rust's `Display` does, for the refusal that names an address and for the text of a peer).
#   * An address of a source is read strictly as the Rust `IpAddr::from_str` reads it: no host name, no brackets, no zone, an IPv4 address of four decimal parts
#     with no leading zero.
# =============================================================================

from net.dns import IpAddr, SockAddr, parse_ip_literal

from hostkeeper_coordinator_api.utf8 import is_utf8, text_of

comptime V1_MAX: Int = 107
"""The longest line of a version 1 header, its `\\r\\n` included (the specification's)."""

comptime _V1_START = "PROXY "
comptime _DIGITS = "0123456789abcdef"


# ---- addresses --------------------------------------------------------------------------------------------------------------


def _octets_of(ip: IpAddr) -> List[UInt8]:
    """The 4 or 16 bytes of `ip` in network order."""
    var out = List[UInt8]()
    if ip.is_ipv4():
        out.append(UInt8(ip.v4_be & 0xFF))
        out.append(UInt8((ip.v4_be >> 8) & 0xFF))
        out.append(UInt8((ip.v4_be >> 16) & 0xFF))
        out.append(UInt8((ip.v4_be >> 24) & 0xFF))
        return out^
    for i in range(16):
        out.append(ip.v6[i])
    return out^


def _ip_from(octets: List[UInt8]) -> IpAddr:
    """The address of 4 or 16 bytes in network order."""
    if len(octets) == 4:
        var packed = UInt32(octets[0]) | (UInt32(octets[1]) << 8) | (UInt32(octets[2]) << 16) | (UInt32(octets[3]) << 24)
        return IpAddr(Int32(2), packed)
    var v6 = SIMD[DType.uint8, 16](0)
    for i in range(16):
        v6[i] = octets[i]
    return IpAddr.from_v6(v6)


def _is_mapped(octets: List[UInt8]) -> Bool:
    """Whether 16 bytes are an IPv4 address written as IPv6 (`::ffff:a.b.c.d`)."""
    if len(octets) != 16:
        return False
    for i in range(10):
        if octets[i] != 0:
            return False
    return octets[10] == 0xFF and octets[11] == 0xFF


def _canonical(octets: List[UInt8]) -> List[UInt8]:
    """The bytes of an address with an IPv4 address written as IPv6 turned into the IPv4 address (the Rust `to_canonical`)."""
    if not _is_mapped(octets):
        return octets.copy()
    var out = List[UInt8]()
    for i in range(12, 16):
        out.append(octets[i])
    return out^


def _masked(octets: List[UInt8], prefix: Int) -> List[UInt8]:
    """`octets` with every bit past the first `prefix` bits cleared."""
    var out = List[UInt8]()
    for i in range(len(octets)):
        var left = prefix - 8 * i
        if left >= 8:
            out.append(octets[i])
        elif left <= 0:
            out.append(0)
        else:
            out.append(octets[i] & UInt8((0xFF << (8 - left)) & 0xFF))
    return out^


def _v4_octets(text: String) -> Optional[List[UInt8]]:
    """The four bytes of an IPv4 address as Rust's `Ipv4Addr::from_str` reads it: four decimal parts, each at most 255, none with a leading zero."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var value = 0
    var digits = 0
    for i in range(len(bytes) + 1):
        var at_end = i == len(bytes)
        if at_end or bytes[i] == 46:
            if digits == 0:
                return Optional[List[UInt8]]()
            out.append(UInt8(value))
            value = 0
            digits = 0
        else:
            var c = Int(bytes[i])
            if c < 48 or c > 57:
                return Optional[List[UInt8]]()
            if digits > 0 and value == 0:
                return Optional[List[UInt8]]()
            value = value * 10 + (c - 48)
            digits += 1
            if value > 255:
                return Optional[List[UInt8]]()
    if len(out) != 4:
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](out^)


def _v6_octets(text: String) -> Optional[List[UInt8]]:
    """The sixteen bytes of an IPv6 address written as `text` (no brackets, no zone)."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 91 or bytes[i] == 93 or bytes[i] == 37:
            return Optional[List[UInt8]]()
    var parsed = Optional[IpAddr]()
    try:
        parsed = parse_ip_literal(text)
    except:
        pass
    if not parsed or not parsed.value().is_ipv6():
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](_octets_of(parsed.value()))


def _ip_octets(text: String) -> Optional[List[UInt8]]:
    """The bytes of the IP address `text` writes: IPv6 when it holds a colon, IPv4 otherwise; none for anything else (a host name, an empty text)."""
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 58:
            return _v6_octets(text)
    return _v4_octets(text)


def _dotted(octets: List[UInt8], at: Int) -> String:
    return String(Int(octets[at])) + "." + String(Int(octets[at + 1])) + "." + String(Int(octets[at + 2])) + "." + String(Int(octets[at + 3]))


def _hex(value: Int) -> String:
    """`value` (below 65536) in lower-case hexadecimal with no leading zero."""
    if value == 0:
        return String("0")
    var alphabet = String(_DIGITS)
    var digits = alphabet.as_bytes()
    var out = List[UInt8]()
    var rest = value
    while rest > 0:
        out.append(digits[rest % 16])
        rest = rest // 16
    var text = String()
    for i in range(len(out) - 1, -1, -1):
        text += chr(Int(out[i]))
    return text^


def ip_text(ip: IpAddr) -> String:
    """The address as Rust's `Display` writes it: dotted decimal for IPv4, shortened lower-case groups for IPv6 (an IPv4 address written as IPv6 ends in dotted decimal)."""
    var octets = _octets_of(ip)
    if len(octets) == 4:
        return _dotted(octets, 0)
    if _is_mapped(octets):
        return "::ffff:" + _dotted(octets, 12)
    var groups = List[Int]()
    for i in range(8):
        groups.append((Int(octets[2 * i]) << 8) | Int(octets[2 * i + 1]))
    var best_start = -1
    var best_len = 0
    var k = 0
    while k < 8:
        if groups[k] == 0:
            var j = k
            while j < 8 and groups[j] == 0:
                j += 1
            if j - k > best_len:
                best_start = k
                best_len = j - k
            k = j
        else:
            k += 1
    if best_len < 2:
        best_start = -1
        best_len = 0
    var out = String()
    var at = 0
    while at < 8:
        if at == best_start:
            out += "::"
            at += best_len
            continue
        if out.byte_length() > 0 and not out.endswith(":"):
            out += ":"
        out += _hex(groups[at])
        at += 1
    return out^


def address_text(address: SockAddr) -> String:
    """The address and port as the text of a peer: `203.0.113.5:40000`, or `[2001:db8::5]:40000` for IPv6."""
    if address.ip.is_ipv4():
        return ip_text(address.ip) + ":" + String(Int(address.port))
    return "[" + ip_text(address.ip) + "]:" + String(Int(address.port))


def _quoted(text: String) -> String:
    """`text` as Rust's `{:?}` writes a string: in double quotes, with `"`, `\\` and the control characters escaped."""
    var out = String('"')
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b == 34:
            out += '\\"'
        elif b == 92:
            out += "\\\\"
        elif b == 10:
            out += "\\n"
        elif b == 13:
            out += "\\r"
        elif b == 9:
            out += "\\t"
        elif b == 0:
            out += "\\0"
        elif b < 32 or b == 127:
            out += "\\u{" + _hex(b) + "}"
        else:
            out += chr(b)
    out += '"'
    return out^


def _slice(text: String, lo: Int, hi: Int) -> String:
    """The bytes `lo` to `hi` of `text`, cut at ASCII bytes, as text."""
    return text_of(text.as_bytes()[lo:hi])


# ---- the sources of the flag --------------------------------------------------------------------------------------------------


struct ProxySourceError(Copyable, Equatable, Movable, Writable):
    """Why a value of `--heartbeat-proxy-protocol-from` is no source; `message` is the refusal, word for word."""

    comptime ADDRESS: UInt8 = 0
    """The address part is no IP address."""
    comptime PREFIX: UInt8 = 1
    """The prefix is no number from 1 to the bits of the address."""
    comptime EVERYTHING: UInt8 = 2
    """A `/0` network, which would trust every source."""
    comptime HOST_BITS: UInt8 = 3
    """Bits are set past the prefix."""
    comptime MAPPED: UInt8 = 4
    """An IPv4 address written as IPv6."""

    var kind: UInt8
    var given: String
    """What the message names: the address part, the prefix part, the whole value, or the canonical text of the mapped address."""

    def __init__(out self, kind: UInt8, given: String):
        self.kind = kind
        self.given = given.copy()

    def message(self) -> String:
        """The refusal as the operator reads it."""
        if self.kind == Self.ADDRESS:
            return _quoted(self.given) + " is no IP address"
        if self.kind == Self.PREFIX:
            return _quoted(self.given) + " is no prefix length of the address (IPv4 1 to 32, IPv6 1 to 128)"
        if self.kind == Self.EVERYTHING:
            return String("a /0 network trusts every source; name the proxy's address or its network")
        if self.kind == Self.HOST_BITS:
            return self.given + " has bits set past its prefix; write the network's address"
        return self.given + " is an IPv4 address written as IPv6; write it as IPv4"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.given == other.given

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


def _prefix_number(text: String) -> Optional[Int]:
    """The number `text` spells when it is decimal digits only and fits a byte (as `u8::from_str` over digits); none otherwise."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return Optional[Int]()
    var value = 0
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c < 48 or c > 57:
            return Optional[Int]()
        value = value * 10 + (c - 48)
        if value > 255:
            return Optional[Int]()
    return Optional[Int](value)


struct ProxySource(Copyable, Equatable, Movable):
    """One value of the flag: a single address or a network, the sources a proxy's connection may come from."""

    var _network: List[UInt8]
    """The 4 or 16 bytes of the network, host bits clear."""
    var _prefix: Int

    def __init__(out self, var network: List[UInt8], prefix: Int):
        self._network = network^
        self._prefix = prefix

    @staticmethod
    def parse(text: String) raises ProxySourceError -> Self:
        """The source `text` names: `192.0.2.10`, `198.51.100.0/24`, `2001:db8::/48`. Refused with the reason when it is none."""
        var bytes = text.as_bytes()
        var slash = -1
        for i in range(len(bytes)):
            if bytes[i] == 47:
                slash = i
                break
        var address = text.copy()
        if slash >= 0:
            address = _slice(text, 0, slash)
        var found = _ip_octets(address)
        if not found:
            raise ProxySourceError(ProxySourceError.ADDRESS, address)
        var network = found.take()
        if _is_mapped(network):
            raise ProxySourceError(ProxySourceError.MAPPED, ip_text(_ip_from(network)))
        var bits = len(network) * 8
        var prefix = bits
        if slash >= 0:
            var given = _slice(text, slash + 1, len(bytes))
            var number = _prefix_number(given)
            if not number or number.value() > bits:
                raise ProxySourceError(ProxySourceError.PREFIX, given)
            prefix = number.value()
            if prefix == 0:
                raise ProxySourceError(ProxySourceError.EVERYTHING, String())
        if not (_masked(network, prefix) == network):
            raise ProxySourceError(ProxySourceError.HOST_BITS, text)
        return Self(network^, prefix)

    def contains(self, ip: IpAddr) -> Bool:
        """Whether `ip` is the source or in its network; an IPv4 address written as IPv6 is the IPv4 address."""
        var octets = _canonical(_octets_of(ip))
        if len(octets) != len(self._network):
            return False
        return _masked(octets, self._prefix) == self._network

    def __eq__(self, other: Self) -> Bool:
        return self._prefix == other._prefix and self._network == other._network

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Proxies(Copyable, Movable):
    """The sources of the proxies a listener reads a header from: none, for a listener that reads none."""

    var _sources: List[ProxySource]

    def __init__(out self):
        """No source: no connection is read for a header."""
        self._sources = List[ProxySource]()

    def __init__(out self, var sources: List[ProxySource]):
        self._sources = sources^

    def trusts(self, remote: Optional[SockAddr]) -> Bool:
        """Whether a connection from `remote` is read for a header: its address is one of the sources. A connection with no address never is."""
        if not remote:
            return False
        for i in range(len(self._sources)):
            if self._sources[i].contains(remote.value().ip):
                return True
        return False


# ---- the header -----------------------------------------------------------------------------------------------------------------


struct ProxyRefused(Copyable, Equatable, Movable, Writable):
    """Why a connection from a trusted proxy is refused before its handshake; `message` is the line the listener logs."""

    comptime NO_HEADER: UInt8 = 0
    """The connection does not start with a header."""
    comptime MALFORMED: UInt8 = 1
    """The header breaks the specification in the way `detail` says."""
    comptime IO: UInt8 = 2
    """The connection ended or failed before the header did; `detail` is the stream's reason."""

    var kind: UInt8
    var detail: String

    def __init__(out self, kind: UInt8, detail: String):
        self.kind = kind
        self.detail = detail.copy()

    @staticmethod
    def no_header() -> Self:
        return Self(Self.NO_HEADER, String())

    @staticmethod
    def malformed(reason: String) -> Self:
        """A header that breaks the specification: `reason` completes `the PROXY protocol header `."""
        return Self(Self.MALFORMED, reason)

    @staticmethod
    def io(reason: String) -> Self:
        """A stream that ended or failed inside the header, for `reason`."""
        return Self(Self.IO, reason)

    def message(self) -> String:
        if self.kind == Self.NO_HEADER:
            return String("the connection does not start with a PROXY protocol header")
        if self.kind == Self.MALFORMED:
            return "the PROXY protocol header " + self.detail
        return "the PROXY protocol header could not be read: " + self.detail

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


trait ByteSource:
    """The connection's bytes, read exactly: what `read_header` asks for and no more."""

    def read_exact(mut self, n: Int) raises ProxyRefused -> List[UInt8]:
        """Exactly `n` bytes, or the refusal with the stream's reason when it ends or fails first."""
        ...


def _is_v2_signature(start: List[UInt8]) -> Bool:
    var signature: List[UInt8] = [0x0D, 0x0A, 0x0D, 0x0A, 0x00, 0x0D, 0x0A, 0x51, 0x55, 0x49, 0x54, 0x0A]
    return len(start) == 12 and start == signature


def _starts_with_proxy(start: List[UInt8]) -> Bool:
    var text = String(_V1_START)
    var want = text.as_bytes()
    if len(start) < len(want):
        return False
    for i in range(len(want)):
        if start[i] != want[i]:
            return False
    return True


def _ends_with_crlf(line: List[UInt8]) -> Bool:
    var n = len(line)
    return n >= 2 and line[n - 2] == 13 and line[n - 1] == 10


def read_header[S: ByteSource](mut stream: S) raises ProxyRefused -> Optional[SockAddr]:
    """Reads the header `stream` starts with, and nothing past it: the address it names, or none when it names none (the proxy's own connection, or a
    source with no IP address)."""
    var start = stream.read_exact(12)
    if _is_v2_signature(start):
        var fixed = stream.read_exact(4)
        var length = (Int(fixed[2]) << 8) | Int(fixed[3])
        var addresses = stream.read_exact(length)
        return version_2(fixed[0], fixed[1], Span(addresses))
    if not _starts_with_proxy(start):
        raise ProxyRefused.no_header()
    var line = start^
    while not _ends_with_crlf(line):
        if len(line) == V1_MAX:
            raise ProxyRefused.malformed("is longer than 107 bytes")
        var next = stream.read_exact(1)
        line.append(next[0])
    return version_1(Span(line))


def version_2(version_command: UInt8, family: UInt8, addresses: Span[UInt8, _]) raises ProxyRefused -> Optional[SockAddr]:
    """The source a version 2 header names, from its version and command byte, its family byte and the bytes of its addresses (TLVs after them are skipped)."""
    if (version_command >> 4) != 2:
        raise ProxyRefused.malformed("is of a version other than 2")
    var command = version_command & 0x0F
    if command == 0x0:
        return Optional[SockAddr]()
    if command != 0x1:
        raise ProxyRefused.malformed("has a command other than LOCAL and PROXY")
    if family == 0x11:
        if len(addresses) < 10:
            raise ProxyRefused.malformed("is shorter than its IPv4 addresses")
        var ip = List[UInt8]()
        for i in range(4):
            ip.append(addresses[i])
        var port = (UInt16(addresses[8]) << 8) | UInt16(addresses[9])
        return Optional[SockAddr](SockAddr(_ip_from(ip), port))
    if family == 0x21:
        if len(addresses) < 34:
            raise ProxyRefused.malformed("is shorter than its IPv6 addresses")
        var ip = List[UInt8]()
        for i in range(16):
            ip.append(addresses[i])
        var port = (UInt16(addresses[32]) << 8) | UInt16(addresses[33])
        return Optional[SockAddr](SockAddr(_ip_from(ip), port))
    if family == 0x00 or family == 0x31:
        return Optional[SockAddr]()
    raise ProxyRefused.malformed("names a family and protocol other than a stream over IPv4, IPv6 or UNIX")


def _fields(text: String) -> List[String]:
    """`text` split at each single space, empty fields kept (Rust's `split(' ')`)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var from_ = 0
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == 32:
            out.append(_slice(text, from_, i))
            from_ = i + 1
    return out^


def _port(text: String) -> Optional[Int]:
    """The number `text` spells when it is decimal digits only and below 65536."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return Optional[Int]()
    var value = 0
    for i in range(len(bytes)):
        var c = Int(bytes[i])
        if c < 48 or c > 57:
            return Optional[Int]()
        value = value * 10 + (c - 48)
        if value > 65535:
            return Optional[Int]()
    return Optional[Int](value)


def _ports(source: String, destination: String) raises ProxyRefused -> UInt16:
    """The source port of a version 1 header, both ports being decimal numbers below 65536."""
    var from_ = _port(source)
    var to = _port(destination)
    if not from_ or not to:
        raise ProxyRefused.malformed("names a port that is no number from 0 to 65535")
    return UInt16(from_.value())


def _v6_strict(text: String) -> Optional[List[UInt8]]:
    """The bytes of `text` when it is an IPv6 address and holds a colon (an IPv4 text is refused)."""
    var bytes = text.as_bytes()
    var has_colon = False
    for i in range(len(bytes)):
        if bytes[i] == 58:
            has_colon = True
    if not has_colon:
        return Optional[List[UInt8]]()
    return _v6_octets(text)


def version_1(line: Span[UInt8, _]) raises ProxyRefused -> Optional[SockAddr]:
    """The source a version 1 header names, from the whole line, its `\\r\\n` included."""
    var n = len(line)
    if n < 2 or line[n - 2] != 13 or line[n - 1] != 10 or not is_utf8(line[0 : n - 2]):
        raise ProxyRefused.malformed("is no line of text")
    var fields = _fields(text_of(line[0 : n - 2]))
    if len(fields) >= 2 and fields[0] == "PROXY" and fields[1] == "UNKNOWN":
        return Optional[SockAddr]()
    if len(fields) == 6 and fields[0] == "PROXY" and fields[1] == "TCP4":
        var source = _v4_octets(fields[2])
        var destination = _v4_octets(fields[3])
        if not source or not destination:
            raise ProxyRefused.malformed("names an address that is no IPv4 address")
        var port = _ports(fields[4], fields[5])
        return Optional[SockAddr](SockAddr(_ip_from(source.value()), port))
    if len(fields) == 6 and fields[0] == "PROXY" and fields[1] == "TCP6":
        var source = _v6_strict(fields[2])
        var destination = _v6_strict(fields[3])
        if not source or not destination:
            raise ProxyRefused.malformed("names an address that is no IPv6 address")
        var port = _ports(fields[4], fields[5])
        return Optional[SockAddr](SockAddr(_ip_from(source.value()), port))
    raise ProxyRefused.malformed("is not `PROXY TCP4`, `PROXY TCP6` or `PROXY UNKNOWN` and its fields")
