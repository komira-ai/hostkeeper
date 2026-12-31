# =============================================================================
# ipv4.mojo -- an IPv4 address: the Rust `std::net::Ipv4Addr` of this crate's packets.
# =============================================================================
#
# The Rust crate holds the addresses of a DHCP packet (`ciaddr`, `giaddr`, options 50 and 54), of the server and of a
# lease as `Ipv4Addr`s. This is the value type of them: the four octets as one number, so that two addresses order as
# `Ipv4Addr`s do (octet by octet) and an address is a key of the learned leases. It is shown in dotted decimal.
# =============================================================================


@fieldwise_init
struct Ipv4(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """An IPv4 address, as the number its four octets make (the first octet the highest)."""

    var _value: Int

    @staticmethod
    def of(a: Int, b: Int, c: Int, d: Int) -> Self:
        """The address `a.b.c.d`; each octet is 0 to 255."""
        return Self(a * 16777216 + b * 65536 + c * 256 + d)

    @staticmethod
    def unspecified() -> Self:
        """`0.0.0.0`."""
        return Self(0)

    @staticmethod
    def at(bytes: List[UInt8], start: Int) -> Self:
        """The address of the four bytes of `bytes` from `start` (the caller has checked that they are there)."""
        return Self.of(Int(bytes[start]), Int(bytes[start + 1]), Int(bytes[start + 2]), Int(bytes[start + 3]))

    def value(self) -> Int:
        """The address as a number."""
        return self._value

    def octets(self) -> List[UInt8]:
        """The four octets, the first one first."""
        var out = List[UInt8]()
        out.append(UInt8((self._value // 16777216) % 256))
        out.append(UInt8((self._value // 65536) % 256))
        out.append(UInt8((self._value // 256) % 256))
        out.append(UInt8(self._value % 256))
        return out^

    def is_unspecified(self) -> Bool:
        """Whether this is `0.0.0.0`."""
        return self._value == 0

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    def write_to(self, mut writer: Some[Writer]):
        """The dotted decimal form `Ipv4Addr`'s `Display` gives."""
        writer.write(
            (self._value // 16777216) % 256,
            ".",
            (self._value // 65536) % 256,
            ".",
            (self._value // 256) % 256,
            ".",
            self._value % 256,
        )
