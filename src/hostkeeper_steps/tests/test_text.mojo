# =============================================================================
# test_text.mojo -- Rust's `str` trimming and lossy UTF-8, written out for Mojo.
# =============================================================================
#
# New in the Mojo port: Rust has these in its standard library, so the Rust
# crate has no test file for them. They are held here to the behaviour of
# `str::trim`, `str::trim_end`, `[u8]::trim_ascii` and `String::from_utf8_lossy`
# that the crate's clock and capture rely on.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._text import (
    is_ascii_blank,
    is_ascii_hexdigit,
    is_utf8,
    is_white_space,
    trim,
    trim_end,
    utf8_lossy,
)


def _bytes(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _fffd(n: Int) -> String:
    """`n` replacement characters."""
    var out = String()
    for _ in range(n):
        out += chr(0xFFFD)
    return out^


# Proves exactly the characters with the Unicode White_Space property are white
# space: the ASCII controls 9 to 13, space, NEL, no-break space, the Ogham space
# mark, the en to hair spaces, the line and paragraph separators, the narrow
# no-break, medium mathematical and ideographic spaces, and nothing next to them.
# Catches a trim that leaves a no-break space or an ideographic space on a
# string, or takes a zero width space for white space.
def test_white_space_is_the_unicode_property() raises:
    for cp in [0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]:
        assert_true(is_white_space(cp), String(cp))
    for cp in [0x00, 0x08, 0x0E, 0x1F, 0x21, 0x84, 0x86, 0x9F, 0xA1, 0x167F, 0x1681, 0x1FFF, 0x200B, 0x2027, 0x202A, 0x202E, 0x2030, 0x205E, 0x2060, 0x2FFF, 0x3001]:
        assert_false(is_white_space(cp), String(cp))


# Proves trim drops white space of one and of several bytes from both ends and
# keeps what is inside, and that an all-white or empty text trims to nothing.
# Catches a trim that stops at the first multi-byte space, trims the inside, or
# loops on a text of nothing but white space.
def test_trim_drops_unicode_white_space_from_both_ends() raises:
    assert_equal(trim("  a b \t\n"), "a b")
    var nbsp = chr(0xA0)
    var ideographic = chr(0x3000)
    var em = chr(0x2003)
    var line_sep = chr(0x2028)
    assert_equal(trim(nbsp + ideographic + "x" + em + " y" + line_sep), "x" + em + " y")
    assert_equal(trim("é é"), "é é")
    assert_equal(trim(" " + nbsp + "\n"), "")
    assert_equal(trim(""), "")
    assert_equal(trim("abc"), "abc")


# Proves trim_end drops white space of one and of several bytes at the end only.
# Catches a trim_end that also takes the start.
def test_trim_end_drops_white_space_from_the_end_only() raises:
    assert_equal(trim_end("  a b \t\r\n"), "  a b")
    assert_equal(trim_end("x" + chr(0xA0) + chr(0x3000)), "x")
    assert_equal(trim_end("é"), "é")
    assert_equal(trim_end(" \n"), "")
    assert_equal(trim_end(""), "")


# Proves a run of bytes is blank when it is ASCII white space alone (space, tab,
# line feed, form feed, carriage return), and not when a vertical tab, a
# no-break space or any other byte is in it. Catches the Unicode trim read where
# Rust's `trim_ascii` is meant.
def test_ascii_blank_is_ascii_white_space_alone() raises:
    assert_true(is_ascii_blank(_bytes([0x20, 0x09, 0x0A, 0x0C, 0x0D])))
    assert_true(is_ascii_blank(_bytes(List[Int]())))
    assert_false(is_ascii_blank(_bytes([0x20, 0x0B])))
    assert_false(is_ascii_blank(_bytes([0xC2, 0xA0])))
    assert_false(is_ascii_blank(_bytes([0x20, 0x78])))


# Proves the hexadecimal digits are 0-9, a-f and A-F and the characters next to
# each range are not. Catches an off-by-one at a range's end.
def test_ascii_hexdigits_are_the_three_ranges() raises:
    for c in "0123456789abcdefABCDEF".as_bytes():
        assert_true(is_ascii_hexdigit(c))
    for c in "/:@GZ`gz".as_bytes():
        assert_false(is_ascii_hexdigit(c))
    assert_false(is_ascii_hexdigit(UInt8(0xC3)))


# Proves well-formed text, of one, two, three and four bytes a character, comes
# back as it is, and says it is UTF-8. Catches a decoder that alters or drops a
# valid character.
def test_lossy_keeps_well_formed_text() raises:
    var text = "a" + chr(0xE9) + chr(0x20AC) + chr(0x1F600) + "z"
    assert_equal(utf8_lossy(text.as_bytes()), text)
    assert_true(is_utf8(text.as_bytes()))
    assert_equal(utf8_lossy(List[UInt8]()), "")
    assert_true(is_utf8(List[UInt8]()))


# Proves each ill-formed run is one U+FFFD, as Rust's `from_utf8_lossy` makes
# it: a byte that starts nothing (0xff, 0x80, 0xc0), a lead byte followed by a
# byte that is no continuation, a sequence cut short at the end, an overlong
# form, a surrogate, and a code point above U+10FFFF; the bytes that follow a
# bad run are read on. Catches a decoder that drops the run, replaces every
# byte of it, swallows the byte after it, or accepts what UTF-8 refuses.
def test_lossy_replaces_each_ill_formed_run_once() raises:
    assert_equal(utf8_lossy(_bytes([0x61, 0xFF, 0x62])), "a" + _fffd(1) + "b")
    assert_equal(utf8_lossy(_bytes([0x80])), _fffd(1))
    assert_equal(utf8_lossy(_bytes([0xC0, 0x80])), _fffd(2))
    assert_equal(utf8_lossy(_bytes([0xC3, 0x28])), _fffd(1) + "(")
    assert_equal(utf8_lossy(_bytes([0xE2, 0x82])), _fffd(1))
    assert_equal(utf8_lossy(_bytes([0xE2, 0x82, 0x41])), _fffd(1) + "A")
    assert_equal(utf8_lossy(_bytes([0xF0, 0x9F, 0x98])), _fffd(1))
    assert_equal(utf8_lossy(_bytes([0xE0, 0x80, 0x80])), _fffd(3))
    assert_equal(utf8_lossy(_bytes([0xED, 0xA0, 0x80])), _fffd(3))
    assert_equal(utf8_lossy(_bytes([0xF4, 0x90, 0x80, 0x80])), _fffd(4))
    assert_equal(utf8_lossy(_bytes([0xF5, 0x80])), _fffd(2))
    assert_false(is_utf8(_bytes([0x61, 0xFF])))
    assert_false(is_utf8(_bytes([0xC3])))
    assert_equal(_fffd(1).byte_length(), 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
