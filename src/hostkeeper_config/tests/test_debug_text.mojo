# =============================================================================
# test_debug_text.mojo -- debug_str and debug_char, the spelling of Rust's `{:?}`
# of a str and of a char, which every refusal text that quotes its input uses.
# Each expected text is what Rust prints.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_config import debug_char, debug_str


# Proves plain text is quoted and nothing else changes. Catches quotes left off
# or text altered.
def test_plain_text_is_quoted() raises:
    assert_equal(debug_str("web"), '"web"')
    assert_equal(debug_str("a b/c.d-e_f"), '"a b/c.d-e_f"')
    assert_equal(debug_char("a"), "'a'")
    assert_equal(debug_char(" "), "' '")


# Proves the empty text is two quotes. Catches an empty text printed as nothing.
def test_the_empty_text_is_two_quotes() raises:
    assert_equal(debug_str(""), '""')


# Proves each named escape of Rust is used: tab, carriage return, newline,
# backslash and NUL. Catches a control written raw or as a numeric escape.
def test_each_named_escape_is_used() raises:
    assert_equal(debug_str("\t"), '"\\t"')
    assert_equal(debug_str("\r"), '"\\r"')
    assert_equal(debug_str("\n"), '"\\n"')
    assert_equal(debug_str("\\"), '"\\\\"')
    assert_equal(debug_str(chr(0)), '"\\0"')
    assert_equal(debug_str("a\tb\nc"), '"a\\tb\\nc"')
    assert_equal(debug_char("\t"), "'\\t'")
    assert_equal(debug_char("\r"), "'\\r'")
    assert_equal(debug_char("\n"), "'\\n'")
    assert_equal(debug_char("\\"), "'\\\\'")
    assert_equal(debug_char(chr(0)), "'\\0'")


# Proves a quote is escaped only in the kind of text it would end: in a str the
# double quote is escaped and the single is not, in a char the reverse. Catches
# the two swapped, or either escaped in both.
def test_a_quote_is_escaped_only_where_it_would_end_the_text() raises:
    assert_equal(debug_str('"'), '"\\""')
    assert_equal(debug_str("'"), "\"'\"")
    assert_equal(debug_str('a"b\'c'), '"a\\"b\'c"')
    assert_equal(debug_char("'"), "'\\''")
    assert_equal(debug_char('"'), "'\"'")


# Proves other control characters are written as \u{hex} in lower case without
# leading zeros: 0x07, 0x1f, 0x7f and U+0085. Catches a control left raw, a hex
# padded or in upper case, or the C1 controls left unescaped.
def test_other_controls_are_written_as_unicode_escapes() raises:
    assert_equal(debug_str(chr(0x07)), '"\\u{7}"')
    assert_equal(debug_str(chr(0x1F)), '"\\u{1f}"')
    assert_equal(debug_str(chr(0x7F)), '"\\u{7f}"')
    assert_equal(debug_str(chr(0x85)), '"\\u{85}"')
    assert_equal(debug_str(chr(0x01)), '"\\u{1}"')
    assert_equal(debug_str(chr(0x1B)), '"\\u{1b}"')
    assert_equal(debug_char(chr(0x07)), "'\\u{7}'")
    assert_equal(debug_char(chr(0x1F)), "'\\u{1f}'")
    assert_equal(debug_char(chr(0x7F)), "'\\u{7f}'")
    assert_equal(debug_char(chr(0x85)), "'\\u{85}'")
    assert_equal(debug_str(String("a") + chr(0x07) + "b"), '"a\\u{7}b"')


# Proves non-ASCII text that is not a control is kept as it is. Catches a letter
# like the e with an acute accent being escaped or mangled.
def test_non_ascii_text_is_kept() raises:
    var e_acute = chr(0xE9)
    assert_equal(debug_str(e_acute), String('"') + e_acute + '"')
    assert_equal(debug_str(String("caf") + e_acute), String('"caf') + e_acute + '"')
    assert_equal(debug_char(e_acute), String("'") + e_acute + "'")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
