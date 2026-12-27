# =============================================================================
# limits.mojo -- the limits of what an observation puts in a heartbeat, the digest type and the text helpers of the package.
# =============================================================================
#
# The port of the two constants the observer reads of crates/hostkeeper-proto/src/health.rs (`MAX_HEALTH_BODY`,
# `MAX_LAST_RESULT`; `hostkeeper_proto` in Mojo holds the messages only), and of the `[u8; 32]` of the Rust ports.
#
# Deviations from the Rust: `Digest` is the array komira's `crypto.sha256` returns; `digest_of`, `same_digest` and
# `hex_digest` stand for the array literal, `==` and `hex::encode`; the Debug texts of an `Option` of a number or a text and
# the char-boundary cut of Rust's `str` are functions here, shared by the modules of the package.
# =============================================================================

from crypto import hex_lower_array_32

from hostkeeper_config import debug_str

comptime MAX_HEALTH_BODY: Int = 160
"""The most bytes of a health answer's body an observation keeps (`hostkeeper_proto::health::MAX_HEALTH_BODY`)."""

comptime MAX_LAST_RESULT: Int = 32
"""The most bytes of a unit's last result a heartbeat carries (`hostkeeper_proto::health::MAX_LAST_RESULT`)."""

comptime Digest = Array[UInt8, 32]
"""A SHA-256 digest, as komira's `sha256` gives it."""


def same_digest(a: Digest, b: Digest) -> Bool:
    """Whether the two digests are the same 32 bytes."""
    for i in range(32):
        if a[i] != b[i]:
            return False
    return True


def digest_of(byte: UInt8) -> Digest:
    """A digest of 32 copies of `byte`, for tests and fakes."""
    return Array[UInt8, 32](fill=byte)


def hex_digest(d: Digest) -> String:
    """The digest as 64 lower-case hexadecimal digits."""
    return hex_lower_array_32(d)


def floor_boundary(bytes: Span[UInt8, _], max: Int) -> Int:
    """The largest index at most `max` that is not inside a character of the UTF-8 text `bytes` (`str::floor_char_boundary`)."""
    if max >= len(bytes):
        return len(bytes)
    var at = max
    while at > 0 and (Int(bytes[at]) & 0xC0) == 0x80:
        at -= 1
    return at


def cut_text(text: String, max: Int) -> String:
    """The first `max` bytes of `text`, fewer when that would cut a character."""
    var bytes = text.as_bytes()
    var at = floor_boundary(bytes, max)
    return String(unsafe_from_utf8=bytes[0:at])


def debug_u32(value: Optional[UInt32]) -> String:
    """`Some(7)` or `None`, as Rust's `Debug` writes an `Option<u32>`."""
    if value:
        return "Some(" + String(value.value()) + ")"
    return "None"


def debug_i32(value: Optional[Int32]) -> String:
    """`Some(-2)` or `None`, as Rust's `Debug` writes an `Option<i32>`."""
    if value:
        return "Some(" + String(value.value()) + ")"
    return "None"


def debug_text(value: Optional[String]) -> String:
    """`Some("x")` or `None`, as Rust's `Debug` writes an `Option<String>`."""
    if value:
        return "Some(" + debug_str(value.value()) + ")"
    return "None"
