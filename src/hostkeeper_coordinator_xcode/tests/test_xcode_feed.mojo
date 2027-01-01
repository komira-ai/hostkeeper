# =============================================================================
# test_xcode_feed.mojo -- the parse of the list of Xcode releases (xcode_feed.mojo)
# =============================================================================
#
# Ports `the_fixture_parses_to_its_twelve_releases_newest_first`, `the_other_release_types_are_betas_and_candidates`,
# `an_entry_that_cannot_be_read_is_skipped_and_counted`, `a_duplicated_entry_is_kept_once`, `a_body_that_is_no_list_is_refused` and
# `feed_errors_say_what_they_are` of crates/hostkeeper-coordinator/src/xcode_feed_tests.rs. The fixture is the Rust crate's
# tests/fixtures/xcode/data.json, staged at `data.json` by the BUCK's `test_data`.
#
# Not ported here: `the_fixture_waits_for_27_2` and the tests of `waiting` (test_xcode_waiting.mojo), the tests of the address
# (test_feed_url.mojo), of a kept release (test_kept_release.mojo). Not ported, for the next slice of step H12's that ports the
# traits they test: `the_memory_list_is_replaced_whole`, `no_store_holds_nothing`, `release_waiting_judges_the_list_against_the_store`
# and `the_default_xcode_has_no_feed` (`MemoryReleases`, `NoXcodeStore`, `Xcode`).
#
# New: `a_body_that_is_not_utf8_text_is_no_list` (the Rust reads bytes with serde_json, which refuses them as it refuses any
# body that is no JSON; Mojo's text is checked first) and `an_entry_keeps_the_last_of_a_repeated_member`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.testing_xcode import body, bytes_of, entry, fixture, release
from hostkeeper_coordinator_xcode.xcode_feed import FeedError, parse
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeRelease


def _refusal(bytes: List[UInt8]) raises -> FeedError:
    try:
        _ = parse(bytes)
    except e:
        return e.copy()
    raise Error("the list was not refused")


def _list(*entries: String) -> List[UInt8]:
    var texts = List[String]()
    for one in entries:
        texts.append(one.copy())
    return body(texts)


# Proves: the real list's 12 newest entries parse to exactly those 12 releases, newest version first and, within one version, the
# higher build first and the candidate before the release of one build, each with its version, build, channel and macOS, and none
# skipped; the type holds no link, so the equality with these values is all there is to see.
# Catches: an entry lost or doubled, a release type read as another, a field taken from the wrong place (the SDK's version for
# the Xcode's), an order that is not newest first.
def test_the_fixture_parses_to_its_twelve_releases_newest_first() raises:
    var parsed = parse(fixture())
    var expected = List[XcodeRelease]()
    expected.append(release("27.3", "27C5035i", Channel.BETA))
    expected.append(release("27.3", "27C5020n", Channel.BETA))
    expected.append(release("27.2", "27B52", Channel.RELEASE))
    expected.append(release("27.2", "27B5038j", Channel.BETA))
    expected.append(release("27.2", "27B5028f", Channel.BETA))
    expected.append(release("27.2", "27B5019j", Channel.BETA))
    expected.append(release("27.2", "27B48", Channel.RELEASE_CANDIDATE))
    expected.append(release("27.1", "27A9275", Channel.RELEASE_CANDIDATE))
    expected.append(release("27.1", "27A9275", Channel.RELEASE))
    expected.append(release("27.1", "27A9269", Channel.BETA))
    expected.append(release("27.0", "27A266a", Channel.RELEASE_CANDIDATE))
    expected.append(release("27.0", "27A266a", Channel.RELEASE))
    assert_equal(len(parsed.releases), 12)
    for i in range(12):
        assert_true(parsed.releases[i] == expected[i], "release " + String(i) + ": " + String(parsed.releases[i]))
    assert_equal(parsed.skipped, 0)


# Proves: the list's other release types map as documented: `dp` is a beta, `gm` and `gmSeed` are release candidates, and the
# spaces around a field are dropped.
# Catches: a developer preview or a golden master taken for a release, which would raise the alert for a build nobody can install.
def test_the_other_release_types_are_betas_and_candidates() raises:
    var parsed = parse(
        _list(
            entry("9.0", "9A1", "dp", "10.0"),
            entry("8.0", "8A1", "gm", "10.0"),
            entry("7.0", "7A1", "gmSeed", "10.0"),
            entry(" 6.0 ", " 6A1 ", "release", " 10.0 "),
            entry("5.0", "5A1", "beta", "10.0"),
            entry("4.0", "4A1", "rc", "10.0"),
        )
    )
    var builds = List[String]()
    builds.append("9A1")
    builds.append("8A1")
    builds.append("7A1")
    builds.append("6A1")
    builds.append("5A1")
    builds.append("4A1")
    var channels = List[UInt8]()
    channels.append(Channel.BETA)
    channels.append(Channel.RELEASE_CANDIDATE)
    channels.append(Channel.RELEASE_CANDIDATE)
    channels.append(Channel.RELEASE)
    channels.append(Channel.BETA)
    channels.append(Channel.RELEASE_CANDIDATE)
    assert_equal(len(parsed.releases), 6)
    for i in range(6):
        assert_equal(parsed.releases[i].id.build, builds[i])
        assert_equal(parsed.releases[i].channel.kind, channels[i])
        assert_equal(parsed.releases[i].requires_macos, "10.0")
    assert_equal(String(parsed.releases[3].id.version), "6.0")
    assert_equal(parsed.skipped, 0)


def _plain(version_members: String, requires_member: String) -> String:
    return String('{"version": {') + version_members + "}" + requires_member + "}"


# Proves: an entry with an unknown release type, with two keys in `release`, with none, with a field missing, with a version that
# is no number, with a build that holds a space, is empty or is over 32 bytes, with a macOS that is empty or holds a space, or whose
# `version` is not an object (or whose `release` is not an object, or a field is not text) is skipped and counted, and the one good
# entry beside them is kept.
# Catches: one odd entry making the whole list unreadable, or an odd entry read as a release (a second release type taken for the
# first, a build with a space reaching the alert's text).
def test_an_entry_that_cannot_be_read_is_skipped_and_counted() raises:
    var long = String("A") * 33
    var broken = List[String]()
    broken.append(entry("27.9", "27X1", "nightly", "26.6"))
    broken.append(entry("27.9", "27X2", "release", "26.6 beta"))
    broken.append(entry("27.9", "27X3", "release", ""))
    broken.append(entry("27.9", "27X 4", "release", "26.6"))
    broken.append(entry("27.9", "", "release", "26.6"))
    broken.append(entry("27.9", long, "release", "26.6"))
    broken.append(entry("27.x", "27X7", "release", "26.6"))
    broken.append(entry("27.", "27X8", "release", "26.6"))
    var number = '"number": "27.9", '
    var build_bare = '"build": "27X9"'
    var build = build_bare + ", "
    var kinds = '"release": {"release": true}'
    var requires = ', "requires": "26.6"'
    broken.append(_plain(number + build + '"release": {"release": true, "beta": 1}', requires))
    broken.append(_plain(number + build + '"release": {}', requires))
    broken.append(_plain(build + kinds, requires))
    broken.append(_plain(number + kinds, requires))
    broken.append(_plain(number + build_bare, requires))
    broken.append(_plain(number + build + kinds, ""))
    broken.append('{"requires": "26.6"}')
    broken.append('{"version": "27.9", "requires": "26.6"}')
    broken.append(_plain(number + build + '"release": "release"', requires))
    broken.append(_plain('"number": 27, ' + build + kinds, requires))
    broken.append(_plain(number + '"build": null, ' + kinds, requires))
    broken.append(_plain(number + build + kinds, ', "requires": 26'))
    var count = len(broken)
    var entries = broken.copy()
    entries.append(entry("27.2", "27B52", "release", "26.6"))
    var parsed = parse(body(entries))
    assert_equal(len(parsed.releases), 1)
    assert_true(parsed.releases[0] == release("27.2", "27B52", Channel.RELEASE))
    assert_equal(parsed.skipped, count)


# Proves: an entry written twice is kept once, and the second is counted as skipped.
# Catches: a release in the kept list twice.
def test_a_duplicated_entry_is_kept_once() raises:
    var one = entry("27.2", "27B52", "release", "26.6")
    var parsed = parse(_list(one, one))
    assert_equal(len(parsed.releases), 1)
    assert_true(parsed.releases[0] == release("27.2", "27B52", Channel.RELEASE))
    assert_equal(parsed.skipped, 1)


# Proves: a body that is not JSON, a JSON object, a JSON array of non-objects and an empty body are `NOT_LIST`; an empty array and
# an array whose entries are all unreadable are `EMPTY`.
# Catches: a page of HTML (a proxy's error page) read as an empty list that clears what was kept.
def test_a_body_that_is_no_list_is_refused() raises:
    var texts = List[String]()
    texts.append("<html>no</html>")
    texts.append('{"a": 1}')
    texts.append("[1, 2]")
    texts.append("")
    for i in range(len(texts)):
        assert_equal(_refusal(bytes_of(texts[i])).kind, FeedError.NOT_LIST, texts[i])
    assert_equal(_refusal(bytes_of('{"a": 1}')).why, "invalid type: map, expected a sequence")
    assert_equal(_refusal(bytes_of("[1, 2]")).why, "invalid type: integer `1`, expected a map")
    assert_true(_refusal(bytes_of("[]")) == FeedError.empty())
    assert_true(_refusal(bytes_of('[{}, {"version": 1}]')) == FeedError.empty())
    assert_true(_refusal(_list(entry("27.0", "27A1", "nightly", "26.6"))) == FeedError.empty())


# Proves: a body that is not UTF-8 text is `NOT_LIST`, naming that.
# Catches: bytes that are no text read as a list after the lossy text of them.
def test_a_body_that_is_not_utf8_text_is_no_list() raises:
    var bytes = bytes_of("[")
    bytes.append(255)
    bytes.append(93)
    var why = _refusal(bytes)
    assert_equal(why.kind, FeedError.NOT_LIST)
    assert_equal(why.why, "the body is not UTF-8 text")


# Proves: a member named twice in an entry is its last value, as serde's map of the entry has it.
# Catches: the first of two values of a member read, so an entry is judged as another than the list's reader judges it.
def test_an_entry_keeps_the_last_of_a_repeated_member() raises:
    var text = String('{"version": {"number": "1.0", "number": "27.2", "build": "27B52", "release": {"release": true}}')
    text += ', "requires": "26.6"}'
    var one = List[String]()
    one.append(text)
    var parsed = parse(body(one))
    assert_true(parsed.releases[0] == release("27.2", "27B52", Channel.RELEASE))


# Proves: each error says what it is, with the reason it carries.
# Catches: a log line that does not say why the list was not used.
def test_feed_errors_say_what_they_are() raises:
    assert_equal(String(FeedError(FeedError.NOT_LIST, "bad")), "the list is not a JSON array of releases: bad")
    assert_equal(
        String(FeedError.empty()), "the list holds no entry with a version, a build, a release type and a macOS"
    )
    assert_equal(String(FeedError(FeedError.READ, "down")), "the list could not be read: down")
    assert_equal(String(FeedError(FeedError.KEEP, "full")), "the list could not be kept: full")
    assert_true(FeedError(FeedError.READ, "a") != FeedError(FeedError.READ, "b"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
