# =============================================================================
# test_alerts_xcode_put.mojo -- the Xcode alerts a push raises and clears, as `Alerts.List` answers them.
# =============================================================================
#
# Restores the alert halves that the Xcode package's test_xcode_put.mojo and test_xcode_put_refused.mojo left for this step, from
# crates/hostkeeper-coordinator/src/xcode_put_tests.rs: `a_good_push_is_stored_listed_audited_and_clears_the_waiting_alert` and
# `a_second_build_under_a_held_version_is_refused_and_recorded` (the push, its answer and the store are asserted there; here the list of
# the alerts before and after).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.operator import AlertKind, ListAlertsRequest

from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_xcode.testing_put import (
    ARCHIVE,
    OTHER,
    feed,
    good_push,
    put_farm,
    send_as_operator,
    sha_of,
    uri_push,
    whole,
)
from hostkeeper_coordinator_xcode.testing_service import Farm
from hostkeeper_coordinator_xcode.testing_xcode import release
from hostkeeper_coordinator_xcode.xcode_version import Channel

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.observe import list_alerts
from hostkeeper_coordinator_alerts.testing_observe import Station
from hostkeeper_coordinator_alerts.thresholds import Thresholds


def _xcode_alerts(mut farm: Farm) raises -> List[String]:
    """The alerts of the Xcode store that the coordinator of `farm` lists now, each as its kind and its version."""
    var station = Station()
    var book = Book[NoRows](Thresholds())
    var seams = farm.world.group_seams()
    var all = list_alerts(
        book,
        farm.world.rig.c.core,
        farm.world.enrolled,
        station.enrollment,
        station.log,
        station.unhealthy,
        farm.xcode,
        seams,
        station.reads,
        caller(),
        ListAlertsRequest(),
    ).alerts.copy()
    var out = List[String]()
    for i in range(len(all)):
        if all[i].kind.value == AlertKind.ALERT_KIND_XCODE_RELEASE_WAITING:
            out.append(String("waiting ", all[i].version))
        elif all[i].kind.value == AlertKind.ALERT_KIND_XCODE_VERSION_TAKEN:
            out.append(String("taken ", all[i].version))
    return out^


# Proves: with the list read and the store empty, the alerts hold one `xcode_release_waiting` for 27.2; once the operator's push of 27.2
# (27B52) is stored, none.
# Catches: an alert that outlives the push that answers it, or a waiting release the alerts do not see.
def test_a_good_push_is_stored_listed_audited_and_clears_the_waiting_alert() raises:
    var farm = put_farm()
    assert_equal(_xcode_alerts(farm), ["waiting 27.2"])
    var body = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), body).status, 201)
    assert_equal(len(_xcode_alerts(farm)), 0)


# Proves: a second build under a version the store holds is refused, and the alerts list an `xcode_version_taken` for that version.
# Catches: a refusal that leaves no alert, and an alert naming the wrong version.
def test_a_second_build_under_a_held_version_is_refused_and_recorded() raises:
    var farm = put_farm()
    var list = feed()
    list.append(release("27.2", "27B53", Channel.RELEASE))
    farm.xcode.known.keep(list)
    var first = whole(ARCHIVE)
    assert_equal(send_as_operator(farm, good_push(ARCHIVE), first).status, 201)
    var body = whole(OTHER)
    assert_equal(send_as_operator(farm, uri_push(sha_of(OTHER), "27.2", "27B53"), body).status, 409)
    var found = _xcode_alerts(farm)
    assert_true("taken 27.2" in found)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
