# =============================================================================
# test_serve_text.mojo -- the byte-level helpers the modules of `serve` share (`serve_text`), and the text of the reason a job
# did not end well.
# =============================================================================
#
# Mojo-only: Rust's `str` and `Option` bring these, so the Rust crate has no tests of them.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe.serve_text import (
    Why,
    find_byte,
    find_last_byte,
    is_digit,
    is_utf8,
    join,
    same_optional,
    slice,
    split,
    tail,
)


def test_slices_count_bytes_and_find_the_first_and_the_last_byte() raises:
    """Proves that `slice` and `tail` cut by byte index and `find_byte` and `find_last_byte` give the first and the last index
    of a byte, or -1. Catches a cut by character where Rust's `str` cuts by byte."""
    assert_equal(slice("a:b:c", 0, 3), "a:b")
    assert_equal(tail("a:b:c", 2), "b:c")
    assert_equal(tail("a:b:c", 5), "")
    assert_equal(find_byte("a:b:c", 58), 1)
    assert_equal(find_last_byte("a:b:c", 58), 3)
    assert_equal(find_byte("abc", 58), -1)
    assert_equal(find_last_byte("abc", 58), -1)
    assert_equal(find_last_byte("", 58), -1)


def test_split_keeps_empty_parts_and_join_puts_the_separator_between_parts() raises:
    """Proves that `split` is `str::split` of a byte, empty parts kept, and that `join` puts a separator between parts only.
    Catches a split that drops an empty part, which would move every field after it."""
    var parts = split("a,,b,", 44)
    assert_equal(len(parts), 4)
    assert_equal(parts[0], "a")
    assert_equal(parts[1], "")
    assert_equal(parts[2], "b")
    assert_equal(parts[3], "")
    assert_equal(len(split("", 44)), 1)
    assert_equal(join(parts, ", "), "a, , b, ")
    assert_equal(join(List[String](), ", "), "")


def test_optionals_are_equal_when_both_are_empty_or_hold_equal_values() raises:
    """Proves that `same_optional` is true for two empty options and two equal values and false for the rest, and that digits
    are the ASCII ones. Catches an empty option equal to a held value."""
    assert_true(same_optional(Optional[Int](), Optional[Int]()))
    assert_true(same_optional(Optional[Int](3), Optional[Int](3)))
    assert_false(same_optional(Optional[Int](3), Optional[Int](4)))
    assert_false(same_optional(Optional[Int](3), Optional[Int]()))
    assert_false(same_optional(Optional[Int](), Optional[Int](3)))
    assert_true(is_digit(48))
    assert_true(is_digit(57))
    assert_false(is_digit(47))
    assert_false(is_digit(58))


def utf8(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def test_text_is_utf8_when_every_sequence_is_well_formed() raises:
    """Proves that `is_utf8` takes ASCII, the two-, three- and four-byte forms (the first and the last of each length) and
    refuses a stray continuation byte, a lead byte with no continuation, an overlong form, a surrogate, a code point above
    U+10FFFF and a byte that is never in UTF-8. Catches a daemon config that is not text taken for text."""
    assert_true(is_utf8(utf8()))
    assert_true(is_utf8(utf8(0x61, 0x7F)))
    assert_true(is_utf8(utf8(0xC2, 0x80, 0xDF, 0xBF)))
    assert_true(is_utf8(utf8(0xE0, 0xA0, 0x80, 0xEF, 0xBF, 0xBF, 0xE1, 0x80, 0x80, 0xED, 0x9F, 0xBF, 0xEE, 0x80, 0x80)))
    assert_true(is_utf8(utf8(0xF0, 0x90, 0x80, 0x80, 0xF4, 0x8F, 0xBF, 0xBF, 0xF1, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(utf8(0xFF, 0xFE)))
    assert_false(is_utf8(utf8(0x80)))
    assert_false(is_utf8(utf8(0xC0, 0x80)))
    assert_false(is_utf8(utf8(0xC2)))
    assert_false(is_utf8(utf8(0xC2, 0x41)))
    assert_false(is_utf8(utf8(0xE0, 0x80, 0x80)))
    assert_false(is_utf8(utf8(0xED, 0xA0, 0x80)))
    assert_false(is_utf8(utf8(0xE2, 0x82)))
    assert_false(is_utf8(utf8(0xE2, 0x82, 0x41)))
    assert_false(is_utf8(utf8(0xF0, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(utf8(0xF4, 0x90, 0x80, 0x80)))
    assert_false(is_utf8(utf8(0xF5, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(utf8(0xF1, 0x80, 0x80, 0x41)))


def test_a_reason_is_written_as_its_text() raises:
    """Proves that a `Why` writes the text it was made with, word for word. Catches a reason that is decorated with its type
    on the line it is logged with."""
    assert_equal(String(Why("the run stopped")), "the run stopped")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
