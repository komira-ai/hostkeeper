# =============================================================================
# config_xcode.mojo -- the checks of the Xcode flags' values.
# =============================================================================
#
# Ports the value checks of crates/hostkeeper-coordinator/src/config_xcode.rs: `--xcode-feed-url` is empty (the job is off) or the
# address of a file over HTTPS (`feed_url_text`, `feed_of`), and `--xcode-max-bytes` is a `u64` of at least 1 that defaults to
# the store's `DEFAULT_MAX_BYTES` (xcode_store.mojo; `parse_max_bytes` is the check).
#
# Differences from the Rust: clap's flag table is not here, so a refusal is the value's own text (clap prefixes the flag's name
# and the value); `parse_max_bytes` says what clap's `value_parser!(u64).range(1..)` says of a value (Rust's `ParseIntError` texts,
# and `0 is not in 1..=18446744073709551615`).
#
# Not here (step H14's): the flags' registration, their defaults in a command line and `--xcode-dir`.
# =============================================================================

from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl, FeedUrlError


struct MaxBytesError(Copyable, Equatable, Movable, Writable):
    """Why the value of `--xcode-max-bytes` is refused."""

    var text: String
    """The refusal, as clap says it of the value (without the flag's name)."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return self.text != other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def feed_url_text(text: String) raises FeedUrlError -> String:
    """`text` of `--xcode-feed-url`: empty, or the address of a file over HTTPS. Raises `FeedUrlError`, whose text is the
    refusal."""
    if text.byte_length() != 0:
        _ = FeedUrl.parse(text)
    return text.copy()


def feed_of(text: String) -> Optional[FeedUrl]:
    """The address of the list `--xcode-feed-url` is (`XcodeFlags::feed`): none when the flag is empty, or (as it cannot be at
    start) refused."""
    try:
        return Optional[FeedUrl](FeedUrl.parse(text))
    except:
        return Optional[FeedUrl]()


def parse_max_bytes(text: String) raises MaxBytesError -> UInt64:
    """`text` of `--xcode-max-bytes`: a `u64` of at least 1. Raises `MaxBytesError` with Rust's text for an empty text, a text
    that is no number (`invalid digit found in string`), a number past `u64` (`number too large to fit in target type`) and 0
    (`0 is not in 1..=18446744073709551615`)."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        raise MaxBytesError("cannot parse integer from empty string")
    var start = 1 if bytes[0] == 43 and len(bytes) > 1 else 0
    var value = UInt64(0)
    for i in range(start, len(bytes)):
        var b = Int(bytes[i])
        if b < 48 or b > 57:
            raise MaxBytesError("invalid digit found in string")
        var digit = UInt64(b - 48)
        if value > (UInt64.max - digit) // 10:
            raise MaxBytesError("number too large to fit in target type")
        value = value * 10 + digit
    if value < 1:
        raise MaxBytesError("0 is not in 1..=18446744073709551615")
    return value
