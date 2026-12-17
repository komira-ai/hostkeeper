# =============================================================================
# test_grammar.mojo -- the locator grammar of section 7.1, and the digest and
# name grammars.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/grammar.rs. A refusal is
# asserted by its kind and by its full text, exactly.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_release.grammar import (
    LocatorError,
    MAX_LOCATOR,
    check_locator,
    is_installer_name,
    is_sha256,
    is_store_name,
)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _refusal(text: String) raises -> LocatorError:
    """The error `text` is refused with; raises when it is a locator."""
    var caught = Optional[LocatorError]()
    try:
        check_locator(text)
    except e:
        caught = Optional[LocatorError](e)
    if not caught:
        raise Error(String("taken as a locator: ") + text)
    return caught.take()


@fieldwise_init
struct _Bad(Copyable, Movable):
    var text: String
    var kind: Int
    var said: String


def _bad(text: String, kind: Int, said: String) -> _Bad:
    return _Bad(text, kind, said)


# Proves a locator of URL path characters passes, one of 1024 bytes included.
# Catches a locator of ordinary path characters refused, or one at the limit.
def test_a_locator_of_url_path_segments_passes() raises:
    var good = List[String]()
    good.append("a")
    good.append("example-org/web/releases/download/v1.6.0/web_1.6.0_amd64.deb")
    good.append("web/1.6.0/web.bin.sigstore.json")
    good.append("a/b:c/d@e/~f!$&'()*+,;=")
    good.append("releases")
    good.append("..a/b..")
    good.append(_repeat("a", MAX_LOCATOR))
    for i in range(len(good)):
        check_locator(good[i])


# Proves each locator that could name another host, leave its store's base, or
# have two spellings is refused with its own kind and text: a scheme, `//`, a
# leading or trailing `/`, a `.` or `..` segment, a query, a fragment, a `%`,
# a character outside a URL path, and one empty or over 1024 bytes.
# Catches a rule dropped, two rules swapped in order, or a text that drifts.
def test_a_locator_with_a_scheme_empty_or_dot_segment_query_fragment_or_percent_is_refused() raises:
    var empty_segment = "has an empty segment (a leading, trailing or doubled `/`)"
    var outside = ", which is outside the characters of a URL path"
    var rows = List[_Bad]()
    rows.append(_bad("", LocatorError.EMPTY, "is empty"))
    rows.append(
        _bad(
            _repeat("a", MAX_LOCATOR + 1),
            LocatorError.TOO_LONG,
            "is 1025 bytes, more than 1024",
        )
    )
    rows.append(_bad("a/%2e%2e/b", LocatorError.PERCENT, "holds `%`; a locator takes no escape"))
    rows.append(_bad("a?b=c", LocatorError.QUERY, "holds `?`; a locator has no query"))
    rows.append(_bad("a#b", LocatorError.FRAGMENT, "holds `#`; a locator has no fragment"))
    rows.append(_bad("a b", LocatorError.CHAR, String("holds ' '") + outside))
    rows.append(_bad("a\\b", LocatorError.CHAR, String("holds '\\\\'") + outside))
    rows.append(_bad("a/é", LocatorError.CHAR, String("holds 'é'") + outside))
    rows.append(_bad('a"b', LocatorError.CHAR, String("holds '\"'") + outside))
    rows.append(_bad("/a/b", LocatorError.EMPTY_SEGMENT, empty_segment))
    rows.append(_bad("a/b/", LocatorError.EMPTY_SEGMENT, empty_segment))
    rows.append(_bad("a//b", LocatorError.EMPTY_SEGMENT, empty_segment))
    rows.append(_bad("https://example.com/a", LocatorError.EMPTY_SEGMENT, empty_segment))
    rows.append(_bad("a/../b", LocatorError.DOT_SEGMENT, "has a `.` or `..` segment"))
    rows.append(_bad("..", LocatorError.DOT_SEGMENT, "has a `.` or `..` segment"))
    rows.append(_bad("./a", LocatorError.DOT_SEGMENT, "has a `.` or `..` segment"))
    rows.append(_bad("a/.", LocatorError.DOT_SEGMENT, "has a `.` or `..` segment"))
    rows.append(
        _bad(
            "https:example.com/a",
            LocatorError.SCHEME,
            "has a `:` in its first segment, which reads as a scheme",
        )
    )
    rows.append(
        _bad(
            "mailto:a",
            LocatorError.SCHEME,
            "has a `:` in its first segment, which reads as a scheme",
        )
    )
    for i in range(len(rows)):
        var e = _refusal(rows[i].text)
        assert_equal(e.kind, rows[i].kind, String("kind of ") + String(i))
        assert_equal(String(e), rows[i].said, String("text of ") + String(i))


# Proves the text of each refusal read apart from the input that made it, as
# the factories build them.
# Catches a text that depends on the way the refusal was reached.
def test_a_locator_refusal_reads_the_same_whichever_way_it_is_built() raises:
    assert_equal(String(LocatorError.empty()), "is empty")
    assert_equal(String(LocatorError.too_long(1025)), "is 1025 bytes, more than 1024")
    assert_equal(String(LocatorError.percent()), "holds `%`; a locator takes no escape")
    assert_equal(String(LocatorError.query()), "holds `?`; a locator has no query")
    assert_equal(String(LocatorError.fragment()), "holds `#`; a locator has no fragment")
    assert_equal(
        String(LocatorError.char_(" ")),
        "holds ' ', which is outside the characters of a URL path",
    )
    assert_equal(
        String(LocatorError.empty_segment()),
        "has an empty segment (a leading, trailing or doubled `/`)",
    )
    assert_equal(String(LocatorError.dot_segment()), "has a `.` or `..` segment")
    assert_equal(
        String(LocatorError.scheme()),
        "has a `:` in its first segment, which reads as a scheme",
    )
    assert_true(LocatorError.too_long(1025) == LocatorError.too_long(1025))
    assert_true(LocatorError.too_long(1025) != LocatorError.too_long(1026))


def _both_names(text: String, expected: Bool) raises:
    assert_equal(is_installer_name(text), expected, String("installer name ") + text)
    assert_equal(is_store_name(text), expected, String("store name ") + text)


# Proves the digest grammar is 64 lower-case hex characters, and the installer
# and store grammars are 1 to 32 bytes of [a-z0-9-].
# Catches a digest of capitals or of another length taken, or a name grammar
# that takes an upper-case letter, a dot, an empty name or one byte too many.
def test_the_digest_and_name_grammars_are_exact() raises:
    assert_true(is_sha256(_repeat("0f", 32)))
    assert_false(is_sha256(_repeat("0F", 32)))
    assert_false(is_sha256(_repeat("0f", 31)))
    _both_names("a-0", True)
    _both_names(_repeat("z", 32), True)
    _both_names(_repeat("z", 33), False)
    _both_names("", False)
    _both_names("A", False)
    _both_names("a.b", False)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
