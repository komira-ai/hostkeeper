# =============================================================================
# test_proxy_protocol.mojo -- the PROXY protocol header and the sources of `--heartbeat-proxy-protocol-from`, without a listener.
# =============================================================================
#
# Proves what a source matches, why a value is refused (the text, word for word), what each header names, that reading a header
# takes nothing past it, and why a stream without a whole header is refused. The port of crates/hostkeeper-coordinator/src/
# proxy_protocol_tests.rs:
#
#   a_source_contains_its_address_or_the_addresses_of_its_network
#   a_value_that_is_no_source_is_refused_with_its_reason
#   only_a_peer_among_the_sources_is_trusted
#   a_version_2_header_names_its_source_or_none_or_is_refused
#   a_version_1_header_names_its_source_or_none_or_is_refused
#   reading_a_header_takes_nothing_past_it
#   a_stream_without_a_whole_header_is_refused
#
# and two tests of its own (the source port of a version 2 header read from the source's bytes and not the destination's, with the
# boundary of its length; a prefix written with a leading zero and the mapped check before the prefix).
#
# Differences from the Rust, stated:
#
# - The Rust reads a tokio duplex pipe; here the stream is `ScriptedBytes` (a `ByteSource` over a list of bytes) that says what is left.
#   Its Io reasons are the double's own: `early eof` for a read of more than one byte that finds the stream short and `unexpected end of file`
#   for the one byte a version 1 line is read with, the two words tokio uses; the Mojo reader's own reasons are the production source's
#   to choose, so the tests pin the text up to the reason and the double's reason after it.
# - The log lines of the listener (`a connection from a trusted proxy was refused`) are not read: the logger has no capture here.
# - The connection tests of proxy_protocol_listen_tests.rs are in test_listen_loopback (a listener on loopback with a header sent first).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from net.dns import IpAddr, SockAddr, parse_ip_literal
from net.tcp import parse_sock_addr

from hostkeeper_coordinator_api.proxy_protocol import (
    ByteSource,
    Proxies,
    ProxyRefused,
    ProxySource,
    ProxySourceError,
    read_header,
    version_1,
    version_2,
)

comptime _HEADER = "the PROXY protocol header "
"""What every Malformed refusal starts with."""

comptime _HELLO = "\x16\x03\x01\x02\x00rest of the handshake"
"""What a TLS handshake starts with: the bytes a header read must leave whole."""


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var src = text.as_bytes()
    for i in range(len(src)):
        out.append(src[i])
    return out^


def _ip(text: String) raises -> IpAddr:
    var parsed = parse_ip_literal(text)
    if not parsed:
        raise Error("not an IP address: " + text)
    return parsed.value()


def _socket(text: String) raises -> SockAddr:
    return parse_sock_addr(text)


def _same_ip(a: IpAddr, b: IpAddr) -> Bool:
    if a.family != b.family:
        return False
    if a.is_ipv4():
        return a.v4_be == b.v4_be
    for i in range(16):
        if a.v6[i] != b.v6[i]:
            return False
    return True


def _named(got: Optional[SockAddr], want: Optional[SockAddr]) -> Bool:
    """Whether `got` names the same source as `want`, or both name none."""
    if not got and not want:
        return True
    if not got or not want:
        return False
    var a = got.value()
    var b = want.value()
    return a.port == b.port and _same_ip(a.ip, b.ip)


def _source(text: String) raises -> ProxySource:
    return ProxySource.parse(text)


def _refused(text: String) raises -> ProxySourceError:
    """The refusal of a value of the flag; raises when the value is taken."""
    var caught = Optional[ProxySourceError]()
    try:
        _ = ProxySource.parse(text)
    except e:
        caught = Optional[ProxySourceError](e.copy())
    if not caught:
        raise Error("a source was made of " + text)
    return caught.take()


def _be16(value: Int) -> List[UInt8]:
    return [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]


def _v2(version_command: UInt8, family: UInt8, addresses: List[UInt8]) -> List[UInt8]:
    """A version 2 header: the signature, `version_command`, `family`, the length of `addresses`, then `addresses`."""
    var out = List[UInt8]()
    var signature: List[UInt8] = [0x0D, 0x0A, 0x0D, 0x0A, 0x00, 0x0D, 0x0A, 0x51, 0x55, 0x49, 0x54, 0x0A]
    out.extend(signature.copy())
    out.append(version_command)
    out.append(family)
    out.extend(_be16(len(addresses)))
    out.extend(addresses.copy())
    return out^


def _octets4(ip: IpAddr) -> List[UInt8]:
    """The four bytes of an IPv4 address in network order (komira packs the first octet lowest)."""
    return [
        UInt8(ip.v4_be & 0xFF),
        UInt8((ip.v4_be >> 8) & 0xFF),
        UInt8((ip.v4_be >> 16) & 0xFF),
        UInt8((ip.v4_be >> 24) & 0xFF),
    ]


def _tcp4(source: SockAddr, destination: SockAddr) -> List[UInt8]:
    """The addresses of a version 2 header of TCP over IPv4: both addresses, then both ports."""
    var out = _octets4(source.ip)
    out.extend(_octets4(destination.ip))
    out.extend(_be16(Int(source.port)))
    out.extend(_be16(Int(destination.port)))
    return out^


def _tcp6(source: SockAddr, destination: SockAddr) -> List[UInt8]:
    """The addresses of a version 2 header of TCP over IPv6."""
    var out = List[UInt8]()
    for i in range(16):
        out.append(source.ip.v6[i])
    for i in range(16):
        out.append(destination.ip.v6[i])
    out.extend(_be16(Int(source.port)))
    out.extend(_be16(Int(destination.port)))
    return out^


def _head(addresses: List[UInt8], count: Int) -> List[UInt8]:
    """The first `count` bytes of `addresses`."""
    var out = List[UInt8]()
    for i in range(count):
        out.append(addresses[i])
    return out^


def _line(text: String) -> List[UInt8]:
    return _bytes(text + "\r\n")


def _v2_reason(version_command: UInt8, family: UInt8, addresses: List[UInt8]) raises -> String:
    """The text version_2 refuses the header with (the whole Malformed text), or an empty string when it names a source or none."""
    try:
        _ = version_2(version_command, family, Span(addresses))
    except e:
        return e.message()
    return String()


def _v1_reason(line: List[UInt8]) raises -> String:
    try:
        _ = version_1(Span(line))
    except e:
        return e.message()
    return String()


struct ScriptedBytes(ByteSource, Movable):
    """The bytes a connection sends, read as the listener reads them; what a refusal leaves unread is `rest`."""

    var data: List[UInt8]
    var at: Int

    def __init__(out self, var data: List[UInt8]):
        self.data = data^
        self.at = 0

    def read_exact(mut self, n: Int) raises ProxyRefused -> List[UInt8]:
        if self.at + n > len(self.data):
            self.at = len(self.data)
            if n == 1:
                raise ProxyRefused.io("unexpected end of file")
            raise ProxyRefused.io("early eof")
        var out = List[UInt8]()
        for i in range(n):
            out.append(self.data[self.at + i])
        self.at += n
        return out^

    def rest(self) -> List[UInt8]:
        var out = List[UInt8]()
        for i in range(self.at, len(self.data)):
            out.append(self.data[i])
        return out^


def _read_all(sent: List[UInt8]) raises -> Tuple[Optional[SockAddr], String, List[UInt8]]:
    """What `read_header` makes of `sent`: the source it names, the text it refused with ("" when it did not), and the bytes it left."""
    var stream = ScriptedBytes(sent.copy())
    var named = Optional[SockAddr]()
    var why = String()
    try:
        named = read_header(stream)
    except e:
        why = e.message()
    return (named, why^, stream.rest())


def _reason(sent: List[UInt8]) raises -> String:
    return _read_all(sent)[1]


def test_a_source_contains_its_address_or_the_addresses_of_its_network() raises:
    """Proves: a single address trusts that address only, written as IPv4 or as the IPv4 address written as IPv6 a dual-stack listener names a peer by; a network trusts each address in it and none outside it nor of the other family; `/32` and `/128` are single addresses."""
    var one = _source("192.0.2.10")
    assert_true(one.contains(_ip("192.0.2.10")))
    assert_true(one.contains(_ip("::ffff:192.0.2.10")))
    assert_false(one.contains(_ip("192.0.2.11")))
    assert_false(one.contains(_ip("2001:db8::1")))
    assert_true(_source("192.0.2.10/32") == one)

    var network = _source("192.0.2.0/24")
    assert_true(network.contains(_ip("192.0.2.0")))
    assert_true(network.contains(_ip("192.0.2.255")))
    assert_false(network.contains(_ip("198.51.100.1")))

    var v6 = _source("2001:db8::/48")
    assert_true(v6.contains(_ip("2001:db8:0:ffff::5")))
    assert_false(v6.contains(_ip("2001:db8:1::1")))
    assert_false(v6.contains(_ip("192.0.2.1")))

    var host6 = _source("2001:db8::1")
    assert_true(host6.contains(_ip("2001:db8::1")))
    assert_false(host6.contains(_ip("2001:db8::2")))
    assert_true(_source("2001:db8::1/128") == host6)
    assert_false(_source("192.0.2.10") == _source("192.0.2.11"))
    assert_false(_source("192.0.2.0/24") == _source("192.0.2.0/25"))


# Catches: a `/0` (or a typo such as `/` or `/+8`) that would trust every peer to name any address it likes.
def test_a_value_that_is_no_source_is_refused_with_its_reason() raises:
    """Proves: each value that is no source is refused with the reason, word for word: no address, a prefix that is no number of the family's bits, `/0`, bits past the prefix, and an IPv4 address written as IPv6."""
    var no_address = _refused("proxy.example")
    assert_equal(no_address.kind, ProxySourceError.ADDRESS)
    assert_equal(no_address.message(), '"proxy.example" is no IP address')

    var too_long = _refused("192.0.2.0/33")
    assert_equal(too_long.kind, ProxySourceError.PREFIX)
    assert_equal(too_long.message(), '"33" is no prefix length of the address (IPv4 1 to 32, IPv6 1 to 128)')
    assert_equal(_refused("192.0.2.0/+8").kind, ProxySourceError.PREFIX)
    assert_equal(_refused("192.0.2.0/+8").message(), '"+8" is no prefix length of the address (IPv4 1 to 32, IPv6 1 to 128)')
    assert_equal(_refused("192.0.2.0/").kind, ProxySourceError.PREFIX)
    assert_equal(_refused("192.0.2.0/").message(), '"" is no prefix length of the address (IPv4 1 to 32, IPv6 1 to 128)')
    assert_equal(_refused("2001:db8::/129").kind, ProxySourceError.PREFIX)

    var everything = _refused("0.0.0.0/0")
    assert_equal(everything.kind, ProxySourceError.EVERYTHING)
    assert_equal(everything.message(), "a /0 network trusts every source; name the proxy's address or its network")
    assert_equal(_refused("::/0").kind, ProxySourceError.EVERYTHING)

    var host_bits = _refused("192.0.2.10/24")
    assert_equal(host_bits.kind, ProxySourceError.HOST_BITS)
    assert_equal(host_bits.message(), "192.0.2.10/24 has bits set past its prefix; write the network's address")
    assert_equal(_refused("2001:db8::1/64").kind, ProxySourceError.HOST_BITS)
    assert_equal(_refused("2001:db8::1/64").message(), "2001:db8::1/64 has bits set past its prefix; write the network's address")

    var mapped = _refused("::ffff:192.0.2.10")
    assert_equal(mapped.kind, ProxySourceError.MAPPED)
    assert_equal(mapped.message(), "::ffff:192.0.2.10 is an IPv4 address written as IPv6; write it as IPv4")


def test_only_a_peer_among_the_sources_is_trusted() raises:
    """Proves: a connection is read for a header only when its peer is one of the sources; one with no peer address never is, and with no source none is."""
    var sources = List[ProxySource]()
    sources.append(_source("192.0.2.10"))
    sources.append(_source("198.51.100.0/24"))
    var proxies = Proxies(sources^)
    assert_true(proxies.trusts(Optional[SockAddr](_socket("192.0.2.10:443"))))
    assert_true(proxies.trusts(Optional[SockAddr](_socket("198.51.100.7:1"))))
    assert_true(proxies.trusts(Optional[SockAddr](_socket("[::ffff:192.0.2.10]:443"))))
    assert_false(proxies.trusts(Optional[SockAddr](_socket("192.0.2.11:443"))))
    assert_false(proxies.trusts(Optional[SockAddr]()))
    assert_false(Proxies().trusts(Optional[SockAddr](_socket("192.0.2.10:443"))))


def test_a_version_2_header_names_its_source_or_none_or_is_refused() raises:
    """Proves: a version 2 `PROXY` header of TCP names its source address and port, over IPv4 and IPv6, with TLVs after the addresses; `LOCAL`, `AF_UNSPEC` and a stream over `AF_UNIX` name none; another version, another command, a datagram family and addresses cut short are refused, each with its reason."""
    var from_ = _socket("203.0.113.5:40000")
    var to = _socket("192.0.2.10:443")
    var plain = _tcp4(from_, to)
    assert_true(_named(version_2(0x21, 0x11, Span(plain)), Optional[SockAddr](from_)))
    var with_tlvs = _tcp4(from_, to)
    with_tlvs.extend([UInt8(0x04), 0x00, 0x01, 0xAA])
    assert_true(_named(version_2(0x21, 0x11, Span(with_tlvs)), Optional[SockAddr](from_)))

    var from6 = _socket("[2001:db8::5]:40000")
    var to6 = _socket("[2001:db8::10]:443")
    var plain6 = _tcp6(from6, to6)
    assert_true(_named(version_2(0x21, 0x21, Span(plain6)), Optional[SockAddr](from6)))

    var none = List[UInt8]()
    var zeros = List[UInt8](length=216, fill=UInt8(0))
    assert_true(_named(version_2(0x20, 0x11, Span(plain)), Optional[SockAddr]()))
    assert_true(_named(version_2(0x20, 0x00, Span(none)), Optional[SockAddr]()))
    assert_true(_named(version_2(0x21, 0x00, Span(none)), Optional[SockAddr]()))
    assert_true(_named(version_2(0x21, 0x31, Span(zeros)), Optional[SockAddr]()))

    assert_equal(_v2_reason(0x11, 0x11, plain), _HEADER + "is of a version other than 2")
    assert_equal(_v2_reason(0x22, 0x11, plain), _HEADER + "has a command other than LOCAL and PROXY")
    assert_equal(
        _v2_reason(0x21, 0x12, plain),
        _HEADER + "names a family and protocol other than a stream over IPv4, IPv6 or UNIX",
    )
    assert_equal(_v2_reason(0x21, 0x11, _head(plain, 9)), _HEADER + "is shorter than its IPv4 addresses")
    assert_equal(_v2_reason(0x21, 0x21, _head(plain6, 15)), _HEADER + "is shorter than its IPv6 addresses")
    assert_equal(_v2_reason(0x21, 0x21, _head(plain6, 33)), _HEADER + "is shorter than its IPv6 addresses")


# Catches: a reader that takes the destination's port as the source's, so every connection through a proxy names port 443.
def test_a_version_2_header_names_the_source_port_and_ignores_the_destination() raises:
    """Proves: the source port of a version 2 header is the source's (bytes 8 and 9 of the IPv4 addresses, 32 and 33 of the IPv6 ones) and the destination's port and address are ignored."""
    var a = _tcp4(_socket("203.0.113.5:40000"), _socket("192.0.2.10:443"))
    var b = _tcp4(_socket("203.0.113.5:40000"), _socket("198.51.100.1:9"))
    var got_a = version_2(0x21, 0x11, Span(a))
    var got_b = version_2(0x21, 0x11, Span(b))
    assert_true(_named(got_a, Optional[SockAddr](_socket("203.0.113.5:40000"))))
    assert_true(_named(got_b, Optional[SockAddr](_socket("203.0.113.5:40000"))))
    var six_a = _tcp6(_socket("[2001:db8::5]:1"), _socket("[2001:db8::10]:65535"))
    assert_true(_named(version_2(0x21, 0x21, Span(six_a)), Optional[SockAddr](_socket("[2001:db8::5]:1"))))
    # The source's port ends at byte 10 of the IPv4 addresses (the Rust reads `addresses.get(..10)`): ten bytes are whole, one byte short of the source's port is not.
    assert_equal(_v2_reason(0x21, 0x11, _head(a, 9)), _HEADER + "is shorter than its IPv4 addresses")
    var ten = _head(a, 10)
    assert_equal(_v2_reason(0x21, 0x11, ten), String())
    assert_true(_named(version_2(0x21, 0x11, Span(ten)), Optional[SockAddr](_socket("203.0.113.5:40000"))))


def test_a_version_1_header_names_its_source_or_none_or_is_refused() raises:
    """Proves: a version 1 header names its source over `TCP4` and `TCP6`; `UNKNOWN` names none whatever follows; a line without its `\r\n` or that is not UTF-8, an address of the other family, a port that is no decimal number below 65536, a field too many or too few and another protocol are refused, each with its reason."""
    assert_true(
        _named(
            version_1(Span(_line("PROXY TCP4 203.0.113.5 192.0.2.10 40000 443"))),
            Optional[SockAddr](_socket("203.0.113.5:40000")),
        )
    )
    assert_true(
        _named(
            version_1(Span(_line("PROXY TCP6 2001:db8::5 2001:db8::10 0 65535"))),
            Optional[SockAddr](_socket("[2001:db8::5]:0")),
        )
    )
    assert_true(_named(version_1(Span(_line("PROXY UNKNOWN"))), Optional[SockAddr]()))
    assert_true(_named(version_1(Span(_line("PROXY UNKNOWN 2001:db8::5 2001:db8::10 1 2"))), Optional[SockAddr]()))

    assert_equal(_v1_reason(_bytes("PROXY TCP4 203.0.113.5 192.0.2.10 40000 443")), _HEADER + "is no line of text")
    var not_utf8 = _bytes("PROXY ")
    not_utf8.append(0xFF)
    not_utf8.extend(_bytes("\r\n"))
    assert_equal(_v1_reason(not_utf8), _HEADER + "is no line of text")

    var v4 = _HEADER + "names an address that is no IPv4 address"
    assert_equal(_v1_reason(_line("PROXY TCP4 2001:db8::5 192.0.2.10 1 2")), v4)
    assert_equal(_v1_reason(_line("PROXY TCP4 203.0.113.5 2001:db8::10 1 2")), v4)
    var v6 = _HEADER + "names an address that is no IPv6 address"
    assert_equal(_v1_reason(_line("PROXY TCP6 203.0.113.5 2001:db8::10 1 2")), v6)
    assert_equal(_v1_reason(_line("PROXY TCP6 2001:db8::5 192.0.2.10 1 2")), v6)
    var port = _HEADER + "names a port that is no number from 0 to 65535"
    assert_equal(_v1_reason(_line("PROXY TCP4 203.0.113.5 192.0.2.10 65536 443")), port)
    assert_equal(_v1_reason(_line("PROXY TCP4 203.0.113.5 192.0.2.10 +1 443")), port)
    assert_equal(_v1_reason(_line("PROXY TCP4 203.0.113.5 192.0.2.10 1 -443")), port)
    assert_equal(_v1_reason(_line("PROXY TCP6 2001:db8::5 2001:db8::10 1 x")), port)
    var shape = _HEADER + "is not `PROXY TCP4`, `PROXY TCP6` or `PROXY UNKNOWN` and its fields"
    assert_equal(_v1_reason(_line("PROXY TCP4 203.0.113.5 192.0.2.10 40000")), shape)
    assert_equal(_v1_reason(_line("PROXY TCP4 203.0.113.5 192.0.2.10 40000 443 1")), shape)
    assert_equal(_v1_reason(_line("PROXY TCP4  203.0.113.5 192.0.2.10 40000 443")), shape)
    assert_equal(_v1_reason(_line("PROXY UDP4 203.0.113.5 192.0.2.10 40000 443")), shape)


# Catches: a read that takes the first bytes of the handshake with the header, which would fail every handshake after a header.
def test_reading_a_header_takes_nothing_past_it() raises:
    """Proves: a header of either version is read up to its last byte and no further, so what follows it (the TLS handshake) is left whole, whether the header is the shortest of its kind or carries TLVs."""
    var from_ = _socket("203.0.113.5:40000")
    var tlvs = _tcp4(from_, _socket("192.0.2.10:443"))
    tlvs.extend([UInt8(0x04), 0x00, 0x01, 0xAA])
    var headers = List[List[UInt8]]()
    var named = List[Optional[SockAddr]]()
    headers.append(_v2(0x21, 0x11, tlvs))
    named.append(Optional[SockAddr](from_))
    headers.append(_v2(0x20, 0x00, List[UInt8]()))
    named.append(Optional[SockAddr]())
    headers.append(_line("PROXY TCP4 203.0.113.5 192.0.2.10 40000 443"))
    named.append(Optional[SockAddr](from_))
    headers.append(_line("PROXY UNKNOWN"))
    named.append(Optional[SockAddr]())
    for i in range(len(headers)):
        var sent = headers[i].copy()
        sent.extend(_bytes(_HELLO))
        var got = _read_all(sent)
        assert_equal(got[1], String(), "header " + String(i))
        assert_true(_named(got[0], named[i]), "header " + String(i))
        assert_true(got[2] == _bytes(_HELLO), "header " + String(i))


def test_a_stream_without_a_whole_header_is_refused() raises:
    """Proves: a stream that does not start with a header (a TLS handshake, or anything else), a version 1 line longer than the specification's 107 bytes, a malformed header and a stream that ends inside the header are each refused, with the reason the warning states; the reader stops at byte 107 of a line that is too long, and a line of exactly 107 bytes is read."""
    var no_header = "the connection does not start with a PROXY protocol header"
    assert_equal(_reason(_bytes("\x16\x03\x01\x02\x00\x01\x00\x01\xfc\x03\x03\x00")), no_header)
    assert_equal(_reason(_bytes("PROXY:TCP4 203.0.113.5")), no_header)

    var long = _bytes("PROXY UNKNOWN " + String("x") * 100 + "\r\n")
    var got = _read_all(long)
    assert_equal(got[1], "the PROXY protocol header is longer than 107 bytes")
    var left = List[UInt8]()
    for i in range(107, len(long)):
        left.append(long[i])
    assert_true(got[2] == left, "the reader took more than 107 bytes")

    var longest = _bytes("PROXY UNKNOWN " + String("x") * 91 + "\r\n")
    assert_equal(len(longest), 107)
    var whole = _read_all(longest)
    assert_equal(whole[1], String())
    assert_true(_named(whole[0], Optional[SockAddr]()))

    assert_equal(_reason(_v2(0x11, 0x11, List[UInt8](length=12, fill=UInt8(0)))), _HEADER + "is of a version other than 2")
    assert_equal(_reason(_bytes("PROXY TCP4 x y 1 2\r\n")), _HEADER + "names an address that is no IPv4 address")

    var ended = String("the PROXY protocol header could not be read: early eof")
    assert_equal(_reason(_bytes("PROXY")), ended)
    var signature = _v2(0x21, 0x00, List[UInt8]())
    assert_equal(_reason(_head(signature, 12)), ended)
    var whole_v2 = _v2(0x21, 0x11, _tcp4(_socket("203.0.113.5:1"), _socket("192.0.2.10:2")))
    assert_equal(_reason(_head(whole_v2, 20)), ended)
    # A version 1 line is read a byte at a time, and a line that ends early says so in the double's one-byte words.
    assert_equal(
        _reason(_bytes("PROXY TCP4 203.0.113.5")),
        "the PROXY protocol header could not be read: unexpected end of file",
    )
    assert_equal(_reason(List[UInt8]()), ended)


# Catches: a parser that refuses `/024` as no number, or that reports the prefix of a mapped address and so sends the operator to fix the wrong thing.
def test_a_prefix_with_a_leading_zero_is_its_number_and_the_mapped_check_comes_first() raises:
    """Proves: a prefix written with a leading zero is the number it spells (`/024` is `/24`), and a value that is both an IPv4 address written as IPv6 and has a bad prefix is refused as the mapped address (that check comes before the prefix)."""
    assert_true(_source("198.51.100.0/024") == _source("198.51.100.0/24"))
    assert_true(_source("198.51.100.0/24").contains(_ip("198.51.100.201")))
    assert_equal(_refused("::ffff:192.0.2.10/xyz").kind, ProxySourceError.MAPPED)
    assert_equal(_refused("::ffff:192.0.2.10/24").message(), "::ffff:192.0.2.10 is an IPv4 address written as IPv6; write it as IPv4")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
