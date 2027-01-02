# =============================================================================
# secs.mojo -- the times the flags of `serve` take: digits and one unit, `s`, `m`, `h` or `d`, as seconds.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/config_secs.rs: `--enrollment-request-ttl` (`request_ttl_secs`) and
# `--record-approve-for` and `--record-approve-max` (`record_window_secs`). The texts are the Rust's, word for word; a text
# that quotes its input writes it as Rust's `{:?}` does (`hostkeeper_config.debug_str`).
#
# Differences from the Rust, stated: none in the texts; the error is an `Error` carrying the text, as the neighbours' value
# parsers raise.
# =============================================================================

from hostkeeper_config import debug_str

comptime U64_MAX: UInt64 = 18446744073709551615


def _wrong(text: String) -> Error:
    return Error(String(debug_str(text), " is not a time like 90m or 72h: digits, then s, m, h or d"))


def _secs(text: String, lasts: String) raises -> UInt64:
    """`text` in seconds: digits, then one unit of `s`, `m`, `h` or `d`, and at least one second. `lasts` finishes the sentence that
    says why none is refused."""
    var per: UInt64 = 0
    if text.endswith("s"):
        per = 1
    elif text.endswith("m"):
        per = 60
    elif text.endswith("h"):
        per = 3600
    elif text.endswith("d"):
        per = 86400
    else:
        raise _wrong(text)
    var cut = text.byte_length() - 1
    var digits = String(text[byte=:cut])
    if digits.byte_length() == 0:
        raise _wrong(text)
    var n: UInt64 = 0
    var overflow = False
    for b in digits.as_bytes():
        if b < 48 or b > 57:
            raise _wrong(text)
        var d = UInt64(b - 48)
        if n > (U64_MAX - d) // 10:
            overflow = True
        elif not overflow:
            n = n * 10 + d
    if overflow or n > U64_MAX // per:
        raise Error(String(debug_str(text), " is more seconds than this coordinator counts"))
    var secs = n * per
    if secs == 0:
        raise Error(String(debug_str(text), " is no time: ", lasts, " at least one second"))
    return secs


def request_ttl_secs(text: String) raises -> UInt64:
    """`--enrollment-request-ttl` in seconds. Raises the Rust's text: `"<text>" is not a time like 90m or 72h: digits, then s, m, h or
    d`, `"<text>" is more seconds than this coordinator counts`, or `"<text>" is no time: a request waits at least one second`."""
    return _secs(text, "a request waits")


def record_window_secs(text: String) raises -> UInt64:
    """`--record-approve-for` and `--record-approve-max` in seconds. Raises the Rust's texts, the last being `"<text>" is no time: a
    record's approval window lasts at least one second`."""
    return _secs(text, "a record's approval window lasts")
