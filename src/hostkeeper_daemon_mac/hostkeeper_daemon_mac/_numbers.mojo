# =============================================================================
# _numbers.mojo -- numbers as Rust parses them.
# =============================================================================
#
# `u32::from_str_radix` and `str::parse::<u32>` of the Rust modules of this package: an optional `+`, then digits, no white space,
# no sign `-`, a value that fits 32 bits.
# =============================================================================


def parse_u32(digits: String, radix: Int) -> Int:
    """`digits` as a `u32` of `radix` as Rust parses one (an optional `+`, then digits), or -1."""
    var bytes = digits.as_bytes()
    var i = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i == len(bytes):
        return -1
    var value = 0
    while i < len(bytes):
        var c = Int(bytes[i])
        var digit: Int
        if c >= 0x30 and c <= 0x39:
            digit = c - 0x30
        elif c >= 0x61 and c <= 0x66:
            digit = c - 0x61 + 10
        elif c >= 0x41 and c <= 0x46:
            digit = c - 0x41 + 10
        else:
            return -1
        if digit >= radix:
            return -1
        value = value * radix + digit
        if value > 0xFFFFFFFF:
            return -1
        i += 1
    return value
