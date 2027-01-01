# =============================================================================
# test_text_path.mojo -- the package's text and path helpers: Rust's `str::trim`, `str::lines`, `String::from_utf8_lossy` and
# `Path` components, as the installers use them.
# =============================================================================
#
# New in the Mojo port: `_text` and `_path` are the port's own stand-ins for what Rust's standard library has, so no Rust test
# names them; each case here is a case of that standard library's documented behaviour.
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install._path import (
    components,
    contains,
    file_name,
    insert_sorted,
    is_absolute,
    parent_components,
    parent_is,
    same_path,
    sorted_unique,
)
from hostkeeper_install._text import ascii_lower, is_utf8, is_white_space, lines, trim, utf8_lossy


def _bytes(values: List[Int]) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


def _lossy(values: List[Int]) -> String:
    var bytes = _bytes(values)
    return utf8_lossy(Span(bytes))


def _utf8(values: List[Int]) -> Bool:
    var bytes = _bytes(values)
    return is_utf8(Span(bytes))


def _bad(count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += chr(0xFFFD)
    return out^


# Proves each code point with the Unicode `White_Space` property is white space and its neighbours are not. Catches a trim
# that keeps a no-break space or a line separator, or strips a zero-width space.
def test_white_space_is_exactly_the_unicode_property() raises:
    var yes: List[Int] = [0x09, 0x0A, 0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000, 0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000]
    for cp in yes:
        assert_true(is_white_space(cp), String(cp))
    var no: List[Int] = [0x08, 0x0E, 0x41, 0x84, 0xA1, 0x167F, 0x1FFF, 0x200B, 0x2027, 0x202A, 0x2030, 0x3001]
    for cp in no:
        assert_false(is_white_space(cp), String(cp))


# Proves trim strips white space of one to three bytes from both ends and nothing inside. Catches a trim that stops at a
# multi-byte space or strips the inside of the text.
def test_trim_strips_both_ends_of_one_to_three_bytes_and_keeps_the_inside() raises:
    assert_equal(trim("  a b \t\n"), "a b")
    assert_equal(trim(String(chr(0xA0)) + "x" + String(chr(0xA0))), "x")
    assert_equal(trim(String(chr(0x2028)) + "x y" + String(chr(0x3000))), "x y")
    assert_equal(trim(" \t "), "")
    assert_equal(trim(""), "")
    assert_equal(trim("none"), "none")


# Proves well-formed text of every length passes through utf8_lossy unchanged and is UTF-8. Catches a decoder that alters or
# drops a two, three or four byte character.
def test_well_formed_text_is_kept_and_is_utf8() raises:
    var ok: List[List[Int]] = [
        [0x61, 0x62],
        [0xC3, 0xA9],
        [0xE2, 0x82, 0xAC],
        [0xF0, 0x9F, 0x98, 0x80],
        [0xED, 0x9F, 0xBF],
        [0xF4, 0x8F, 0xBF, 0xBF],
    ]
    for one in ok:
        assert_true(_utf8(one))
        var text = _lossy(one)
        assert_equal(text.byte_length(), len(one))
    assert_equal(_lossy([0xC3, 0xA9]), String(chr(0xE9)))
    assert_equal(_lossy([0xE2, 0x82, 0xAC]), String(chr(0x20AC)))
    assert_equal(_lossy([0xF0, 0x9F, 0x98, 0x80]), String(chr(0x1F600)))


# Proves each maximal ill-formed run becomes one U+FFFD and the text around it is kept: a stray continuation byte, a lead byte
# that is never valid, an overlong form, a surrogate, a code point past U+10FFFF, and a sequence cut short by the end or by a
# byte that is not a continuation. Catches a decoder that drops the bad bytes, replaces each byte or run wrongly, or accepts an
# overlong form, a surrogate or a code point past the last.
def test_ill_formed_runs_are_replaced_as_rust_replaces_them() raises:
    assert_equal(_lossy([0x80]), _bad(1))
    assert_equal(_lossy([0xC0, 0xAF]), _bad(2))
    assert_equal(_lossy([0xFF]), _bad(1))
    assert_equal(_lossy([0xE0, 0x80, 0x80]), _bad(3))
    assert_equal(_lossy([0xED, 0xA0, 0x80]), _bad(3))
    assert_equal(_lossy([0xF4, 0x90, 0x80, 0x80]), _bad(4))
    assert_equal(_lossy([0xF0, 0x80, 0x80, 0x80]), _bad(4))
    assert_equal(_lossy([0x61, 0xE2, 0x82]), "a" + _bad(1))
    assert_equal(_lossy([0xE2, 0x82, 0x41]), _bad(1) + "A")
    assert_equal(_lossy([0xF0, 0x9F, 0x41]), _bad(1) + "A")
    assert_equal(_lossy([0x61, 0xE2]), "a" + _bad(1))
    var cut: List[Int] = [0xC3, 0xC3, 0xA9]
    assert_equal(_lossy(cut), _bad(1) + String(chr(0xE9)))
    var ill: List[List[Int]] = [[0x80], [0xE2, 0x82], [0xFF, 0x61]]
    for one in ill:
        assert_false(_utf8(one))


# Proves lines splits at line feeds, drops a carriage return before one, and gives no empty line after the last line feed.
# Catches a split that keeps the carriage return, adds a final empty line, or loses an empty line in the middle.
def test_lines_split_at_line_feeds_as_str_lines_does() raises:
    assert_equal(len(lines("")), 0)
    assert_true(lines("a\nb\r\nc") == ["a", "b", "c"])
    assert_true(lines("a\n") == ["a"])
    assert_true(lines("\n") == [""])
    assert_true(lines("a\n\nb\n") == ["a", "", "b"])


# Proves ascii_lower lowers the ASCII capitals and nothing else. Catches a lower-casing that touches a digit, a symbol or a
# non-ASCII letter.
def test_ascii_lower_lowers_only_ascii_capitals() raises:
    assert_equal(ascii_lower("AbC-1_Z@[`{"), "abc-1_z@[`{")
    assert_equal(ascii_lower(String(chr(0xC9))), String(chr(0xC9)))


# Proves components reads a path as Rust's Path does: the root first, no empty or `.` component but a leading `.` of a relative
# path, and `..` kept. Catches a path with a doubled slash or an inner `.` comparing unequal to its plain form.
def test_components_follow_rusts_path() raises:
    assert_true(components("/a//b/./c/") == ["/", "a", "b", "c"])
    assert_true(components("./a/b") == [".", "a", "b"])
    assert_true(components("a/../b") == ["a", "..", "b"])
    assert_true(components("/") == ["/"])
    assert_equal(len(components("")), 0)
    assert_true(is_absolute("/x"))
    assert_false(is_absolute("x"))
    assert_true(same_path("/a/b", "/a//b/"))
    assert_true(same_path("/a/./b", "/a/b"))
    assert_false(same_path("/a/b", "/a/c"))
    assert_false(same_path("/a/b", "/a"))


# Proves parent and file name are those of Path: none for the root and the empty path, none for `..`, and parent_is compares by
# components. Catches the root being given a parent, a `..` taken for a name, or a different parent accepted.
def test_parent_and_file_name_follow_rusts_path() raises:
    assert_false(Bool(parent_components("/")))
    assert_false(Bool(parent_components("")))
    assert_true(parent_components("/a/b").value() == ["/", "a"])
    assert_true(parent_is("/a/b", "/a"))
    assert_true(parent_is("/a/b", "/a//"))
    assert_false(parent_is("/a/b", "/c"))
    assert_false(parent_is("/a/b", "/a/x"))
    assert_false(parent_is("/", "/"))
    assert_equal(file_name("/a/b").value(), "b")
    assert_false(Bool(file_name("/")))
    assert_false(Bool(file_name("")))
    assert_false(Bool(file_name("/a/..")))


# Proves a sorted set keeps each text once in byte order and answers membership. Catches a set that keeps a duplicate or sorts
# `a` before `Z`.
def test_a_sorted_set_keeps_each_text_once_in_byte_order() raises:
    var set = List[String]()
    for item in ["b", "a", "Z", "b", "a"]:
        insert_sorted(set, String(item))
    assert_true(set == ["Z", "a", "b"])
    assert_true(sorted_unique(["b", "a", "b"]) == ["a", "b"])
    assert_true(contains(set, "a"))
    assert_false(contains(set, "c"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
