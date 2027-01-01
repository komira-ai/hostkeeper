# =============================================================================
# test_config_xcode.mojo -- the checks of the Xcode flags' values (config_xcode.mojo)
# =============================================================================
#
# Ports `without_the_flag_or_with_an_empty_one_the_job_is_off`, `an_https_url_of_a_file_is_the_address_of_the_list`,
# `a_url_that_is_not_https_or_names_no_file_is_refused` and the value half of
# `the_most_bytes_of_an_archive_defaults_to_the_stores_and_is_at_least_one` of
# crates/hostkeeper-coordinator/src/config_xcode_tests.rs.
#
# Not ported: `the_store_is_opened_only_where_a_directory_is_given` (the flag `--xcode-dir`), and the parts of the other tests that
# run clap: that the flag is absent or given on a command line, the `ErrorKind::ValueValidation` of a refusal and the flag's name in
# its text, and that the limit's flag has the default the store has (the table of flags is step H14's; the default is asserted
# here as the constant's value). Tests/start_xcode.rs is the start path, also H14's.
#
# New: `an_address_that_is_refused_has_no_feed`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.config_xcode import MaxBytesError, feed_of, feed_url_text, parse_max_bytes
from hostkeeper_coordinator_xcode.xcode_feed import FeedUrlError
from hostkeeper_coordinator_xcode.xcode_store import DEFAULT_MAX_BYTES


def _url_refusal(text: String) raises -> FeedUrlError:
    try:
        _ = feed_url_text(text)
    except e:
        return e.copy()
    raise Error("the address was not refused: " + text)


def _bytes_refusal(text: String) raises -> MaxBytesError:
    try:
        _ = parse_max_bytes(text)
    except e:
        return e.copy()
    raise Error("the limit was not refused: " + text)


# Proves: an empty `--xcode-feed-url` is the empty text and the list has no address, so the job is off.
# Catches: a default address that makes every coordinator read a third party.
def test_without_the_flag_or_with_an_empty_one_the_job_is_off() raises:
    assert_equal(feed_url_text(""), "")
    assert_false(Bool(feed_of("")))


# Proves: an `https://` URL of a file is the address of the list, as its base and its file.
# Catches: an address split at the wrong slash.
def test_an_https_url_of_a_file_is_the_address_of_the_list() raises:
    var text = "https://xcodereleases.com/data.json"
    assert_equal(feed_url_text(text), text)
    var feed = feed_of(text)
    assert_true(Bool(feed))
    assert_equal(feed.value().base(), "https://xcodereleases.com")
    assert_equal(feed.value().file(), "data.json")


# Proves: a URL that is not `https://`, or that names no file, is refused by the check, with the reason (the flag's name is clap's).
# Catches: a plain HTTP address that is read, and an address with no file.
def test_a_url_that_is_not_https_or_names_no_file_is_refused() raises:
    assert_equal(
        String(_url_refusal("http://xcodereleases.com/data.json")),
        '"http://xcodereleases.com/data.json" is not an https:// URL: an origin is fetched over HTTPS only',
    )
    assert_equal(
        String(_url_refusal("xcodereleases.com/data.json")),
        '"xcodereleases.com/data.json" is not an https:// URL: an origin is fetched over HTTPS only',
    )
    assert_equal(
        String(_url_refusal("https://xcodereleases.com")),
        "\"https://xcodereleases.com\" names no file: the list's address ends with its file's name",
    )
    assert_equal(
        String(_url_refusal("https://xcodereleases.com/")),
        "\"https://xcodereleases.com/\" names no file: the list's address ends with its file's name",
    )


# Proves: an address that is refused is no feed, whatever asks.
# Catches: a coordinator that reads the list at an address it refused.
def test_an_address_that_is_refused_has_no_feed() raises:
    assert_false(Bool(feed_of("http://xcodereleases.com/data.json")))
    assert_false(Bool(feed_of("https://xcodereleases.com/")))


# Proves: the most bytes of an archive defaults to the store's 20 GiB, a value given is that value (a leading `+` too), and 0, which
# would refuse every archive, an empty text, a sign, letters and a number past `u64` are refused with Rust's words.
# Catches: a default that differs from the store's, and a limit of 0 that starts.
def test_the_most_bytes_of_an_archive_defaults_to_the_stores_and_is_at_least_one() raises:
    assert_equal(DEFAULT_MAX_BYTES, UInt64(21474836480))
    assert_equal(parse_max_bytes("1"), UInt64(1))
    assert_equal(parse_max_bytes("64424509440"), UInt64(64424509440))
    assert_equal(parse_max_bytes("+7"), UInt64(7))
    assert_equal(parse_max_bytes("18446744073709551615"), UInt64.max)
    assert_equal(_bytes_refusal("0").text, "0 is not in 1..=18446744073709551615")
    assert_equal(_bytes_refusal("+0").text, "0 is not in 1..=18446744073709551615")
    assert_equal(_bytes_refusal("-1").text, "invalid digit found in string")
    assert_equal(_bytes_refusal("many").text, "invalid digit found in string")
    assert_equal(_bytes_refusal("+").text, "invalid digit found in string")
    assert_equal(_bytes_refusal("").text, "cannot parse integer from empty string")
    assert_equal(_bytes_refusal("18446744073709551616").text, "number too large to fit in target type")
    assert_equal(_bytes_refusal("99999999999999999999").text, "number too large to fit in target type")
    assert_true(_bytes_refusal("0") == MaxBytesError("0 is not in 1..=18446744073709551615"))
    assert_false(_bytes_refusal("0") != MaxBytesError("0 is not in 1..=18446744073709551615"))
    assert_equal(String(_bytes_refusal("many")), "invalid digit found in string")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
