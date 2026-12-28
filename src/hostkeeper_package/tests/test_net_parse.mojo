# =============================================================================
# test_net_parse.mojo -- what the network adapter reads of text: a `WWW-Authenticate: Bearer` challenge and the token URL it
# gives, the URL a `Location` names, the percent-encoding of a query value, and the text a header value may be.
# =============================================================================
#
# The port of `challenges_are_read_and_their_token_urls_built` and `locations_are_resolved_against_the_url_they_came_from` of
# crates/hostkeeper-package/src/net_request_tests.rs, with the same names. `TokenRequest` is a struct of `realm`,
# `service` and `scope` (the last two optional) with `url()`; `token_request` answers `Optional[TokenRequest]`; `resolve`
# answers `Optional[String]`.
#
# New in the Mojo port: `encode` and `is_header_text`, which Rust tests only through the adapter, and the boundaries of the
# challenge reader and of `resolve` (a bare value, a trailing comma, a key with no value, an empty `Location`, a query).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.net import TokenRequest, encode, is_header_text, resolve, token_request


def _read(text: String) raises -> TokenRequest:
    var found = token_request(text)
    if not found:
        raise Error("not read as a challenge: " + text)
    return found.take()


# Proves a challenge is read in every form it comes in: quoted and bare values, commas inside quotes, any case of the scheme
# and of the keys, values in any order, unknown keys ignored; and the token URL is the realm with `service` and `scope`
# percent-encoded. Catches a challenge read wrongly, a comma in a quoted scope that splits it, and a query built unencoded.
def test_challenges_are_read_and_their_token_urls_built() raises:
    var full = _read('bearer Scope="a,b c", SERVICE=reg, realm="https://r.example/t", extra=1')
    assert_equal(full.realm, "https://r.example/t")
    assert_equal(full.service.value(), "reg")
    assert_equal(full.scope.value(), "a,b c")
    assert_equal(full.url(), "https://r.example/t?service=reg&scope=a%2Cb%20c")

    var escaped = _read('Bearer realm="https://r.example/t?x=1",scope="say \\"hi\\""')
    assert_equal(escaped.scope.value(), 'say "hi"')
    assert_false(Bool(escaped.service))
    assert_equal(escaped.url(), "https://r.example/t?x=1&scope=say%20%22hi%22")

    var bare = _read('Bearer realm="https://r.example/t"')
    assert_equal(bare.url(), "https://r.example/t")

    var unterminated = _read('Bearer realm="https://r.example/t",scope="open')
    assert_equal(unterminated.scope.value(), "open")

    assert_false(Bool(token_request('Basic realm="x"')))
    assert_false(Bool(token_request("Bearer")))
    assert_false(Bool(token_request('Bearer service="s"')))
    assert_false(Bool(token_request("")))


# Proves the edges of the reader: a bare realm up to its comma, a trailing comma and spaces, a quoted value with a backslash
# before an ordinary character (read as that character), a parameter with no `=` ends the reading with what was read, an empty
# realm is no realm, values are trimmed, and a scope alone gives a query with `?` or `&` by the realm. Catches a reader that
# loops on a trailing comma, keeps a backslash, or accepts an empty realm.
def test_challenge_edges() raises:
    var bare = _read("Bearer realm=https://r.example/t,service=s")
    assert_equal(bare.realm, "https://r.example/t")
    assert_equal(bare.service.value(), "s")

    var trailing = _read('Bearer realm="https://r.example/t" , , ')
    assert_equal(trailing.realm, "https://r.example/t")
    assert_false(Bool(trailing.service))
    assert_false(Bool(trailing.scope))

    var backslash = _read('Bearer realm="https://r.example/t",scope="a\\b"')
    assert_equal(backslash.scope.value(), "ab")

    var stops = _read('Bearer realm="https://r.example/t",oops')
    assert_equal(stops.realm, "https://r.example/t")
    assert_false(Bool(stops.scope))

    assert_false(Bool(token_request('Bearer realm=""')))
    assert_false(Bool(token_request("Bearer   ")))

    var trimmed = _read('Bearer realm=" https://r.example/t ",scope=" pull "')
    assert_equal(trimmed.realm, "https://r.example/t")
    assert_equal(trimmed.scope.value(), "pull")

    var scope_only = _read('Bearer realm="https://r.example/t",scope="pull"')
    assert_equal(scope_only.url(), "https://r.example/t?scope=pull")
    var with_query = _read('Bearer realm="https://r.example/t?a=1",service="s"')
    assert_equal(with_query.url(), "https://r.example/t?a=1&service=s")


# Proves a `Location` is resolved against the URL it came from, in every form: absolute, scheme-relative, absolute path, a
# path relative to the directory (with or without a fragment, with a query), and an empty one; and that what is no `https://`
# URL, or names a user, has none, and that a base that is not a URL has none. Catches a `Location` resolved to the wrong URL.
def test_locations_are_resolved_against_the_url_they_came_from() raises:
    var base = "https://h.example:8443/a/b/c?q=1"
    assert_equal(resolve(base, "https://other.example/x").value(), "https://other.example/x")
    assert_equal(resolve(base, "//other.example/x").value(), "https://other.example/x")
    assert_equal(resolve(base, "/x/y").value(), "https://h.example:8443/x/y")
    assert_equal(resolve(base, "d").value(), "https://h.example:8443/a/b/d")
    assert_equal(resolve(base, "d#frag").value(), "https://h.example:8443/a/b/d")
    assert_equal(resolve(base, "d?x=1").value(), "https://h.example:8443/a/b/d?x=1")
    assert_equal(resolve(base, "").value(), "https://h.example:8443/a/b/")
    assert_false(Bool(resolve(base, "http://h.example/")))
    assert_false(Bool(resolve(base, "ftp://h.example/")))
    assert_false(Bool(resolve(base, "//user@h.example/")))
    assert_equal(resolve("https://h.example", "x").value(), "https://h.example/x")
    assert_equal(resolve("https://h.example", "/x").value(), "https://h.example/x")
    assert_false(Bool(resolve("not a url", "x")))


# Proves the percent-encoding keeps the unreserved characters of RFC 3986 (letters, digits, `-`, `.`, `_`, `~`) and writes every
# other byte as `%` and two capital hexadecimal digits, a multi-byte character byte by byte. Catches a reserved character left
# in a query value, and lower-case hexadecimal.
def test_encode_keeps_the_unreserved_characters_and_escapes_every_other_byte() raises:
    assert_equal(encode("AZaz09-._~"), "AZaz09-._~")
    assert_equal(encode(""), "")
    assert_equal(encode("a b"), "a%20b")
    assert_equal(encode("repository:team/app:pull"), "repository%3Ateam%2Fapp%3Apull")
    assert_equal(encode("a,b&c=d+e%f"), "a%2Cb%26c%3Dd%2Be%25f")
    assert_equal(encode("é"), "%C3%A9")
    assert_equal(encode('"'), "%22")


# Proves a header value may be non-empty visible ASCII (from `!` to `~`) and nothing else. Catches a token with a space, a
# control character, a non-ASCII byte or nothing in it, sent as an `Authorization` header.
def test_a_header_value_is_non_empty_visible_ascii() raises:
    assert_true(is_header_text("abc.def-ghi_jkl"))
    assert_true(is_header_text("!"))
    assert_true(is_header_text("~"))
    assert_false(is_header_text(""))
    assert_false(is_header_text(" "))
    assert_false(is_header_text("a b"))
    assert_false(is_header_text("a\tb"))
    assert_false(is_header_text("a\nb"))
    assert_false(is_header_text("a\x7fb"))
    assert_false(is_header_text("é"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
