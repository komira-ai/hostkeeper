# =============================================================================
# test_alerts_xcode_feed.mojo -- `xcode_release_waiting` as `Alerts.List` answers it while the job `xcode-feed` reads the list.
# =============================================================================
#
# Restores the alert assertions that the Xcode package's test_xcode_job.mojo left for this step, from
# crates/hostkeeper-coordinator/src/xcode_job_tests.rs: `a_new_release_with_nothing_held_raises_one_warning_naming_it`,
# `a_release_the_store_holds_raises_nothing`, `the_alert_clears_when_the_store_holds_the_release`,
# `only_betas_and_release_candidates_newer_than_the_held_release_raise_nothing`, `a_failed_read_raises_no_alert_when_nothing_is_waiting`
# and `a_failed_read_leaves_the_one_waiting_alert_as_it_was`. The job, the read and the fake origin are the same as that file's.
#
# Not ported: `a_store_that_panics_fails_the_read` (no panic to catch in Mojo; the Xcode package's file says so).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator import Alert as ProtoAlert
from hostkeeper_proto.operator import AlertKind, AlertSeverity, ListAlertsRequest

from hostkeeper_coordinator_groups.seams import ReadError
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import World
from hostkeeper_coordinator_groups.testing_group_farm import new_farm
from hostkeeper_coordinator_groups.testing_repositories import FakeOrigin
from hostkeeper_coordinator_xcode.testing_service import FakeHeld
from hostkeeper_coordinator_xcode.testing_xcode import body, entry, fixture, id, release
from hostkeeper_coordinator_xcode.xcode_feed import FeedUrl
from hostkeeper_coordinator_xcode.xcode_fs import RealFs
from hostkeeper_coordinator_xcode.xcode_known import MemoryReleases
from hostkeeper_coordinator_xcode.xcode_read import read_xcode_feed, xcode_feed_job
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_version import Channel, XcodeId, XcodeRelease

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.observe import list_alerts
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime FEED: StaticString = "https://origin.test/data.json"
comptime TARGET: StaticString = "/data.json"

comptime WAITING_27_2: StaticString = "Xcode 27.2 (27B52), which requires macOS 26.6 or later, is released and the coordinator's Xcode store holds no release as new: add it from a Mac signed in to the Apple developer account with `hk xcode add 27.2`"

comptime Watched = Xcode[MemoryReleases, FakeHeld, RealFs]


def _watched() raises -> Watched:
    var xcode = Watched(MemoryReleases(), FakeHeld(List[XcodeId]()))
    xcode.feed = Optional[FeedUrl](FeedUrl.parse(String(FEED)))
    return xcode^


def _held(*ids: XcodeId) -> List[XcodeId]:
    var out = List[XcodeId]()
    for one in ids:
        out.append(one.copy())
    return out^


def _serving(body: List[UInt8]) -> FakeOrigin:
    var origin = FakeOrigin()
    origin.serve(String(TARGET), body.copy())
    return origin^


def _failing(name: String) -> FakeOrigin:
    var origin = FakeOrigin()
    if name == "status-500":
        origin.answer_status(String(TARGET), 500)
    elif name == "garbage":
        origin.serve_text(String(TARGET), "<html>no</html>")
    else:
        origin.fail_with(String(TARGET), ReadError(ReadError.CONNECT))
    return origin^


def _all(world: World, mut xcode: Watched, mut book: Book[NoRows]) raises -> List[ProtoAlert]:
    """`Alerts.List` over the coordinator of `world` whose Xcode is `xcode`: every alert, of every kind."""
    var station = Station()
    var seams = world.group_seams()
    return list_alerts(
        book,
        world.rig.c.core,
        world.enrolled,
        station.enrollment,
        station.log,
        station.unhealthy,
        xcode,
        seams,
        station.reads,
        caller(),
        ListAlertsRequest(),
    ).alerts.copy()


def _waiting(world: World, mut xcode: Watched) raises -> List[ProtoAlert]:
    """The `xcode_release_waiting` alerts after one more observation."""
    var book = Book[NoRows](Thresholds())
    var all = _all(world, xcode, book)
    var out = List[ProtoAlert]()
    for i in range(len(all)):
        if all[i].kind.value == AlertKind.ALERT_KIND_XCODE_RELEASE_WAITING:
            out.append(all[i].copy())
    return out^


# Proves: after the job reads the real list with an Xcode store that holds nothing, the alerts hold exactly one `xcode_release_waiting`,
# a warning for version 27.2 whose message names 27.2 (27B52), the macOS it requires and the verb that pushes it; the 12 releases read
# are kept.
# Catches: a job that reads the list and keeps it where the alerts do not look, an alert for a beta or a release candidate (27.3 is
# newer than 27.2), and a list that is not parsed whole.
def test_a_new_release_with_nothing_held_raises_one_warning_naming_it() raises:
    var world = new_farm()
    var xcode = _watched()
    var origin = _serving(fixture())
    assert_equal(read_xcode_feed(xcode, origin), 12)
    assert_equal(len(xcode.known.known()), 12)
    var alerts = _waiting(world, xcode)
    assert_equal(len(alerts), 1)
    assert_equal(alerts[0].severity.value, AlertSeverity.ALERT_SEVERITY_WARNING)
    assert_equal(alerts[0].version, "27.2")
    assert_equal(alerts[0].message, String(WAITING_27_2))


# Proves: when the Xcode store already holds 27.2 (27B52), reading the same list raises no `xcode_release_waiting`.
# Catches: an alert for a release the store holds.
def test_a_release_the_store_holds_raises_nothing() raises:
    var world = new_farm()
    var xcode = _watched()
    xcode.held.ids = _held(id("27.2", "27B52"))
    var origin = _serving(fixture())
    assert_equal(read_xcode_feed(xcode, origin), 12)
    assert_equal(len(_waiting(world, xcode)), 0)


# Proves: an alert raised for 27.2 (27B52) while the store holds nothing is gone at the next observation after the store holds it.
# Catches: an alert that stays after the store holds the release.
def test_the_alert_clears_when_the_store_holds_the_release() raises:
    var world = new_farm()
    var xcode = _watched()
    var origin = _serving(fixture())
    assert_equal(read_xcode_feed(xcode, origin), 12)
    assert_equal(len(_waiting(world, xcode)), 1)
    xcode.held.ids = _held(id("27.2", "27B52"))
    assert_equal(len(_waiting(world, xcode)), 0)


# Proves: a list whose only entries newer than the release the store holds (27.1, 27A9275) are a beta and a release candidate raises no
# `xcode_release_waiting`.
# Catches: a beta or a release candidate counted as a release that is waiting.
def test_only_betas_and_release_candidates_newer_than_the_held_release_raise_nothing() raises:
    var world = new_farm()
    var entries = List[String]()
    entries.append(entry("27.2", "27B5038j", "beta", "26.6"))
    entries.append(entry("27.2", "27B48", "rc", "26.6"))
    entries.append(entry("27.1", "27A9275", "release", "26.6"))
    var xcode = _watched()
    xcode.held.ids = _held(id("27.1", "27A9275"))
    var origin = _serving(body(entries))
    assert_equal(read_xcode_feed(xcode, origin), 3)
    assert_equal(len(_waiting(world, xcode)), 0)


def _names() -> List[String]:
    var names = List[String]()
    names.append("status-500")
    names.append("garbage")
    names.append("refused")
    return names^


# Proves: with nothing waiting (the store holds the newest release the list kept), a read of the list that fails (an answer of 500, a body
# that is not a list, a refused connection) leaves the alerts of every kind exactly as they were: none.
# Catches: a failed read that raises an alert of its own, of any kind, which the filtered tests above cannot see.
def test_a_failed_read_raises_no_alert_when_nothing_is_waiting() raises:
    var names = _names()
    for i in range(len(names)):
        var world = new_farm()
        var xcode = _watched()
        var kept = List[XcodeRelease]()
        kept.append(release("27.1", "27A9275", Channel.RELEASE))
        xcode.known.keep(kept)
        xcode.held.ids = _held(id("27.1", "27A9275"))
        var book = Book[NoRows](Thresholds())
        assert_equal(len(_all(world, xcode, book)), 0, names[i])
        var origin = _failing(names[i])
        var ran = xcode_feed_job(world.rig.c.core, xcode, origin, List[XcodeId]())
        assert_true(Bool(ran.read), names[i])
        assert_equal(len(_all(world, xcode, book)), 0, names[i])


# Proves: with a newer release kept and not held, the one `xcode_release_waiting` alert there is before a failed read of the list is the
# whole alert list after it, not doubled, with the same message and the same first observed second, and the list kept stands.
# Catches: a failed read that clears the alert of the release waiting, repeats it, raises it anew (a later first observed second), changes
# what it says, or adds an alert of another kind beside it.
def test_a_failed_read_leaves_the_one_waiting_alert_as_it_was() raises:
    var names = _names()
    for i in range(len(names)):
        var world = new_farm()
        var xcode = _watched()
        var kept = List[XcodeRelease]()
        kept.append(release("27.2", "27B52", Channel.RELEASE))
        kept.append(release("27.1", "27A9275", Channel.RELEASE))
        xcode.known.keep(kept)
        xcode.held.ids = _held(id("27.1", "27A9275"))
        var book = Book[NoRows](Thresholds())
        var before = _all(world, xcode, book)
        assert_equal(len(before), 1, names[i])
        assert_equal(before[0].kind.value, AlertKind.ALERT_KIND_XCODE_RELEASE_WAITING, names[i])
        assert_equal(before[0].version, "27.2", names[i])
        var origin = _failing(names[i])
        var ran = xcode_feed_job(world.rig.c.core, xcode, origin, List[XcodeId]())
        assert_true(Bool(ran.read), names[i])
        var after = _all(world, xcode, book)
        assert_equal(len(after), 1, names[i])
        assert_equal(after[0].kind.value, before[0].kind.value, names[i])
        assert_equal(after[0].version, before[0].version, names[i])
        assert_equal(after[0].message, before[0].message, names[i])
        assert_equal(after[0].first_observed_unix, before[0].first_observed_unix, names[i])
        assert_equal(len(xcode.known.known()), 2, names[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
