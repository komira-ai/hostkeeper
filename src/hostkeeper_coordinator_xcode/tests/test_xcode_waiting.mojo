# =============================================================================
# test_xcode_waiting.mojo -- the release the alerts wait for, and the alert's text (xcode_feed.mojo)
# =============================================================================
#
# Ports `the_fixture_waits_for_27_2`, `nothing_waits_once_the_store_holds_the_newest_release`,
# `waiting_compares_with_every_held_xcode`, `only_betas_and_candidates_wait_for_nothing` and
# `the_waiting_message_names_the_release_and_the_command` of crates/hostkeeper-coordinator/src/xcode_feed_tests.rs. The fixture is
# the Rust crate's tests/fixtures/xcode/data.json, staged at `data.json` by the BUCK's `test_data`.
#
# New: `of_two_releases_of_one_id_the_later_in_the_list_is_the_one_waited_for` (the last of equal maxima, as Rust's `max_by`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_xcode.testing_xcode import fixture_releases, id, release
from hostkeeper_coordinator_xcode.xcode_feed import waiting, waiting_message
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease


def _held(*ids: XcodeId) -> List[XcodeId]:
    var out = List[XcodeId]()
    for one in ids:
        out.append(one.copy())
    return out^


# Proves: the fixture's newest release is 27.2 (27B52), not the newer 27.3 betas nor the 27.2 release candidate, and it requires
# macOS 26.6.
# Catches: a beta or a candidate named as the release the store lacks.
def test_the_fixture_waits_for_27_2() raises:
    var newest = waiting(fixture_releases(), List[XcodeId]())
    assert_true(Bool(newest))
    assert_true(newest.value().id == id("27.2", "27B52"))
    assert_equal(newest.value().channel.kind, Channel.RELEASE)
    assert_equal(newest.value().requires_macos, "26.6")


# Proves: with nothing held the release waited for is the newest release, 27.2 (27B52), and a store that holds 27.2 (27B52) waits
# for nothing.
# Catches: an alert that never clears once the store holds the release, or one for a beta.
def test_nothing_waits_once_the_store_holds_the_newest_release() raises:
    var known = fixture_releases()
    var none_held = waiting(known, List[XcodeId]())
    assert_true(none_held.value().id == id("27.2", "27B52"))
    assert_false(Bool(waiting(known, _held(id("27.2", "27B52")))))


# Proves: a store that holds only an older release (27.1) still waits for 27.2; one that holds a newer one (27.3, a beta pushed by
# hand) waits for nothing; one that holds the same version at a later build waits for nothing; one that holds the same version at
# an earlier build still waits.
# Catches: an alert raised for a release the store already passed, or one missed for a store that is behind.
def test_waiting_compares_with_every_held_xcode() raises:
    var known = fixture_releases()
    var behind = waiting(known, _held(id("27.1", "27A9275"), id("27.0", "27A266a")))
    assert_true(behind.value().id == id("27.2", "27B52"))
    assert_false(Bool(waiting(known, _held(id("27.3", "27C5035i")))))
    assert_false(Bool(waiting(known, _held(id("27.2", "27B99")))))
    var earlier = waiting(known, _held(id("27.2", "27B48")))
    assert_true(earlier.value().id == id("27.2", "27B52"))
    assert_false(Bool(waiting(known, _held(id("27.1", "27A1"), id("27.9", "27Z1")))))


# Proves: a list of betas and candidates alone, and an empty list, wait for nothing, whatever the store holds.
# Catches: a first beta of a new Xcode raising the alert before there is a release to push.
def test_only_betas_and_candidates_wait_for_nothing() raises:
    var known = List[XcodeRelease]()
    known.append(release("28.0", "28A1", Channel.BETA))
    known.append(release("28.0", "28A2", Channel.RELEASE_CANDIDATE))
    assert_false(Bool(waiting(known, List[XcodeId]())))
    assert_false(Bool(waiting(List[XcodeRelease](), List[XcodeId]())))


# Proves: of two releases with one id (the list as a caller built it, not as `parse` keeps it) the later is the one named, as the
# Rust's `max_by` names the last of equal maxima.
# Catches: the wrong one of two equal releases named, so the alert shows another macOS than the one the list kept last.
def test_of_two_releases_of_one_id_the_later_in_the_list_is_the_one_waited_for() raises:
    var known = List[XcodeRelease]()
    known.append(XcodeRelease(id("27.2", "27B52"), Channel(Channel.RELEASE), "26.5"))
    known.append(XcodeRelease(id("27.2", "27B52"), Channel(Channel.RELEASE), "26.6"))
    assert_equal(waiting(known, List[XcodeId]()).value().requires_macos, "26.6")


# Proves: the alert's text names the version and build, the macOS it requires and the command that pushes it, exactly.
# Catches: an alert that does not say what to do.
def test_the_waiting_message_names_the_release_and_the_command() raises:
    assert_equal(
        waiting_message(release("27.2", "27B52", Channel.RELEASE)),
        "Xcode 27.2 (27B52), which requires macOS 26.6 or later, is released and the coordinator's Xcode store holds no"
        " release as new: add it from a Mac signed in to the Apple developer account with `hk xcode add 27.2`",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
