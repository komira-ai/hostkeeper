# =============================================================================
# test_feed_url.mojo -- the address of the list (xcode_feed.mojo)
# =============================================================================
#
# Ports `a_feed_url_is_a_base_and_a_file` and `a_feed_url_that_is_not_an_https_file_is_refused` of
# crates/hostkeeper-coordinator/src/xcode_feed_tests.rs. `Err(FeedUrlError::Url(_))` is `kind == URL`, with the text of the
# `OriginUrlError` inside it asserted whole.
#
# New: `a_feed_url_writes_itself_and_compares_by_its_parts`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl, FeedUrlError


def _refusal(text: String) raises -> FeedUrlError:
    try:
        _ = FeedUrl.parse(text)
    except e:
        return e.copy()
    raise Error("the address was not refused: " + text)


def _split(text: String, base: String, file: String) raises:
    var url = FeedUrl.parse(text)
    assert_equal(url.base(), base)
    assert_equal(url.file(), file)
    assert_equal(String(url), text)


# Proves: an address of a file is split into the base the origin client reads under and the file: at a host's root, in a nested
# path, with a port, and with a trailing path of one part.
# Catches: a base that keeps the file, or a file that keeps part of the path.
def test_a_feed_url_is_a_base_and_a_file() raises:
    _split("https://xcodereleases.com/data.json", "https://xcodereleases.com", "data.json")
    _split("https://mirror.example/feeds/xcode/data.json", "https://mirror.example/feeds/xcode", "data.json")
    _split("https://mirror.example:8443/data.json", "https://mirror.example:8443", "data.json")


# Proves: `http://`, a query, a user, a fragment, a text that is no URL and an address with no file (`https://h.example/`,
# `https://h.example`, `https://h.example/a/`) are each refused with the error that names it, in the Rust's words.
# Catches: a list read over plain HTTP, or an address whose file was lost, which would read the host's root page.
def test_a_feed_url_that_is_not_an_https_file_is_refused() raises:
    var not_https = _refusal("http://h.example/data.json")
    assert_equal(not_https.kind, FeedUrlError.URL)
    assert_equal(
        String(not_https), '"http://h.example/data.json" is not an https:// URL: an origin is fetched over HTTPS only'
    )
    assert_equal(
        String(_refusal("https://h.example/data.json?x=1")),
        '"https://h.example/data.json?x=1" has a user, a query or a fragment: an origin\'s URL is a base URL',
    )
    assert_equal(_refusal("https://user@h.example/data.json").kind, FeedUrlError.URL)
    assert_equal(_refusal("https://h.example/data.json#top").kind, FeedUrlError.URL)
    var no_url = _refusal("not a url")
    assert_equal(no_url.kind, FeedUrlError.URL)
    assert_equal(String(no_url), '"not a url" is not a URL')
    assert_true(_refusal("https://h.example/") == FeedUrlError(FeedUrlError.NO_FILE, "https://h.example/", ""))
    assert_true(_refusal("https://h.example") == FeedUrlError(FeedUrlError.NO_FILE, "https://h.example", ""))
    assert_true(_refusal("https://h.example/a/") == FeedUrlError(FeedUrlError.NO_FILE, "https://h.example/a/", ""))
    assert_equal(
        String(_refusal("https://h.example")),
        "\"https://h.example\" names no file: the list's address ends with its file's name",
    )


# Proves: an address is equal to another of the same base and file, and not to one that differs in either.
# Catches: two addresses of one list taken for two, or of two lists for one.
def test_a_feed_url_writes_itself_and_compares_by_its_parts() raises:
    var url = FeedUrl.parse("https://h.example/a/data.json")
    assert_true(url == FeedUrl.parse("https://h.example/a/data.json"))
    assert_false(url != FeedUrl.parse("https://h.example/a/data.json"))
    assert_true(url != FeedUrl.parse("https://h.example/b/data.json"))
    assert_true(url != FeedUrl.parse("https://h.example/a/list.json"))
    assert_false(_refusal("https://h.example/") != _refusal("https://h.example/"))
    assert_true(_refusal("https://h.example/") != _refusal("https://h.example"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
