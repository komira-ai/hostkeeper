# =============================================================================
# test_kept_release.mojo -- a release as the stores keep it (kept_release.mojo)
# =============================================================================
#
# Ports `a_kept_release_round_trips` and `a_kept_release_that_cannot_be_read_is_an_error` of
# crates/hostkeeper-coordinator/src/xcode_feed_tests.rs.
#
# New: `a_kept_release_is_the_object_serde_writes`, `a_kept_release_reads_what_serde_reads` and
# `a_kept_release_that_is_no_object_of_four_texts_is_refused` (its serde JSON, which the Rust tests reach only through the stores
# that keep it), and `a_kept_release_writes_itself_as_its_json`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import JsonError, parse_document, write_text
from hostkeeper_coordinator_xcode.kept_release import KeptError, KeptRelease
from hostkeeper_coordinator_xcode.testing_xcode import release
from hostkeeper_coordinator_xcode.xcode_version import Channel


def _read_refusal(text: String) raises -> JsonError:
    try:
        _ = KeptRelease.from_json(parse_document(text), True)
    except e:
        return e.copy()
    raise Error("the document was not refused: " + text)


def _release_refusal(kept: KeptRelease) raises -> KeptError:
    try:
        _ = kept.release()
    except e:
        return e.copy()
    raise Error("the kept release was read")


# Proves: a release as the stores keep it (four texts) reads back to the same release, for each channel.
# Catches: a field lost between the store and the alert.
def test_a_kept_release_round_trips() raises:
    var kinds = List[UInt8]()
    kinds.append(Channel.RELEASE)
    kinds.append(Channel.BETA)
    kinds.append(Channel.RELEASE_CANDIDATE)
    for i in range(3):
        var original = release("27.2", "27B52", kinds[i])
        var kept = KeptRelease.of(original)
        assert_equal(kept.version, "27.2")
        assert_equal(kept.build, "27B52")
        assert_equal(kept.channel, Channel(kinds[i]).as_str())
        assert_equal(kept.requires_macos, "26.6")
        assert_true(kept.release() == original)


# Proves: a kept release whose version is not a number, or whose channel is not one of the three tokens, is an error that names it,
# and is not turned into a release.
# Catches: a row a newer build wrote read by this one as a release of some other kind.
def test_a_kept_release_that_cannot_be_read_is_an_error() raises:
    var good = KeptRelease.of(release("27.2", "27B52", Channel.RELEASE))
    var bad_version = KeptRelease("27.", good.build, good.channel, good.requires_macos)
    assert_equal(
        String(_release_refusal(bad_version)), '"27." is not a version number: dot-separated decimal numbers'
    )
    var bad_channel = KeptRelease(good.version, good.build, "nightly", good.requires_macos)
    assert_equal(_release_refusal(bad_channel).text, '"nightly" is not a channel of a kept release')
    assert_true(_release_refusal(bad_channel) != _release_refusal(bad_version))


# Proves: a kept release is written as the object of its four members in the order of the Rust struct's fields.
# Catches: a reordered or renamed member, which the other build would read as a missing field.
def test_a_kept_release_is_the_object_serde_writes() raises:
    var kept = KeptRelease.of(release("27.2", "27B52", Channel.RELEASE_CANDIDATE))
    assert_equal(
        write_text(kept.to_json()),
        '{"version":"27.2","build":"27B52","channel":"rc","requires_macos":"26.6"}',
    )


# Proves: the object is read back whatever order its members come in, a member it does not know is skipped, and the array form of
# serde's derived reader reads as the object.
# Catches: a kept release written by a later build (with one more member) that this one cannot read.
def test_a_kept_release_reads_what_serde_reads() raises:
    var kept = KeptRelease.of(release("27.2", "27B52", Channel.BETA))
    var shuffled = '{"requires_macos":"26.6","channel":"beta","extra":1,"build":"27B52","version":"27.2"}'
    assert_true(KeptRelease.from_json(parse_document(shuffled), True) == kept)
    assert_true(KeptRelease.from_json(parse_document('["27.2","27B52","beta","26.6"]'), True) == kept)
    assert_true(KeptRelease.from_json(kept.to_json(), True) == kept)
    assert_true(kept != KeptRelease("27.2", "27B52", "beta", "26.7"))


# Proves: a document that is not an object of four texts is refused in serde's words: a missing member, a member of another type,
# a member named twice, and a value that is no object.
# Catches: a half-read release kept as a release.
def test_a_kept_release_that_is_no_object_of_four_texts_is_refused() raises:
    assert_equal(
        _read_refusal('{"version":"27.2","build":"27B52","channel":"beta"}').text, "missing field `requires_macos`"
    )
    assert_equal(
        _read_refusal('{"version":27,"build":"b","channel":"beta","requires_macos":"26.6"}').text,
        "invalid type: integer `27`, expected a string",
    )
    assert_equal(
        _read_refusal('{"version":"1","version":"2","build":"b","channel":"beta","requires_macos":"26.6"}').text,
        "duplicate field `version`",
    )
    assert_equal(_read_refusal('"27.2"').text, 'invalid type: string "27.2", expected struct KeptRelease')


# Proves: a kept release writes itself as its JSON.
# Catches: a log line that shows a release as an address.
def test_a_kept_release_writes_itself_as_its_json() raises:
    var kept = KeptRelease("27.2", "27B52", "beta", "26.6")
    assert_equal(String(kept), '{"version":"27.2","build":"27B52","channel":"beta","requires_macos":"26.6"}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
