# =============================================================================
# test_kernel_text.mojo -- the text helpers the kernel readers share: finding, cutting, parsing and trimming as Rust's `str` does.
# =============================================================================
#
# Not a port of a Rust test file: the helpers stand in for `str` methods the Rust tests reach through the kernel readers
# (`split_once`, `find`, `parse::<u64>`, `from_str_radix`, `split_whitespace`, `lines`, `trim_matches`). These tests assert what
# each does for the inputs the readers meet and the edges of Rust's own answers.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.kernel_text import (
    contains,
    find_from,
    is_blank,
    lines,
    lower_ascii,
    parse_hex_u64,
    parse_u64,
    part,
    rfind_byte,
    split_once,
    strip_prefix,
    tail_from,
    trim_end_matches,
    trim_matches,
    trim_start_matches,
    words,
)
from hostkeeper_daemon_health.testing_kernel import strs


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        out += "[" + items[i] + "]"
    return out^


# Proves `find_from` answers the first place of a text at or after a start, and -1 when there is none or the needle is longer than
# the rest. Catches a search that ignores its start or reads past the end.
def test_find_from_gives_the_first_place_at_or_after_the_start() raises:
    assert_equal(find_from("a,b,c", ",", 0), 1)
    assert_equal(find_from("a,b,c", ",", 2), 3)
    assert_equal(find_from("a,b,c", ",", 4), -1)
    assert_equal(find_from("abc", "abcd", 0), -1)
    assert_equal(find_from("abab", "ab", 1), 2)
    assert_equal(find_from("abc", "bd", 0), -1)
    assert_true(contains("hello world", "o w"))
    assert_false(contains("hello", "x"))


# Proves `part`, `tail_from` and `split_once` cut at byte offsets and at the first delimiter, and that `strip_prefix` gives none
# for a text that does not begin with the prefix. Catches a split at the last delimiter, or a prefix taken from the middle.
def test_cutting_a_text_at_offsets_and_delimiters() raises:
    assert_equal(part("abcdef", 1, 3), "bc")
    assert_equal(tail_from("abcdef", 4), "ef")
    var cut = split_once("a;b;c", ";")
    assert_true(Bool(cut))
    assert_equal(cut.value().before, "a")
    assert_equal(cut.value().after, "b;c")
    assert_false(Bool(split_once("abc", ";")))
    var both = split_once("x=>y", "=>")
    assert_equal(both.value().after, "y")
    assert_equal(strip_prefix("HardwareCorrupted: 1", "HardwareCorrupted:").value(), " 1")
    assert_false(Bool(strip_prefix("MemTotal: 1", "HardwareCorrupted:")))
    assert_equal(rfind_byte("a b c", UInt8(ord(" "))), 3)
    assert_equal(rfind_byte("abc", UInt8(ord(" "))), -1)


# Proves `parse_u64` reads decimal digits with an optional plus and refuses an empty text, a sign alone, a minus, a letter, a space
# and a number past `u64::MAX`, which is the number itself at the edge. Catches a parser that wraps at the top or reads `-0`.
def test_parse_u64_is_rusts() raises:
    assert_equal(parse_u64("0").value(), UInt64(0))
    assert_equal(parse_u64("+42").value(), UInt64(42))
    assert_equal(parse_u64("18446744073709551615").value(), UInt64.max)
    assert_false(Bool(parse_u64("18446744073709551616")))
    assert_false(Bool(parse_u64("99999999999999999999")))
    assert_false(Bool(parse_u64("")))
    assert_false(Bool(parse_u64("+")))
    assert_false(Bool(parse_u64("-0")))
    assert_false(Bool(parse_u64("1x")))
    assert_false(Bool(parse_u64(" 1")))


# Proves `parse_hex_u64` reads hexadecimal digits of either case with an optional plus, and refuses what Rust's `from_str_radix`
# refuses: an empty text, a sign alone, a letter past `f` and a number past `u64::MAX`. Catches a parser that reads `0x` or wraps.
def test_parse_hex_u64_is_rusts() raises:
    assert_equal(parse_hex_u64("2000000000000000").value(), UInt64(0x2000000000000000))
    assert_equal(parse_hex_u64("aBcDeF09").value(), UInt64(0xABCDEF09))
    assert_equal(parse_hex_u64("+ff").value(), UInt64(255))
    assert_equal(parse_hex_u64("ffffffffffffffff").value(), UInt64.max)
    assert_false(Bool(parse_hex_u64("10000000000000000")))
    assert_false(Bool(parse_hex_u64("")))
    assert_false(Bool(parse_hex_u64("+")))
    assert_false(Bool(parse_hex_u64("zzzz")))
    assert_false(Bool(parse_hex_u64("0x10")))


# Proves `words` splits at runs of ASCII white space and gives none for a blank text, and `lines` cuts at `\n`, drops a `\r` before
# it and gives no empty last line. Catches a split that keeps empty words, or a last line without its line end that is lost.
def test_words_and_lines_split_as_rusts_do() raises:
    assert_equal(_joined(words("  a  b\tc\n")), "[a][b][c]")
    assert_equal(_joined(words("single")), "[single]")
    assert_equal(len(words(" \t ")), 0)
    assert_equal(_joined(lines("a\r\nb\n\nc")), "[a][b][][c]")
    assert_equal(_joined(lines("a\n")), "[a]")
    assert_equal(len(lines("")), 0)
    assert_equal(_joined(lines("\r\nx")), "[][x]")
    assert_true(is_blank(UInt8(ord(" "))))
    assert_true(is_blank(UInt8(10)))
    assert_false(is_blank(UInt8(ord("a"))))


# Proves `lower_ascii` makes the ASCII capitals small and leaves every other byte, and the trims take every repeat of the byte or
# the prefix at the end named and no other. Catches a lowering of non-ASCII text, or a trim that stops at the first repeat.
def test_lowering_and_trimming() raises:
    assert_equal(lower_ascii("AbC-9 É"), "abc-9 É")
    assert_equal(trim_matches("::a:b::", UInt8(ord(":"))), "a:b")
    assert_equal(trim_matches(":::", UInt8(ord(":"))), "")
    assert_equal(trim_end_matches("a::", UInt8(ord(":"))), "a")
    assert_equal(trim_end_matches("::a", UInt8(ord(":"))), "::a")
    assert_equal(trim_start_matches("0x0x1f", "0x"), "1f")
    assert_equal(trim_start_matches("1f", "0x"), "1f")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
