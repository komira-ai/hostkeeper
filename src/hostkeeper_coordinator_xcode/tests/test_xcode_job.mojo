# =============================================================================
# test_xcode_job.mojo -- the job `xcode-feed`: the list read from a fake origin, kept, and compared with what the store holds
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/xcode_job_tests.rs that are about the read of the list, what it keeps and the
# job's prune: `a_new_release_with_nothing_held_raises_one_warning_naming_it`, `a_release_the_store_holds_raises_nothing`,
# `the_alert_clears_when_the_store_holds_the_release`, `only_betas_and_release_candidates_newer_than_the_held_release_raise_nothing`,
# `a_body_that_is_not_a_list_is_a_warning_and_keeps_the_list`, `an_answer_of_500_is_a_warning_and_keeps_the_list`,
# `a_refused_connection_is_a_warning_and_keeps_the_list`, `without_a_feed_address_nothing_is_read`,
# `a_coordinator_without_an_https_client_fails_the_read`, `a_store_that_refuses_the_list_fails_the_read`,
# `a_failed_read_raises_no_alert_when_nothing_is_waiting`, `a_failed_read_leaves_the_one_waiting_alert_as_it_was` and
# `the_job_prunes_the_store_whether_the_list_is_read_or_not`. The fixture is the Rust crate's tests/fixtures/xcode/data.json, staged
# at `data.json` by the BUCK's `test_data`.
#
# Differences from the Rust tests:
# - An alert is the alerts package's: what these tests ask of the list is the release the alert names
#   (`release_waiting`) and its text (`waiting_message`). The assertions on the alert's kind, severity, first and last observed time and on
#   the whole list of alerts of every kind are in the alerts package's test_alerts_xcode_feed.mojo: `a_new_release_with_nothing_held_raises_one_warning_naming_it`
#   (the alert's severity and version), `the_alert_clears_when_the_store_holds_the_release` and `a_failed_read_raises_no_alert_when_
#   nothing_is_waiting` (no alert of any kind), `a_failed_read_leaves_the_one_waiting_alert_as_it_was` (the alert equal but for its last
#   seen time).
# - The warning line of a failed read is the job's answer (`FeedJobRan.warning`), not a line read from a captured log.
# - `over_files_the_list_is_read_at_once_and_again_after_a_day` and the loop of `without_a_feed_address_nothing_is_read` are the loop of
#   the job, which is step H14's; `a_store_that_panics_fails_the_read` has no counterpart (no panic to catch).
#
# New: `a_list_kept_after_a_failed_read_still_names_the_release_waiting`, `a_job_with_no_store_prunes_and_lapses_nothing`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_groups.seams import ReadError
from hostkeeper_coordinator_groups.testing import GroupsRig
from hostkeeper_coordinator_groups.testing_repositories import FakeOrigin
from hostkeeper_coordinator_groups.repository_origin import NoOrigin
from hostkeeper_coordinator_xcode.testing_service import FakeHeld, Failing, Farm, FarmXcode, pruned_reason, removal, stored
from hostkeeper_coordinator_xcode.testing_xcode import body, entry, fixture, id, release
from hostkeeper_coordinator_xcode.xcode_feed import FeedError, FeedUrl, waiting_message
from hostkeeper_coordinator_xcode.xcode_fs import RealFs
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases, NoXcodeStore
from hostkeeper_coordinator_xcode.xcode_read import read_xcode_feed, xcode_feed_job
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease

comptime FEED: StaticString = "https://origin.test/data.json"
"""The address of the list at the fake origin."""

comptime TARGET: StaticString = "/data.json"
"""Where the fake origin keeps it."""

comptime WAITING_27_2: StaticString = "Xcode 27.2 (27B52), which requires macOS 26.6 or later, is released and the coordinator's Xcode store holds no release as new: add it from a Mac signed in to the Apple developer account with `hk xcode add 27.2`"
"""The message of the alert for Xcode 27.2 (27B52) when the store holds nothing as new."""

comptime FAILED: StaticString = "the list of Xcode releases could not be read; the job reads it again at its next run"
"""What the job says of a read that failed."""

comptime Watched = Xcode[MemoryReleases, FakeHeld, RealFs]
"""An Xcode whose held releases a test sets."""


def _watched(feed: Optional[String]) raises -> Watched:
    """An Xcode reading the list at `feed` (none: the job is off) that holds nothing."""
    var xcode = Watched(MemoryReleases(), FakeHeld(List[XcodeId]()))
    if feed:
        xcode.feed = Optional[FeedUrl](FeedUrl.parse(feed.value()))
    return xcode^


def _serving(body: List[UInt8]) -> FakeOrigin:
    """An origin that answers 200 with `body` to the list."""
    var origin = FakeOrigin()
    origin.serve(String(TARGET), body.copy())
    return origin^


def _failing(name: String) -> FakeOrigin:
    """The origin of each way a read of the list fails: an answer of 500, a body that is no list, a refused connection."""
    var origin = FakeOrigin()
    if name == "status-500":
        origin.answer_status(String(TARGET), 500)
    elif name == "garbage":
        origin.serve_text(String(TARGET), "<html>no</html>")
    else:
        origin.fail_with(String(TARGET), ReadError(ReadError.CONNECT))
    return origin^


def _failing_reads() -> List[String]:
    var names = List[String]()
    names.append("status-500")
    names.append("garbage")
    names.append("refused")
    return names^


def _held(*ids: XcodeId) -> List[XcodeId]:
    var out = List[XcodeId]()
    for one in ids:
        out.append(one.copy())
    return out^


# Proves: after the job reads the real list, with an Xcode store that holds nothing, the release the alert waits for is 27.2
# (27B52), whose message names it, the macOS it requires and the verb that pushes it; the 12 releases read are kept.
# Catches: a job that reads the list and keeps it where the alerts do not look, an alert for a beta or a release candidate (27.3 is
# newer than 27.2), and a list that is not parsed whole.
def test_a_new_release_with_nothing_held_waits_for_27_2_naming_it() raises:
    var xcode = _watched(String(FEED))
    var origin = _serving(fixture())
    assert_equal(read_xcode_feed(xcode, origin), 12)
    assert_equal(len(xcode.known.known()), 12)
    var waiting = xcode.release_waiting()
    assert_true(Bool(waiting))
    assert_true(waiting.value().id == id("27.2", "27B52"))
    assert_equal(waiting_message(waiting.value()), String(WAITING_27_2))
    assert_equal(origin.heard[0], "origin.test/data.json")


# Proves: when the Xcode store already holds 27.2 (27B52), reading the same list leaves no release waiting.
# Catches: an alert for a release the store holds.
def test_a_release_the_store_holds_waits_for_nothing() raises:
    var xcode = _watched(String(FEED))
    xcode.held.ids = _held(id("27.2", "27B52"))
    var origin = _serving(fixture())
    assert_equal(read_xcode_feed(xcode, origin), 12)
    assert_false(Bool(xcode.release_waiting()))


# Proves: a release waited for while the store holds nothing is no longer waited for at the next look after the store holds it.
# Catches: an alert that stays after the store holds the release.
def test_the_waiting_release_clears_when_the_store_holds_the_release() raises:
    var xcode = _watched(String(FEED))
    var origin = _serving(fixture())
    assert_equal(read_xcode_feed(xcode, origin), 12)
    assert_true(Bool(xcode.release_waiting()))
    xcode.held.ids = _held(id("27.2", "27B52"))
    assert_false(Bool(xcode.release_waiting()))


# Proves: a list whose only entries newer than the release the store holds (27.1, 27A9275) are a beta and a release candidate
# leaves no release waiting.
# Catches: a beta or a release candidate counted as a release that is waiting.
def test_only_betas_and_release_candidates_newer_than_the_held_release_wait_for_nothing() raises:
    var entries = List[String]()
    entries.append(entry("27.2", "27B5038j", "beta", "26.6"))
    entries.append(entry("27.2", "27B48", "rc", "26.6"))
    entries.append(entry("27.1", "27A9275", "release", "26.6"))
    var xcode = _watched(String(FEED))
    xcode.held.ids = _held(id("27.1", "27A9275"))
    var origin = _serving(body(entries))
    assert_equal(read_xcode_feed(xcode, origin), 3)
    assert_false(Bool(xcode.release_waiting()))


def _kept_before(mut xcode: Watched) raises:
    """Seeds the list `xcode` kept before with the release 27.1 (27A9275), which the store holds."""
    var before = List[XcodeRelease]()
    before.append(release("27.1", "27A9275", Channel.RELEASE))
    xcode.known.keep(before)
    xcode.held.ids = _held(id("27.1", "27A9275"))


def _failed_job_keeps_the_list(name: String) raises -> String:
    """Runs the job over the failing read `name` with the list of 27.1 kept: what it kept stands, and nothing waits. The warning."""
    var rig = GroupsRig()
    var xcode = _watched(String(FEED))
    _kept_before(xcode)
    var origin = _failing(name)
    var ran = xcode_feed_job(rig.c.core, xcode, origin, List[XcodeId]())
    assert_true(Bool(ran.read))
    var kept = xcode.known.known()
    assert_equal(len(kept), 1)
    assert_true(kept[0] == release("27.1", "27A9275", Channel.RELEASE))
    assert_false(Bool(xcode.release_waiting()))
    assert_equal(len(origin.heard), 1)
    assert_true(Bool(ran.warning()))
    return ran.warning().value()


# Proves: an answer that is not JSON is a warning that names the parse failure and the address, the list kept before stands, and
# nothing waits; the read itself returns the failure.
# Catches: a list replaced by one that was not read, a failed read that is an error line or an alert, and a warning that does not say
# why.
def test_a_body_that_is_not_a_list_is_a_warning_and_keeps_the_list() raises:
    var warning = _failed_job_keeps_the_list("garbage")
    assert_true(warning.startswith(String(FAILED) + " why=the list is not a JSON array of releases: "))
    assert_true(warning.endswith(" url=https://origin.test/data.json"))
    var xcode = _watched(String(FEED))
    var origin = _failing("garbage")
    var refused = False
    try:
        _ = read_xcode_feed(xcode, origin)
    except e:
        refused = e.kind == FeedError.NOT_LIST
    assert_true(refused)


# Proves: an answer of 500 is a warning that names the status and the address, the list kept before stands, and nothing waits.
# Catches: a status that is read as a list, and a failed read that is an alert.
def test_an_answer_of_500_is_a_warning_and_keeps_the_list() raises:
    assert_equal(
        _failed_job_keeps_the_list("status-500"),
        String(FAILED) + " why=the list could not be read: the origin answered 500 url=https://origin.test/data.json",
    )


# Proves: a connection that is refused is a warning that says the connection failed, the list kept before stands, and nothing waits.
# Catches: a failed dial that ends the job or raises an alert.
def test_a_refused_connection_is_a_warning_and_keeps_the_list() raises:
    assert_equal(
        _failed_job_keeps_the_list("refused"),
        String(FAILED) + " why=the list could not be read: the connection failed url=https://origin.test/data.json",
    )


# Proves: with a newer release kept and not held, a failed read of the list (an answer of 500, a body that is not a list, a refused
# connection) leaves the release waiting, and the list kept, as they were.
# Catches: a failed read that clears the release waiting, or changes the list.
def test_a_failed_read_leaves_the_release_waiting_as_it_was() raises:
    var names = _failing_reads()
    for i in range(len(names)):
        var rig = GroupsRig()
        var xcode = _watched(String(FEED))
        var kept = List[XcodeRelease]()
        kept.append(release("27.2", "27B52", Channel.RELEASE))
        kept.append(release("27.1", "27A9275", Channel.RELEASE))
        xcode.known.keep(kept)
        xcode.held.ids = _held(id("27.1", "27A9275"))
        var before = xcode.release_waiting()
        assert_true(Bool(before) and before.value().id == id("27.2", "27B52"))
        var origin = _failing(names[i])
        var ran = xcode_feed_job(rig.c.core, xcode, origin, List[XcodeId]())
        assert_true(Bool(ran.read), names[i])
        var after = xcode.release_waiting()
        assert_true(Bool(after) and after.value() == before.value(), names[i])
        assert_equal(len(xcode.known.known()), 2, names[i])


# Proves: a list kept by an earlier read still names the release waiting after a read that fails, and a job with nothing kept names
# none.
# Catches: a failed read that empties the list.
def test_a_list_kept_after_a_failed_read_still_names_the_release_waiting() raises:
    var rig = GroupsRig()
    var xcode = _watched(String(FEED))
    var good = _serving(fixture())
    var first = xcode_feed_job(rig.c.core, xcode, good, List[XcodeId]())
    assert_false(Bool(first.read))
    assert_false(Bool(first.warning()))
    assert_true(Bool(xcode.release_waiting()))
    var bad = _failing("status-500")
    var second = xcode_feed_job(rig.c.core, xcode, bad, List[XcodeId]())
    assert_true(Bool(second.read))
    assert_equal(len(xcode.known.known()), 12)
    assert_true(Bool(xcode.release_waiting()))


# Proves: without a feed address the coordinator does not read the list: the read returns 0 and keeps nothing, the job dials nothing,
# and `reads_feed` says so.
# Catches: a read of a third party that no operator asked for.
def test_without_a_feed_address_nothing_is_read() raises:
    var rig = GroupsRig()
    var xcode = _watched(Optional[String]())
    var origin = _serving(fixture())
    assert_false(xcode.reads_feed())
    assert_equal(read_xcode_feed(xcode, origin), 0)
    assert_equal(len(xcode.known.known()), 0)
    var ran = xcode_feed_job(rig.c.core, xcode, origin, List[XcodeId]())
    assert_false(Bool(ran.read))
    assert_false(Bool(ran.warning()))
    assert_equal(len(origin.heard), 0)


# Proves: a coordinator with a feed address and no HTTPS client fails the read with a message that says so, and the job warns.
# Catches: a read that panics or silently succeeds without a client.
def test_a_coordinator_without_an_https_client_fails_the_read() raises:
    var rig = GroupsRig()
    var xcode = _watched(String(FEED))
    var none = NoOrigin()
    var refused = Optional[FeedError]()
    try:
        _ = read_xcode_feed(xcode, none)
    except e:
        refused = Optional[FeedError](e^)
    assert_true(Bool(refused))
    assert_true(refused.value() == FeedError(FeedError.READ, "the coordinator has no HTTPS client"))
    assert_equal(String(refused.value()), "the list could not be read: the coordinator has no HTTPS client")
    var ran = xcode_feed_job(rig.c.core, xcode, none, List[XcodeId]())
    assert_true(ran.warning().value().find("the coordinator has no HTTPS client").or_else(-1) > 0)


# Proves: a store that refuses the list makes the read return its message as the failure, and the job warns.
# Catches: a failed keep that is dropped, or one that is an error line.
def test_a_store_that_refuses_the_list_fails_the_read() raises:
    var rig = GroupsRig()
    var xcode = Xcode[Failing, FakeHeld, RealFs](Failing("disk full"), FakeHeld(List[XcodeId]())).with_feed(
        Optional[FeedUrl](FeedUrl.parse(String(FEED)))
    )
    var origin = _serving(fixture())
    var refused = Optional[FeedError]()
    try:
        _ = read_xcode_feed(xcode, origin)
    except e:
        refused = Optional[FeedError](e^)
    assert_true(refused.value() == FeedError(FeedError.KEEP, "disk full"))
    var ran = xcode_feed_job(rig.c.core, xcode, origin, List[XcodeId]())
    assert_equal(
        ran.warning().value(),
        String(FAILED) + " why=the list could not be kept: disk full url=https://origin.test/data.json",
    )


# Proves: a job of a coordinator with a feed and no store prunes and lapses nothing, and says so.
# Catches: a prune or a lapse that fails, or audits, without a store.
def test_a_job_with_no_store_prunes_and_lapses_nothing() raises:
    var rig = GroupsRig()
    var xcode = _watched(String(FEED))
    var origin = _serving(fixture())
    var audited = len(rig.c.core.ops.audit_after(0))
    var ran = xcode_feed_job(rig.c.core, xcode, origin, List[XcodeId]())
    assert_equal(len(ran.pruned), 0)
    assert_equal(len(ran.lapsed), 0)
    assert_equal(len(rig.c.core.ops.audit_after(0)), audited)


def _pruned_whether(name: String, listed: Bool) raises:
    var farm = Farm()
    farm.xcode.feed = Optional[FeedUrl](FeedUrl.parse(String(FEED)))
    farm.group_keeping("alpha", 1)
    var oldest = farm.add("27.1", "27A10")
    var second = farm.add("27.2", "27B20")
    var newest = farm.add("27.3", "27C30")
    var held = farm.held()
    assert_equal(len(held), 3)
    assert_true(held[0] == newest.sha256 and held[1] == second.sha256 and held[2] == oldest.sha256, name)
    var origin = FakeOrigin()
    if listed:
        origin.serve(String(TARGET), fixture())
    else:
        origin.answer_status(String(TARGET), 500)

    var ran = xcode_feed_job(farm.world.rig.c.core, farm.xcode, origin, List[XcodeId]())

    assert_equal(len(farm.held()), 1, name)
    assert_equal(farm.held()[0], newest.sha256, name)
    assert_true(farm.files_gone(second) and farm.files_gone(oldest), name)
    assert_equal(len(ran.pruned), 2, name)
    assert_true(ran.pruned[0] == second.sha256 and ran.pruned[1] == oldest.sha256, name)
    var removals = farm.removals()
    assert_equal(len(removals), 2, name)
    assert_true(removals[0] == removal(removals[0].seq, "coordinator", second, pruned_reason(second)), name)
    assert_true(removals[1] == removal(removals[1].seq, "coordinator", oldest, pruned_reason(oldest)), name)
    var audited = len(farm.world.audit())
    var again = xcode_feed_job(farm.world.rig.c.core, farm.xcode, origin, List[XcodeId]())
    assert_equal(len(again.pruned), 0, name)
    assert_equal(len(farm.world.audit()), audited, name)
    assert_equal(len(farm.held()), 1, name)
    assert_equal(Bool(ran.warning()), not listed, name)


# Proves: the job, run once over a real Xcode store holding the archives of 27.1, 27.2 and 27.3 and a group that keeps 1 Xcode
# release, prunes the store to 27.3 whether the list is read (200) or the read fails (500): the two older archives' files are gone,
# and the audit holds exactly one `xcode_remove` by `coordinator` for each of them, naming the release and archive; a second run
# changes nothing.
# Catches: a job that does not prune, one that prunes only when the list was read (the prune must not wait for the origin), and a
# prune with no audit line or under another name.
def test_the_job_prunes_the_store_whether_the_list_is_read_or_not() raises:
    _pruned_whether("read", True)
    _pruned_whether("failed", False)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
