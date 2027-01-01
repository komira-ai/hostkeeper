# =============================================================================
# test_picks_release.mojo -- a release the store keeps, as the pick reads it.
# =============================================================================
#
# New behaviour tests of `pick_release_of` (picks_release.mojo), the port of what `Picks::keep_one` of
# crates/hostkeeper-coordinator/src/picks.rs reads off the typed `Release`: the Rust crate tests it through the picks of a
# coordinator (picks_tests.rs, readiness_restart_tests.rs), which run a rig; the entries, the locations, the readiness policy of
# the manifest and the index digest are asserted here on the release the store keeps.
# =============================================================================

from proto_codec import decode_json_lenient

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.repositories import Registry
from hostkeeper_coordinator_store.releases import Release as Kept

from hostkeeper_decide.testing import digest

from hostkeeper_proto.release import Target, TargetList

from hostkeeper_coordinator_fleet.macos_resolve import sources_of
from hostkeeper_coordinator_fleet.picks_release import _entry, _readiness, pick_release_of, pick_release_resolved
from hostkeeper_coordinator_fleet.releases import release_of
from hostkeeper_coordinator_fleet.testing_releases import komira_added, list_of, macos_entry


def _kept(targets: String, index: Optional[Digest] = Optional[Digest]()) raises -> Kept:
    return Kept.new(parse_document(targets), index.copy())


comptime TARGETS: StaticString = """{
  "linux-x86_64": {"entries": [
    {"installer": "apt", "digest": "DIGEST", "repository": "stable",
     "manifest": {"readiness": {"restartAfterSecs": "300", "maxRestartsPerHour": 2}}},
    {"installer": "deb", "digest": "DIGEST",
     "locations": [{"store": "github", "locator": "o/r/1/a.deb"}, {"store": "s3", "locator": "b/a.deb"}]}
  ]},
  "macos-arm64": {"entries": [{"installer": "macos-pkg", "digest": "DIGEST"}]}
}"""


def _targets() -> String:
    return String(TARGETS).replace("DIGEST", digest(3))


# Proves: each platform's list is read in its order: the installer and digest of an entry, the channel of a repository entry,
# the store of each location of an artifact entry, and the digest of the release index set with the targets.
# Catches: an entry dropped or reordered, a location lost, or an index digest left out of the order the pick makes.
def test_a_kept_release_is_read_into_the_entries_the_pick_chooses_from() raises:
    """A kept release is read into the entries the pick chooses from."""
    var made = pick_release_of(_kept(_targets(), Optional[Digest](Digest.parse(digest(9)))))
    assert_equal(made.index_digest.value().as_str(), digest(9))
    var linux = made.targets.get("linux-x86_64").value().copy()
    assert_equal(len(linux), 2)
    assert_equal(linux[0].installer, "apt")
    assert_equal(linux[0].digest, digest(3))
    assert_equal(linux[0].repository.value(), "stable")
    assert_equal(len(linux[0].stores), 0)
    assert_equal(linux[1].installer, "deb")
    assert_false(Bool(linux[1].repository))
    assert_equal(len(linux[1].stores), 2)
    assert_equal(linux[1].stores[1], "s3")
    assert_equal(len(made.targets.get("macos-arm64").value()), 1)
    assert_false(Bool(pick_release_of(_kept(_targets())).index_digest))


# Proves: the readiness policy of an entry's manifest is read in either spelling of its fields, as a number or the string proto3
# JSON writes a 64-bit number as, with 3 restarts an hour when none is given; and an entry with no readiness, a window of 0, a
# maximum of 0 or a maximum that does not fit has none.
# Catches: a policy read from the wrong spelling, so a manifest that asks for restarts is never restarted, or a restart ordered
# for a manifest that asked for none.
def test_the_readiness_policy_of_a_manifest_is_read_in_either_spelling() raises:
    """The readiness policy of a manifest is read in either spelling."""
    var made = pick_release_of(_kept(_targets()))
    var policy = made.targets.get("linux-x86_64").value()[0].readiness.value().copy()
    assert_equal(policy.restart_after_secs, UInt64(300))
    assert_equal(policy.max_per_hour, UInt32(2))
    assert_false(Bool(made.targets.get("linux-x86_64").value()[1].readiness))

    var shapes = List[String]()
    shapes.append('{"restart_after_secs": 60}')
    shapes.append('{"restartAfterSecs": 0}')
    shapes.append('{"restartAfterSecs": 60, "maxRestartsPerHour": 0}')
    shapes.append('{"restartAfterSecs": 60, "maxRestartsPerHour": 99999999999}')
    shapes.append('{"max_restarts_per_hour": 4}')
    shapes.append('{"restart_after_secs": "x"}')
    shapes.append('{"restart_after_secs": 45, "max_restarts_per_hour": 4}')
    var seen = List[String]()
    for i in range(len(shapes)):
        var found = _readiness(parse_document('{"readiness": ' + shapes[i] + "}"))
        if found:
            seen.append(String(found.value().restart_after_secs, "/", found.value().max_per_hour))
        else:
            seen.append("none")
    assert_equal(String(",").join(seen), "60/3,none,none,none,none,none,45/4")
    assert_false(Bool(_readiness(parse_document("{}"))))
    assert_false(Bool(_readiness(parse_document("[]"))))
    assert_false(Bool(_readiness(parse_document('{"readiness": {"restart_after_secs": true}}'))))
    assert_false(Bool(_entry(parse_document("7"))))
    var bare = pick_release_of(_kept('{"linux-x86_64": {"entries": [{"installer": "apt"}]}}'))
    assert_equal(len(bare.targets.get("linux-x86_64").value()), 1)
    assert_equal(bare.targets.get("linux-x86_64").value()[0].digest, "")


# Proves: an entry keeps the JSON text it was read from, as a whole target: the installer, the digest and the locations an
# order will carry.
# Catches: an order that names no target, or a target of another entry.
def test_an_entry_keeps_the_text_of_its_target_for_the_order() raises:
    """An entry keeps the text of its target for the order."""
    var made = pick_release_of(_kept(_targets()))
    var entries = made.targets.get("linux-x86_64").value().copy()
    var read = decode_json_lenient[Target](entries[1].target_json)
    assert_equal(read.installer, "deb")
    assert_equal(read.digest, digest(3))
    assert_equal(len(read.locations), 2)
    assert_equal(read.locations[1].store, "s3")


# Proves: a release whose entry names a Mac's package by repository and version is picked with the entry resolved to the
# coordinator's own store, and one that names none is read as `pick_release_of` reads it.
# Catches: a Mac ordered the entry as the registry's channel (which it cannot fetch from), and a release with no named entry
# rewritten.
def test_a_release_that_names_a_package_by_version_is_picked_with_the_coordinators_location() raises:
    """A release that names a package by version is picked with the coordinator's location."""
    var sources = sources_of(Registry().put(komira_added(1)))
    var set = Dict[String, TargetList]()
    var entries = List[Target]()
    entries.append(macos_entry("web", "komira-testing", "2.0"))
    set["macos-arm64"] = list_of(entries^)
    var made = pick_release_resolved("web", release_of(set, Optional[Digest]()), sources)
    var entry = made.targets.get("macos-arm64").value()[0].copy()
    assert_false(Bool(entry.repository))
    assert_equal(len(entry.stores), 1)
    assert_equal(entry.stores[0], "coordinator")
    var plain = pick_release_resolved("web", _kept(_targets()), sources)
    assert_equal(plain.targets.get("linux-x86_64").value()[0].repository.value(), "stable")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
