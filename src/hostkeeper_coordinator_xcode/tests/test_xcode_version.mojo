# =============================================================================
# test_xcode_version.mojo -- versions, ids, channels and releases (xcode_version.mojo)
# =============================================================================
#
# Ports `versions_are_ordered_by_their_numbers`, `a_version_keeps_its_text`, `a_bad_version_is_refused` and
# `a_channel_round_trips_through_its_token` of crates/hostkeeper-coordinator/src/xcode_feed_tests.rs.
#
# New: `ids_and_releases_are_ordered_by_version_then_build_then_channel` (the derived `Ord` of `XcodeId` and `XcodeRelease`, which
# the Rust reaches through the sort of `parse`), `a_list_feed_type_is_a_channel_or_none`, `every_comparison_of_a_version_agrees_with_compare`
# and `a_version_a_channel_and_a_release_write_themselves`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.testing_xcode import id, release, version
from hostkeeper_coordinator_xcode.xcode_version import Channel, VersionError, XcodeRelease, XcodeVersion


def _refusal(text: String) raises -> VersionError:
    try:
        _ = XcodeVersion.parse(text)
    except e:
        return e.copy()
    raise Error("the version was not refused: " + text)


# Proves: versions are ordered by their numbers (27.10 after 27.9, 27.0.1 after 27), a missing number counts as 0, two spellings
# of one number are ordered by their text and are not equal, and one spelling equals itself.
# Catches: a text order that puts 27.10 before 27.9, so a newer release is never waited for.
def test_versions_are_ordered_by_their_numbers() raises:
    assert_true(version("27.10") > version("27.9"))
    assert_true(version("27.0.1") > version("27"))
    assert_true(version("16.4.1") < version("17"))
    assert_equal(version("27").compare(version("27.0")), -1)
    assert_equal(version("27.0").compare(version("27")), 1)
    assert_true(version("27") != version("27.0"))
    assert_equal(version("27.2").compare(version("27.2")), 0)
    assert_true(version("27.2") == version("27.2"))
    assert_true(version("27.2") < version("27.3"))


# Proves: a version keeps its text, which is also how it is displayed.
# Catches: a version shown or stored as its numbers (`27.0` stored for `27`).
def test_a_version_keeps_its_text() raises:
    assert_equal(version("16.4.1").as_str(), "16.4.1")
    assert_equal(String(version("27")), "27")
    assert_equal(String(version("16.4.1.1000")), "16.4.1.1000")


# Proves: a version that is empty, ends in a dot, has a part that is not decimal digits (letters, a sign, a space), has five parts
# or a part over `u32` is refused, naming the text; the largest `u32` and four parts are accepted.
# Catches: a version a store could not order read from the list.
def test_a_bad_version_is_refused() raises:
    var texts = List[String]()
    texts.append("")
    texts.append("27.")
    texts.append(".27")
    texts.append("a.b")
    texts.append("+5")
    texts.append("-1")
    texts.append("2 7")
    texts.append("1.2.3.4.5")
    texts.append("1234567890123")
    texts.append("4294967296")
    for i in range(len(texts)):
        var why = _refusal(texts[i])
        assert_equal(why.text, texts[i])
        assert_equal(
            String(why), '"' + texts[i] + '" is not a version number: dot-separated decimal numbers'
        )
        assert_true(why == VersionError(texts[i]))
        assert_false(why != VersionError(texts[i]))
    _ = XcodeVersion.parse("4294967295")
    _ = XcodeVersion.parse("16.4.1.1000")
    assert_equal(String(version("0004294967295")), "0004294967295")


# Proves: a channel has the token `release`, `beta` or `rc`, and the store's token is read back to the same channel; any other
# token is none.
# Catches: a token written by one build that another reads as nothing.
def test_a_channel_round_trips_through_its_token() raises:
    var kinds = List[UInt8]()
    kinds.append(Channel.RELEASE)
    kinds.append(Channel.BETA)
    kinds.append(Channel.RELEASE_CANDIDATE)
    var tokens = List[String]()
    tokens.append("release")
    tokens.append("beta")
    tokens.append("rc")
    for i in range(3):
        var channel = Channel(kinds[i])
        assert_equal(channel.as_str(), tokens[i])
        assert_equal(String(channel), tokens[i])
        var back = Channel.of_token(tokens[i])
        assert_true(Bool(back))
        assert_true(back.value() == channel)
        assert_true(back.value() != Channel(kinds[(i + 1) % 3]))
    assert_false(Bool(Channel.of_token("gm")))
    assert_false(Bool(Channel.of_token("")))
    assert_false(Bool(Channel.of_token("Release")))


# Proves: the list's release types map as documented: `release` is a release, `beta` and `dp` betas, `rc`, `gm` and `gmSeed`
# release candidates, and any other type (including another case) is none.
# Catches: a developer preview or a golden master taken for a release, and a type of a newer list read as a release.
def test_a_list_feed_type_is_a_channel_or_none() raises:
    assert_true(Channel.of_feed("release").value().kind == Channel.RELEASE)
    assert_true(Channel.of_feed("beta").value().kind == Channel.BETA)
    assert_true(Channel.of_feed("dp").value().kind == Channel.BETA)
    assert_true(Channel.of_feed("rc").value().kind == Channel.RELEASE_CANDIDATE)
    assert_true(Channel.of_feed("gm").value().kind == Channel.RELEASE_CANDIDATE)
    assert_true(Channel.of_feed("gmSeed").value().kind == Channel.RELEASE_CANDIDATE)
    assert_false(Bool(Channel.of_feed("nightly")))
    assert_false(Bool(Channel.of_feed("Release")))


# Proves: an id is ordered by version, then by build; a release by id, then by channel (release, beta, release candidate), then
# by the macOS it requires; equality is all of the fields.
# Catches: a build ordered before the version, and two releases of one id that differ in channel taken for one.
def test_ids_and_releases_are_ordered_by_version_then_build_then_channel() raises:
    assert_true(id("27.10", "A") > id("27.9", "Z"))
    assert_true(id("27.2", "27B48") < id("27.2", "27B52"))
    assert_true(id("27.2", "27B52") > id("27.2", "27B48"))
    assert_true(id("27.2", "27B52") >= id("27.2", "27B52"))
    assert_true(id("27.2", "27B52") <= id("27.2", "27B52"))
    assert_true(id("27.2", "27B52") == id("27.2", "27B52"))
    assert_true(id("27.2", "27B52") != id("27.2", "27B53"))
    assert_equal(id("27.2", "27B52").compare(id("27.2", "27B52")), 0)
    assert_equal(release("27.2", "B", Channel.RELEASE).compare(release("27.2", "B", Channel.BETA)), -1)
    assert_equal(release("27.2", "B", Channel.RELEASE_CANDIDATE).compare(release("27.2", "B", Channel.BETA)), 1)
    assert_equal(release("27.2", "B", Channel.BETA).compare(release("27.2", "B", Channel.BETA)), 0)
    assert_equal(release("27.3", "A", Channel.RELEASE).compare(release("27.2", "B", Channel.RELEASE)), 1)
    var older = XcodeRelease(id("27.2", "B"), Channel(Channel.BETA), "26.5")
    var newer = XcodeRelease(id("27.2", "B"), Channel(Channel.BETA), "26.6")
    assert_equal(older.compare(newer), -1)
    assert_equal(newer.compare(older), 1)
    assert_true(older != newer)
    assert_false(older == newer)
    assert_true(older == older.copy())


# Proves: `<`, `<=`, `>`, `>=`, `==` and `!=` of a version all follow `compare`, at less, equal and greater.
# Catches: an operator that disagrees with the order the sort uses.
def test_every_comparison_of_a_version_agrees_with_compare() raises:
    var low = version("27.1")
    var high = version("27.2")
    assert_true(low < high and low <= high and not (low > high) and not (low >= high))
    assert_true(high > low and high >= low and not (high < low) and not (high <= low))
    assert_true(low <= low.copy() and low >= low.copy() and not (low < low.copy()) and not (low > low.copy()))
    assert_true(low != high and not (low == high))


# Proves: a version, a channel and a release write themselves as text the alerts and logs show.
# Catches: a log line that names a release by an address instead of its version and build.
def test_a_version_a_channel_and_a_release_write_themselves() raises:
    assert_equal(String(id("27.2", "27B52")), "27.2 (27B52)")
    assert_equal(String(release("27.2", "27B52", Channel.BETA)), "27.2 (27B52) beta macOS 26.6")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
