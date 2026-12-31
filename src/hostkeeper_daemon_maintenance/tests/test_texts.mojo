# =============================================================================
# test_texts.mojo -- the string helpers the look parsers and the stage take from Rust's `str` and integers.
# =============================================================================
#
# New in the Mojo port: the Rust has these as methods of `str`, `u64` and `BTreeSet<String>`, so no Rust test is ported; each test
# below pins the behaviour of the Rust method the helper stands in for (the unit tests of the standard library are its own). Unicode
# white space is built with `chr` so no invisible character is in this file.
#
# Tests:
#   * test_split_whitespace_splits_on_unicode_white_space_and_keeps_no_empty_piece -- ASCII and Unicode spaces, no empty piece, text
#     with no space whole. Catches a split on ' ' alone, which leaves a tab inside a word and an empty piece at each double space.
#   * test_split_once_cuts_at_the_first_separator -- first separator, an empty side, no separator, a separator of several bytes.
#     Catches a cut at the last separator or one that drops an empty side.
#   * test_rsplit_once_cuts_at_the_last_separator -- the mirror of the above. Catches a cut at the first separator.
#   * test_strip_prefix_and_suffix_remove_exactly_that_text -- a prefix or suffix is removed once, the whole text leaves nothing, a
#     text that does not start (or end) with it is none, an empty one removes nothing. Catches a strip that treats the argument as a
#     set of characters.
#   * test_rsplitn3_gives_the_last_two_pieces_and_the_rest_or_nothing -- (last, second-last, rest) with three pieces or more, none
#     with fewer. Catches a split from the left, and a result with an empty piece for a text with too few separators.
#   * test_starts_with_whitespace_decodes_the_first_code_point -- Unicode spaces, none for a letter, an accented letter, a zero width
#     space or the empty text. Catches a test of the first byte alone, which takes 0xC2 of a no-break space for a letter.
#   * test_trim_end_removes_unicode_white_space_at_the_end_only -- the end only, all of a blank text. Catches a trim of the start too.
#   * test_parse_u64_reads_digits_with_an_optional_plus_and_refuses_the_rest -- `+5`, leading zeros, the largest value, one more, a
#     sign `-`, a space, a separator, empty and `+` alone. Catches a parse that wraps, accepts a minus or accepts an empty text as 0.
#   * test_parse_u8_has_the_same_rules_up_to_255 -- 255 is read, 256 refused, `+7` read, a negative refused. Catches a u8 read through
#     a wider type and cast.
#   * test_saturating_arithmetic_stops_at_the_ends -- add of u64 and u32 at their largest, subtraction below zero. Catches a wrap.
#   * test_name_set_is_sorted_by_bytes_and_holds_each_name_once -- sorted by bytes (capitals first, accented letters last), duplicates
#     dropped, the empty list and the empty name. Catches an unsorted list or a duplicate in a set the parsers compare.
#   * test_contains_name_compares_each_name_and_never_assumes_a_sorted_list -- found at any place of an unsorted list, a prefix is not
#     a match, an empty list holds nothing. Catches a binary search on a list that is not sorted.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.texts import (
    contains_name,
    name_set,
    parse_u64,
    parse_u8,
    rsplit_once,
    rsplitn3,
    sat_add_u32,
    sat_add_u64,
    sat_sub_u64,
    split_once,
    split_whitespace,
    starts_with_whitespace,
    strip_prefix,
    strip_suffix,
    trim_end,
)


def _show(items: List[String]) -> String:
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out + "]"


def _pair(found: Optional[Tuple[String, String]]) -> String:
    if not found:
        return "none"
    return found.value()[0] + "|" + found.value()[1]


def _text(found: Optional[String]) -> String:
    if not found:
        return "none"
    return "some:" + found.value()


def _u64(found: Optional[UInt64]) -> String:
    if not found:
        return "none"
    return String(found.value())


def _u8(found: Optional[UInt8]) -> String:
    if not found:
        return "none"
    return String(found.value())


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i])
    return out^


# Proves a split on white space of every kind (space, tab, newline, no-break space, ideographic space) gives the words and no empty
# piece, and a text with none is one piece. Catches a split on ' ' alone.
def test_split_whitespace_splits_on_unicode_white_space_and_keeps_no_empty_piece() raises:
    assert_equal(_show(split_whitespace("  a  b\tc\nd ")), "[a,b,c,d]")
    assert_equal(_show(split_whitespace("a" + chr(0xA0) + "b" + chr(0x3000) + "c")), "[a,b,c]")
    assert_equal(_show(split_whitespace("")), "[]")
    assert_equal(_show(split_whitespace(" \t\n")), "[]")
    assert_equal(_show(split_whitespace("word")), "[word]")
    assert_equal(len(split_whitespace("a" + chr(0x200B) + "b")), 1)


# Proves the first separator is the cut, each side may be empty, none is none, and a separator of several bytes is cut as a whole.
# Catches a cut at the last separator or one that drops an empty side.
def test_split_once_cuts_at_the_first_separator() raises:
    assert_equal(_pair(split_once("a=b=c", "=")), "a|b=c")
    assert_equal(_pair(split_once("=b", "=")), "|b")
    assert_equal(_pair(split_once("a=", "=")), "a|")
    assert_equal(_pair(split_once("ab", "=")), "none")
    assert_equal(_pair(split_once("ab", "ab")), "|")
    assert_equal(_pair(split_once("x::y::z", "::")), "x|y::z")
    assert_equal(_pair(split_once("a:b", "::")), "none")
    assert_equal(_pair(split_once("", "=")), "none")


# Proves the last separator is the cut: the mirror of `split_once`. Catches a cut at the first separator.
def test_rsplit_once_cuts_at_the_last_separator() raises:
    assert_equal(_pair(rsplit_once("a=b=c", "=")), "a=b|c")
    assert_equal(_pair(rsplit_once("a=", "=")), "a|")
    assert_equal(_pair(rsplit_once("=b", "=")), "|b")
    assert_equal(_pair(rsplit_once("ab", "=")), "none")
    assert_equal(_pair(rsplit_once("x::y::z", "::")), "x::y|z")
    assert_equal(_pair(rsplit_once("", "=")), "none")


# Proves a prefix and a suffix are removed as the text they are, once; the whole text leaves the empty text; a text that does not
# start (end) with it, or is shorter, is none; an empty prefix removes nothing. Catches a strip of the characters of the argument.
def test_strip_prefix_and_suffix_remove_exactly_that_text() raises:
    assert_equal(_text(strip_prefix("hostkeeper-x", "hostkeeper")), "some:-x")
    assert_equal(_text(strip_prefix("aab", "a")), "some:ab")
    assert_equal(_text(strip_prefix("a", "a")), "some:")
    assert_equal(_text(strip_prefix("a", "b")), "none")
    assert_equal(_text(strip_prefix("a", "ab")), "none")
    assert_equal(_text(strip_prefix("abc", "")), "some:abc")
    assert_equal(_text(strip_suffix("file.deb", ".deb")), "some:file")
    assert_equal(_text(strip_suffix("baa", "a")), "some:ba")
    assert_equal(_text(strip_suffix("a", "a")), "some:")
    assert_equal(_text(strip_suffix("a", "b")), "none")
    assert_equal(_text(strip_suffix("b", "ab")), "none")
    assert_equal(_text(strip_suffix("abc", "")), "some:abc")


# Proves `rsplitn(3, sep)` gives the last piece, the one before it and the rest unsplit, and gives nothing for a text with fewer
# than three pieces. Catches a split from the left and a result with empty pieces for a text with too few separators.
def test_rsplitn3_gives_the_last_two_pieces_and_the_rest_or_nothing() raises:
    var four = rsplitn3("a:b:c:d", ":")
    assert_true(Bool(four))
    assert_equal(four.value()[0], "d")
    assert_equal(four.value()[1], "c")
    assert_equal(four.value()[2], "a:b")
    var three = rsplitn3("a:b:c", ":")
    var pieces = three.value().copy()
    var first_piece = pieces[0].copy()
    var joined = first_piece + pieces[1] + pieces[2]
    assert_equal(joined, "cba")
    var empty = rsplitn3("::", ":")
    assert_true(Bool(empty))
    assert_equal(empty.value()[2], "")
    assert_false(Bool(rsplitn3("a:b", ":")))
    assert_false(Bool(rsplitn3("ab", ":")))
    assert_false(Bool(rsplitn3("", ":")))
    var long = rsplitn3("x  y  z  w", "  ")
    assert_equal(long.value()[2], "x  y")


# Proves the first code point decides: spaces of ASCII and of Unicode are white space, a letter, an accented letter, a zero width
# space and the empty text are not. Catches a test of the first byte, which reads the 0xC2 of a no-break space as a letter.
def test_starts_with_whitespace_decodes_the_first_code_point() raises:
    assert_true(starts_with_whitespace(" x"))
    assert_true(starts_with_whitespace("\tx"))
    assert_true(starts_with_whitespace(chr(0xA0) + "x"))
    assert_true(starts_with_whitespace(chr(0x3000) + "x"))
    assert_true(starts_with_whitespace(chr(0x85)))
    assert_false(starts_with_whitespace("x "))
    assert_false(starts_with_whitespace("é"))
    assert_false(starts_with_whitespace(chr(0x200B) + "x"))
    assert_false(starts_with_whitespace(""))


# Proves the end alone is trimmed, white space of every kind, and a blank text is nothing. Catches a trim that takes the start too.
def test_trim_end_removes_unicode_white_space_at_the_end_only() raises:
    assert_equal(trim_end("a  \n"), "a")
    assert_equal(trim_end("  a"), "  a")
    assert_equal(trim_end("a" + chr(0x3000) + chr(0xA0)), "a")
    assert_equal(trim_end(" \t "), "")
    assert_equal(trim_end(""), "")
    assert_equal(trim_end("a b"), "a b")
    assert_equal(trim_end("é "), "é")


# Proves the number is digits with an optional leading `+`, leading zeros allowed, 2^64-1 read and one more refused, and a minus, a
# space, a separator, an empty text and a lone `+` refused. Catches a parse that wraps, takes a minus or reads an empty text as 0.
def test_parse_u64_reads_digits_with_an_optional_plus_and_refuses_the_rest() raises:
    assert_equal(_u64(parse_u64("0")), "0")
    assert_equal(_u64(parse_u64("42")), "42")
    assert_equal(_u64(parse_u64("+5")), "5")
    assert_equal(_u64(parse_u64("007")), "7")
    assert_equal(_u64(parse_u64("18446744073709551615")), "18446744073709551615")
    assert_equal(_u64(parse_u64("18446744073709551616")), "none")
    assert_equal(_u64(parse_u64("99999999999999999999999")), "none")
    assert_equal(_u64(parse_u64("-1")), "none")
    assert_equal(_u64(parse_u64("-0")), "none")
    assert_equal(_u64(parse_u64(" 5")), "none")
    assert_equal(_u64(parse_u64("5 ")), "none")
    assert_equal(_u64(parse_u64("1_0")), "none")
    assert_equal(_u64(parse_u64("5a")), "none")
    assert_equal(_u64(parse_u64("")), "none")
    assert_equal(_u64(parse_u64("+")), "none")
    assert_equal(_u64(parse_u64("++5")), "none")


# Proves the byte has the same rules and ends at 255. Catches a u8 read through a wider type and cast, which makes 256 into 0.
def test_parse_u8_has_the_same_rules_up_to_255() raises:
    assert_equal(_u8(parse_u8("0")), "0")
    assert_equal(_u8(parse_u8("255")), "255")
    assert_equal(_u8(parse_u8("256")), "none")
    assert_equal(_u8(parse_u8("+7")), "7")
    assert_equal(_u8(parse_u8("-1")), "none")
    assert_equal(_u8(parse_u8("")), "none")
    assert_equal(_u8(parse_u8("1000")), "none")
    assert_equal(_u8(parse_u8("0255")), "255")


# Proves addition stops at the largest value of its type and subtraction at zero, and the plain cases are exact. Catches a wrap.
def test_saturating_arithmetic_stops_at_the_ends() raises:
    var top64 = UInt64.max
    assert_equal(sat_add_u64(1, 2), 3)
    assert_equal(sat_add_u64(top64, 1), top64)
    assert_equal(sat_add_u64(top64 - 1, 1), top64)
    assert_equal(sat_add_u64(top64, top64), top64)
    var top32 = UInt32.max
    assert_equal(sat_add_u32(1, 2), 3)
    assert_equal(sat_add_u32(top32, 1), top32)
    assert_equal(sat_add_u32(top32 - 1, 1), top32)
    assert_equal(sat_sub_u64(5, 3), 2)
    assert_equal(sat_sub_u64(3, 5), 0)
    assert_equal(sat_sub_u64(0, top64), 0)
    assert_equal(sat_sub_u64(top64, 0), top64)


# Proves a name set is sorted by bytes (capitals before lower case, accented letters after `z`), holds each name once, and may hold
# the empty name or nothing. Catches an unsorted list or a duplicate in a set the parsers compare.
def test_name_set_is_sorted_by_bytes_and_holds_each_name_once() raises:
    assert_equal(_show(name_set(_names("b", "a", "b", "", "a"))), "[,a,b]")
    assert_equal(_show(name_set(_names("zeta", "Alpha", "éclair", "alpha"))), "[Alpha,alpha,zeta,éclair]")
    assert_equal(_show(name_set(_names())), "[]")
    assert_equal(_show(name_set(_names("one"))), "[one]")
    assert_equal(_show(name_set(_names("a", "ab", "a"))), "[a,ab]")


# Proves membership is a comparison of each name, wherever it is in a list that is not sorted; a name that is only a prefix of one is
# not found; an empty list holds nothing. Catches a binary search used on a list that is not sorted.
def test_contains_name_compares_each_name_and_never_assumes_a_sorted_list() raises:
    var unsorted = _names("zlib", "apt", "openssl", "curl")
    assert_true(contains_name(unsorted, "zlib"))
    assert_true(contains_name(unsorted, "apt"))
    assert_true(contains_name(unsorted, "curl"))
    assert_false(contains_name(unsorted, "open"))
    assert_false(contains_name(unsorted, "openssl-x"))
    assert_false(contains_name(unsorted, ""))
    assert_false(contains_name(_names(), "apt"))
    assert_true(contains_name(name_set(unsorted), "openssl"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
