# =============================================================================
# test_force_release.mojo -- the release a force records, and the versions the registry keeps for it.
# =============================================================================
#
# New behaviour tests of `recorded` (force.rs) and of `kept` (service.rs), which crates/hostkeeper-coordinator tests through
# a coordinator's force (force_tests.rs: a_force_of_a_release_records_one_digest_and_no_index,
# a_force_of_a_version_set_over_an_index_is_recorded_and_orders_no_host; and the registry's cap in registry tests): the release a
# force records and the versions the registry keeps past its cap are asserted here on the functions themselves.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.registry import Digest, Release
from hostkeeper_coordinator_store.releases import Release as Kept

from hostkeeper_decide.testing import digest, version

from hostkeeper_coordinator_fleet.force_release import KeptMarks, KeptVersions, recorded


def _kept(entry: String, index: Optional[Digest]) raises -> Kept:
    return Kept.new(parse_document('{"linux-x86_64":{"entries":[{"installer":"' + entry + '"}]}}'), index.copy())


# Proves: a version set with targets is recorded as the digest of its release index when one was set, else as the SHA-256 of the
# stored release: the same release records the same digest, another release another, and the record is a package digest.
# Catches: a force recorded with a digest that changes between calls, or the index digest passed over for a hash of the targets.
def test_a_release_is_recorded_as_its_index_digest_or_the_hash_of_its_stored_form() raises:
    """A release is recorded as its index digest or the hash of its stored form."""
    var indexed = recorded(_kept("apt", Optional[Digest](Digest.parse(digest(9)))))
    assert_true(indexed.value().kind == Release.PACKAGE)
    assert_equal(indexed.value().digest.as_str(), digest(9))
    var first = recorded(_kept("apt", Optional[Digest]()))
    var again = recorded(_kept("apt", Optional[Digest]()))
    var other = recorded(_kept("deb", Optional[Digest]()))
    assert_true(first.value().kind == Release.PACKAGE)
    assert_equal(len(first.value().digest.as_str().as_bytes()), 64)
    assert_equal(first.value().digest.as_str(), again.value().digest.as_str())
    assert_true(first.value().digest.as_str() != other.value().digest.as_str())
    assert_true(first.value().digest.as_str() != digest(9))


# Proves: the registry keeps a version of a service past its cap when it is the service's last good version or is marked bad,
# and one of a group's package when it is listed (a version a group recorded as good, or marked bad); no other.
# Catches: a registry that drops the version a rollback would go back to, or one that keeps every version for ever.
def test_the_registry_keeps_the_last_good_and_the_bad_versions_past_its_cap() raises:
    """The registry keeps the last good and the bad versions past its cap."""
    var marks = ServiceOps()
    marks.last_good = Optional[Version](version("2.0"))
    marks.bad.append(version("3.0"))
    var service = KeptMarks(marks^)
    assert_true(service.keeps(version("2.0")))
    assert_true(service.keeps(version("3.0")))
    assert_false(service.keeps(version("1.0")))
    assert_false(KeptMarks(ServiceOps()).keeps(version("2.0")))
    var listed = List[Version]()
    listed.append(version("2.5"))
    var package = KeptVersions(listed^)
    assert_true(package.keeps(version("2.5")))
    assert_false(package.keeps(version("2.0")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
