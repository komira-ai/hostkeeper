# =============================================================================
# test_text.mojo -- the byte-level helpers the modules of this package share:
# each is held to what Rust's `str` gives for the same input.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe_seed._text import (
    all_word_bytes,
    find_byte,
    is_alnum,
    is_digit,
    is_word_byte,
    lines,
    parse_u64,
    rsplit,
    same_optional,
    slice,
    split,
    tail,
    trim,
)


def _expect(got: List[String], want: List[String], what: String) raises:
    """That the lists `got` and `want` hold the same texts."""
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        assert_equal(got[i], want[i], what)


def _list(*items: String) -> List[String]:
    """The texts `items`."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def test_slice_and_tail_cut_at_byte_offsets() raises:
    """Proves `slice` and `tail` cut at byte offsets, also across a multi-byte character. Catches a cut counted in characters, which would split `é` or land past the text."""
    assert_equal(slice("abcdef", 1, 4), "bcd")
    assert_equal(slice("abcdef", 2, 2), "")
    assert_equal(tail("abcdef", 4), "ef")
    assert_equal(tail("abcdef", 6), "")
    var cafe = String("caf", chr(0xE9), "!")
    assert_equal(tail(cafe, 3), String(chr(0xE9), "!"))
    assert_equal(slice(cafe, 0, 3), "caf")


def test_byte_classes_are_ascii() raises:
    """Proves digits, letters and the extra bytes of a word are told apart by ASCII alone. Catches a class that takes the byte before `0`, after `z` or a non-ASCII byte for a letter."""
    assert_true(is_digit(48) and is_digit(57))
    assert_false(is_digit(47) or is_digit(58))
    assert_true(is_alnum(65) and is_alnum(90) and is_alnum(97) and is_alnum(122) and is_alnum(48))
    assert_false(is_alnum(64) or is_alnum(91) or is_alnum(96) or is_alnum(123) or is_alnum(0xE9))
    assert_true(is_word_byte(45, "-_"))
    assert_true(is_word_byte(95, "-_"))
    assert_true(is_word_byte(97, "-_"))
    assert_false(is_word_byte(46, "-_"))
    assert_true(all_word_bytes("a-b_c9", "-_"))
    assert_true(all_word_bytes("", "-_"))
    assert_false(all_word_bytes("a.b", "-_"))
    assert_false(all_word_bytes(String("caf", chr(0xE9)), "-_"))


def test_split_keeps_every_empty_part() raises:
    """Proves `split` keeps the empty parts between, before and after separators and `rsplit` gives them last first. Catches a split that drops an empty part, which would make `a//b` and `a/b` one path."""
    _expect(split("a/b/c", 47), _list("a", "b", "c"), "plain")
    _expect(split("a//b", 47), _list("a", "", "b"), "empty between")
    _expect(split("/a/", 47), _list("", "a", ""), "empty at both ends")
    _expect(split("", 47), _list(""), "empty text")
    _expect(split("abc", 47), _list("abc"), "no separator")
    _expect(rsplit("a/b/c", 47), _list("c", "b", "a"), "rsplit")
    _expect(rsplit("", 47), _list(""), "rsplit of nothing")
    assert_equal(find_byte("a/b", 47), 1)
    assert_equal(find_byte("abc", 47), -1)
    assert_equal(find_byte("", 47), -1)


def test_lines_are_rusts_lines() raises:
    """Proves `lines` splits as `str::lines` does: the `\\n` and a `\\r` before it are taken off, no empty line follows the last `\\n`, an empty line in the middle stays, and a `\\r` that no `\\n` follows stays. Catches a trailing empty line, a kept CR, and a lone CR taken for a line end."""
    _expect(lines("a\nb\n"), _list("a", "b"), "trailing newline")
    _expect(lines("a\nb"), _list("a", "b"), "no trailing newline")
    _expect(lines("a\r\nb\r\n"), _list("a", "b"), "CRLF")
    _expect(lines("a\n\nb\n"), _list("a", "", "b"), "an empty line")
    _expect(lines("a\rb\n"), _list("a\rb"), "a lone CR")
    _expect(lines("a\r"), _list("a\r"), "a CR at the end")
    _expect(lines("\n"), _list(""), "one empty line")
    _expect(lines("\r\n"), _list(""), "one empty CRLF line")
    _expect(lines(""), List[String](), "nothing")


def test_trim_takes_off_every_unicode_white_space() raises:
    """Proves `trim` takes off ASCII white space, the no-break space, the next line, the ogham space mark, the spaces of U+2000 to U+200A, the line and paragraph separators, the narrow no-break space, the medium mathematical space and the ideographic space at both ends, and nothing else. Catches a trim that leaves a Unicode space where Rust's `trim` takes it off, or takes off a character that only starts like one."""
    assert_equal(trim("  a b \t\r\n"), "a b")
    assert_equal(trim(""), "")
    assert_equal(trim(" \t "), "")
    assert_equal(trim("abc"), "abc")
    var spaces = List[Int]()
    spaces.append(0x85)
    spaces.append(0xA0)
    spaces.append(0x1680)
    for code in range(0x2000, 0x200B):
        spaces.append(code)
    spaces.append(0x2028)
    spaces.append(0x2029)
    spaces.append(0x202F)
    spaces.append(0x205F)
    spaces.append(0x3000)
    for i in range(len(spaces)):
        var space = chr(spaces[i])
        assert_equal(trim(String(space, "a b", space, space)), "a b", String(spaces[i]))
        assert_equal(trim(space), "", String(spaces[i]))
    var not_spaces = List[Int]()
    not_spaces.append(0x200B)
    not_spaces.append(0x2060)
    not_spaces.append(0x3001)
    not_spaces.append(0x1681)
    not_spaces.append(0xE9)
    not_spaces.append(0x2030)
    not_spaces.append(0x2080)
    not_spaces.append(0x2190)
    for i in range(len(not_spaces)):
        var other = String(chr(not_spaces[i]))
        assert_equal(trim(String(" ", other, " ")), other, String(not_spaces[i]))
    # A two-byte space that is the very end of the text is taken off.
    assert_equal(trim(String("a", chr(0xA0))), "a")


def test_parse_u64_reads_digits_and_refuses_the_rest() raises:
    """Proves `parse_u64` reads digits up to the largest 64-bit number and gives nothing for an empty text, a sign, a space, a letter or a number past 64 bits. Catches an overflow that wraps, and a sign or a space taken for part of a number."""
    assert_true(parse_u64("0").value() == 0)
    assert_true(parse_u64("007").value() == 7)
    assert_true(parse_u64("18446744073709551615").value() == UInt64.max)
    assert_false(Bool(parse_u64("18446744073709551616")))
    assert_false(Bool(parse_u64("99999999999999999999")))
    assert_false(Bool(parse_u64("")))
    assert_false(Bool(parse_u64("-1")))
    assert_false(Bool(parse_u64("+1")))
    assert_false(Bool(parse_u64("1 ")))
    assert_false(Bool(parse_u64("1a")))


def test_same_optional_compares_presence_and_value() raises:
    """Proves two optionals are the same when both are empty or both hold equal values. Catches an empty one taken for an equal one holding a default, and a value compared with an empty one."""
    assert_true(same_optional(Optional[Int](), Optional[Int]()))
    assert_true(same_optional(Optional[Int](3), Optional[Int](3)))
    assert_false(same_optional(Optional[Int](3), Optional[Int](4)))
    assert_false(same_optional(Optional[Int](0), Optional[Int]()))
    assert_false(same_optional(Optional[Int](), Optional[Int](0)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
