# =============================================================================
# test_secs.mojo -- the times the flags of `serve` take: digits and one unit, `s`, `m`, `h` or `d`, as seconds.
# =============================================================================
#
# Tests the port of crates/hostkeeper-coordinator/src/config_secs.rs (`request_ttl_secs` for `--enrollment-request-ttl`,
# `record_window_secs` for `--record-approve-for` and `--record-approve-max`): what is taken, and each refusal by its full text.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator.secs import record_window_secs, request_ttl_secs

comptime U64_MAX: UInt64 = 18446744073709551615


def _request(text: String) raises -> String:
    """The seconds `request_ttl_secs` reads from `text`, or its refusal."""
    try:
        return String(request_ttl_secs(text))
    except e:
        return String(e)
    return String()


def _record(text: String) raises -> String:
    """The seconds `record_window_secs` reads from `text`, or its refusal."""
    try:
        return String(record_window_secs(text))
    except e:
        return String(e)
    return String()


def _wrong(text: String) -> String:
    return String('"', text, '" is not a time like 90m or 72h: digits, then s, m, h or d')


# Proves: each unit counts its seconds (s 1, m 60, h 3600, d 86400), and the two readers take the same times. Catches: a unit
# read with another factor, or a reader that differs from the other.
def test_each_unit_counts_its_seconds() raises:
    assert_equal(_request("90s"), "90")
    assert_equal(_request("90m"), "5400")
    assert_equal(_request("72h"), "259200")
    assert_equal(_request("7d"), "604800")
    assert_equal(_record("1s"), "1")
    assert_equal(_record("24h"), "86400")
    assert_equal(_record("7d"), "604800")


# Proves: leading zeros are digits and a time that fills a u64 is taken. Catches: a parser that refuses `007m`, or one that overflows
# at the edge.
def test_leading_zeros_and_the_largest_time_are_taken() raises:
    assert_equal(_request("007m"), "420")
    assert_equal(_request("18446744073709551615s"), String(U64_MAX))
    assert_equal(_request("307445734561825860m"), "18446744073709551600")
    assert_equal(_request("5124095576030431h"), "18446744073709551600")
    assert_equal(_request("213503982334601d"), "18446744073709526400")


# Proves: a text that is not digits and one unit is refused with `is not a time like 90m or 72h`, quoted as Rust's `{:?}` quotes it.
# Catches: a unit alone, no unit, another unit, a sign, a fraction, a space or an exponent taken for a time.
def test_a_text_that_is_not_digits_and_a_unit_is_refused() raises:
    for text in ["", "h", "90", "5M", "-5m", "+5m", "5.5h", "1e3s", " 5m", "5m ", "5 m", "5mm", "5ms", "abc", "9x"]:
        assert_equal(_request(text), _wrong(text))
        assert_equal(_record(text), _wrong(text))
    assert_equal(_request("a\tb"), String('"a\\tb" is not a time like 90m or 72h: digits, then s, m, h or d'))


# Proves: a time of more seconds than a u64 holds is refused, whether its digits overflow or its unit's factor does. Catches: a time
# that wraps around to a small number of seconds.
def test_a_time_past_what_a_u64_counts_is_refused() raises:
    for text in ["18446744073709551616s", "99999999999999999999999s", "307445734561825861m", "5124095576030432h", "213503982334602d"]:
        var why = String('"', text, '" is more seconds than this coordinator counts')
        assert_equal(_request(text), why)
        assert_equal(_record(text), why)


# Proves: a time of zero seconds is refused, with the sentence of its flag: a request waits, or a record's approval window lasts, at
# least one second. Catches: a zero that turns the wait off, or the wrong sentence for a flag.
def test_zero_is_refused_with_the_sentence_of_its_flag() raises:
    for text in ["0s", "0m", "000h", "0d"]:
        assert_equal(_request(text), String('"', text, '" is no time: a request waits at least one second'))
        assert_equal(
            _record(text), String('"', text, "\" is no time: a record's approval window lasts at least one second")
        )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
