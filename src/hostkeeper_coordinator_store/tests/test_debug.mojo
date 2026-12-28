# =============================================================================
# test_debug.mojo -- debug_str and debug_list, the spelling of Rust's `{:?}` of a
# str and of a Vec<String>, which the texts of the store's errors that quote a
# name use. Each expected text is what Rust prints.
# =============================================================================
#
# The port of the tests of hostkeeper_config's debug_text (the same function).
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_coordinator_store._debug import debug_list, debug_str


# Proves plain text is quoted and nothing else changes. Catches quotes left off or text altered.
def test_plain_text_is_quoted() raises:
    assert_equal(debug_str("web"), '"web"')
    assert_equal(debug_str("a b/c.d-e_f"), '"a b/c.d-e_f"')
    assert_equal(debug_str(""), '""')


# Proves each named escape of Rust is used: tab, carriage return, newline, backslash, quote and NUL. Catches a control
# written raw or as a numeric escape.
def test_each_named_escape_is_used() raises:
    assert_equal(debug_str("\t"), '"\\t"')
    assert_equal(debug_str("\r"), '"\\r"')
    assert_equal(debug_str("\n"), '"\\n"')
    assert_equal(debug_str("\\"), '"\\\\"')
    assert_equal(debug_str('"'), '"\\""')
    assert_equal(debug_str("'"), "\"'\"")
    assert_equal(debug_str(chr(0)), '"\\0"')
    assert_equal(debug_str("a\tb\nc"), '"a\\tb\\nc"')


# Proves other controls are written as \u{hex} in lower case without leading zeros: 0x01, 0x07, 0x1f, 0x7f and U+0085.
# Catches a control left raw, a hex padded or in upper case, or the C1 controls left unescaped.
def test_other_controls_are_written_as_unicode_escapes() raises:
    assert_equal(debug_str(chr(0x01)), '"\\u{1}"')
    assert_equal(debug_str(chr(0x07)), '"\\u{7}"')
    assert_equal(debug_str(chr(0x1B)), '"\\u{1b}"')
    assert_equal(debug_str(chr(0x1F)), '"\\u{1f}"')
    assert_equal(debug_str(chr(0x7F)), '"\\u{7f}"')
    assert_equal(debug_str(chr(0x85)), '"\\u{85}"')
    assert_equal(debug_str(String("a") + chr(0x07) + "b"), '"a\\u{7}b"')


# Proves non-ASCII text that is not a control is kept as it is. Catches a letter like the e with an acute accent being
# escaped or mangled.
def test_non_ascii_text_is_kept() raises:
    var e_acute = chr(0xE9)
    assert_equal(debug_str(e_acute), String('"') + e_acute + '"')


# Proves a list is written in brackets, each item quoted, joined by a comma and a space; the empty list is two
# brackets. Catches a missing separator, an unquoted item and the empty list written with a space.
def test_a_list_is_bracketed_quoted_and_joined() raises:
    var items = List[String]()
    assert_equal(debug_list(items), "[]")
    items.append("a")
    assert_equal(debug_list(items), '["a"]')
    items.append("b\n")
    assert_equal(debug_list(items), '["a", "b\\n"]')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
