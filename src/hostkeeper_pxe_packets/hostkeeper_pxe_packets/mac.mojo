# =============================================================================
# mac.mojo -- a client's hardware address, as DHCP's `chaddr` carries it.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-packets/src/mac.rs. The six octets are one number (the first octet the highest), so
# two addresses order as the Rust `[u8; 6]` does, octet by octet, and a MAC is the key of the answer set, the record
# platforms and the learned architectures.
# =============================================================================

from hostkeeper_pxe_packets._fmt import hex2


@fieldwise_init
struct Mac(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """An Ethernet hardware address: the `chaddr` of a DHCP packet whose `htype` is 1 and `hlen` is 6. Shown as six
    lower-case hex pairs separated by `:`, the form the inventory shows a record's data MACs in."""

    var _value: Int

    @staticmethod
    def of(a: Int, b: Int, c: Int, d: Int, e: Int, f: Int) -> Self:
        """The address of these six octets, each 0 to 255."""
        return Self((((((a * 256 + b) * 256 + c) * 256 + d) * 256 + e) * 256) + f)

    @staticmethod
    def at(bytes: List[UInt8], start: Int) -> Self:
        """The address of the six bytes of `bytes` from `start` (the caller has checked that they are there)."""
        return Self.of(
            Int(bytes[start]),
            Int(bytes[start + 1]),
            Int(bytes[start + 2]),
            Int(bytes[start + 3]),
            Int(bytes[start + 4]),
            Int(bytes[start + 5]),
        )

    def key(self) -> Int:
        """The address as a number: the order of the octets is the order of the numbers."""
        return self._value

    def octets(self) -> List[UInt8]:
        """The six octets, the first one first."""
        var out = List[UInt8]()
        var shift = 1099511627776
        for _ in range(6):
            out.append(UInt8((self._value // shift) % 256))
            shift = shift // 256
        return out^

    def debug(self) -> String:
        """What Rust's `{:?}` of the address writes: `Mac(0c:c4:7a:1f:ab:02)`."""
        return String("Mac(") + String(self) + ")"

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return self._value != other._value

    def __lt__(self, other: Self) -> Bool:
        return self._value < other._value

    def write_to(self, mut writer: Some[Writer]):
        """Six lower-case hex pairs joined by `:`."""
        var octets = self.octets()
        for i in range(6):
            if i > 0:
                writer.write(":")
            writer.write(hex2(Int(octets[i])))
