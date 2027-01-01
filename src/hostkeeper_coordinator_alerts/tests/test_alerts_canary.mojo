# =============================================================================
# test_alerts_canary.mojo -- the alert of a canary that failed a release, after the beat that rolled the service back.
# =============================================================================
#
# Restores the alert half of crates/hostkeeper-coordinator/src/state_safety_rollout_tests.rs::
# a_canary_release_failure_meets_the_rollback_threshold_and_alerts, whose plan half is the fleet package's
# (test_reconcile_edges.mojo): the reconcile that rolls a canary service back, then two observations of the alerts.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_decide.testing import LEGACY, kbf_services, version

from hostkeeper_coordinator_fleet.reconcile import reconcile
from hostkeeper_coordinator_fleet.testing_rollback import NOW, def_of, farm, good, picked, release

from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import ops_on_fake

from hostkeeper_coordinator_alerts.alert_rows import NoRows
from hostkeeper_coordinator_alerts.book import Book
from hostkeeper_coordinator_alerts.derive import derive
from hostkeeper_coordinator_alerts.kind import Kind
from hostkeeper_coordinator_alerts.testing_book import count_lines
from hostkeeper_coordinator_alerts.testing_derive import UNIX, at, quiet_store
from hostkeeper_coordinator_alerts.thresholds import Thresholds

comptime CANARY: StaticString = 'rollback = "automatic"\ncanary = { count = 1 }'


# Proves: after the beat that rolls a canary service back (one canary failed 2.0, the version is marked bad and 1.0 is wanted again),
# the alerts derived are one `failed_canary` naming the service, the host and the target; observed twice, it is logged once, as an
# error line with the `canary_failed` token, `service=kbf`, `node_id=d0` and `version=2.0`.
# Catches: a canary failure that rolls back with no alert, one that names the wrong host or version, or one logged at each observation.
def test_a_canary_release_failure_meets_the_rollback_threshold_and_alerts() raises:
    var fake = Fake()
    var seeded = OpsState()
    _ = seeded.services.insert(String(LEGACY), good())
    var ops = ops_on_fake(fake, seeded^)
    var store = DesiredStore[Fake].open(Fake())
    store.set(String(LEGACY), StoreDesired.parse('{"version":"2.0","min_up":{"storage":0,"frontend":0}}'))
    var shape = release()
    var state = farm(6, 1, shape[0], shape[1])
    var versions = List[String]()
    versions.append(String("1.0"))
    versions.append(String("2.0"))
    picked(state, versions)
    reconcile(def_of(CANARY), ops, store, state, NOW)
    assert_equal(store.get(String(LEGACY)).value().version.as_str(), "1.0")

    var found = derive(state, ops.state(), kbf_services(), quiet_store(), at(NOW), Thresholds())
    var canaries = List[String]()
    for i in range(len(found)):
        if found[i].subject.kind == Kind.FAILED_CANARY:
            canaries.append(String(found[i].subject.service, " ", found[i].subject.host, " ", found[i].subject.version))
    assert_equal(len(canaries), 1)
    assert_equal(canaries[0], "kbf d0 2.0")

    var book = Book[NoRows](Thresholds())
    _ = book.observe(found, UNIX + UInt64(NOW))
    _ = book.observe(found, UNIX + UInt64(NOW + 15))
    assert_equal(count_lines(book.logged, 'alert="canary_failed"'), 1)
    assert_equal(count_lines(book.logged, "service=kbf node_id=d0 version=2.0"), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
