# =============================================================================
# test_macos_resolve.mojo -- where a Mac finds the `.pkg` a release names by version.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/macos_resolve_tests.rs: named_version_resolves_to_a_coordinator_artifact_entry,
# hello_resolves_into_the_hostkeeper_dir_and_an_unlisted_package_uses_its_own, an_entry_with_no_source_resolves_to_nothing,
# a_resolved_entry_passes_the_daemons_artifact_checks, only_a_repository_with_a_macos_format_is_a_source and
# a_release_is_resolved_entry_by_entry_and_an_explicit_one_is_left_alone.
#
# Not ported here: a_mac_is_picked_the_resolved_entry_only_if_its_daemon_reads_the_coordinator, which runs a coordinator over a
# registry with heartbeats (the groups package's test_macos_pick.mojo); the resolved entry the pick reads is asserted in
# test_picks_release.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import encode_proto

from hostkeeper_config import Platform, ServiceName
from hostkeeper_proto.release import Blob, Location, Manifest, Target, TargetList
from hostkeeper_release.target import check_entry

from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.repositories import Registry

from hostkeeper_coordinator_fleet.macos_resolve import Source, has_named, is_named, resolve, resolved, sources_of
from hostkeeper_coordinator_fleet.releases import release_of, targets_of
from hostkeeper_coordinator_fleet.testing_releases import (
    hex,
    komira,
    komira_added,
    list_of,
    macos_entry,
    repository_entry,
)


def _registry() raises -> Registry:
    """The registry of an organisation's repository `komira`, put as `Repositories.Add` puts it."""
    return Registry().put(komira_added(1))


def _sources() raises -> OrderedMap[Source]:
    return sources_of(_registry())


def _same(a: Target, b: Target) raises -> Bool:
    return encode_proto(a) == encode_proto(b)


# Proves: a named-version entry of the repository `komira` resolves to the artifact entry daemons install: the installer, digest,
# size and manifest as CI sent them, no repository, no version, no attestation, and one location in the `coordinator` store whose
# locator is `repositories/komira/pkg/<dir>/<version>/<package>-<version>-macos-arm64.pkg`.
# Catches: a locator the coordinator does not serve, a pin or a size changed on the way, or an entry that still names a repository
# (and would be checked as one).
def test_named_version_resolves_to_a_coordinator_artifact_entry() raises:
    """A named-version entry resolves to a coordinator artifact entry."""
    var named = macos_entry("hostkeeper", "komira-testing", "0.1.306")
    var resolved_entry = resolve(named, "hostkeeper", "macos-arm64", _sources()).value().copy()
    var expected = named.copy()
    expected.repository = Optional[String]()
    expected.package_version = Optional[String]()
    var locations = List[Location]()
    locations.append(
        Location(
            "coordinator", "repositories/komira/pkg/hostkeeper/0.1.306/hostkeeper-0.1.306-macos-arm64.pkg"
        )
    )
    expected.locations = locations^
    assert_true(_same(resolved_entry, expected))
    assert_equal(resolved_entry.digest, named.digest)
    assert_equal(resolved_entry.bytes, UInt64(1000))
    assert_false(Bool(resolved_entry.attestation))
    assert_equal(resolved_entry.locations[0].store, "coordinator")


# Proves: hello's installer is found in hostkeeper's directory (the descriptor maps it), and a package the descriptor does not list
# is found in a directory of its own name.
# Catches: the directory taken from the package's name when the repository keeps it elsewhere.
def test_hello_resolves_into_the_hostkeeper_dir_and_an_unlisted_package_uses_its_own() raises:
    """Hello resolves into hostkeeper's directory and an unlisted package uses its own."""
    var hello = macos_entry("hello", "komira-stable", "0.1.306")
    var found = resolve(hello, "hello", "macos-arm64", _sources()).value().copy()
    assert_equal(
        found.locations[0].locator, "repositories/komira/pkg/hostkeeper/0.1.306/hello-0.1.306-macos-arm64.pkg"
    )
    var tierstore = macos_entry("tierstore", "komira-stable", "0.3.96")
    var other = resolve(tierstore, "tierstore", "macos-arm64", _sources()).value().copy()
    assert_equal(
        other.locations[0].locator, "repositories/komira/pkg/tierstore/0.3.96/tierstore-0.3.96-macos-arm64.pkg"
    )


# Proves: an entry resolves to nothing when its channel is no repository's, when the repository does not build for the platform,
# when the entry names no version, and when it names no repository.
# Catches: an entry ordered with a locator the coordinator could not serve.
def test_an_entry_with_no_source_resolves_to_nothing() raises:
    """An entry with no source resolves to nothing."""
    var named = macos_entry("hostkeeper", "komira-testing", "0.1.306")
    var sources = _sources()
    assert_false(
        Bool(resolve(macos_entry("hostkeeper", "other-testing", "1"), "hostkeeper", "macos-arm64", sources))
    )
    assert_false(Bool(resolve(named, "hostkeeper", "linux-x86_64", sources)))
    var unversioned = named.copy()
    unversioned.package_version = Optional[String]()
    assert_false(Bool(resolve(unversioned, "hostkeeper", "macos-arm64", sources)))
    var unnamed = named.copy()
    unnamed.repository = Optional[String]()
    assert_false(Bool(resolve(unnamed, "hostkeeper", "macos-arm64", sources)))
    assert_true(is_named(macos_entry("hostkeeper", "komira-testing", "1")))
    assert_false(is_named(repository_entry("web", "komira-testing")))


# Proves: the resolved entry passes the artifact checks the daemon runs on an entry of its installer for a Mac: `check_entry` on
# it, with the service and platform it is ordered for.
# Catches: a resolved entry the daemon would refuse (`target_invalid`) after the coordinator ordered it.
def test_a_resolved_entry_passes_the_daemons_artifact_checks() raises:
    """A resolved entry passes the daemon's artifact checks."""
    var named = macos_entry("web", "komira-testing", "2.0")
    var service = ServiceName.parse("web")
    check_entry(service, Platform.MACOS_ARM64, named)
    var resolved_entry = resolve(named, "web", "macos-arm64", _sources()).value().copy()
    check_entry(service, Platform.MACOS_ARM64, resolved_entry)


# Proves: the registry's sources are one per channel of a public repository whose descriptor has a macOS format (`komira`'s two),
# and none for a registry with no repository, for an entry put without a descriptor, and for a private one.
# Catches: a legacy apt entry claiming a macOS source it was never given, or a source made for a registry that holds nothing.
def test_only_a_repository_with_a_macos_format_is_a_source() raises:
    """Only a repository with a macOS format is a source."""
    assert_equal(len(sources_of(Registry())), 0)
    var fresh = _sources()
    assert_equal(len(fresh), 2)
    assert_equal(fresh.key_at(0), "komira-stable")
    assert_equal(fresh.key_at(1), "komira-testing")
    assert_equal(fresh.get("komira-testing").value().repository, "komira")
    assert_equal(len(fresh.get("komira-testing").value().platforms), 1)
    assert_equal(fresh.get("komira-testing").value().platforms[0], "macos-arm64")
    assert_equal(fresh.get("komira-testing").value().dir("hello"), "hostkeeper")
    assert_equal(fresh.get("komira-testing").value().dir("web"), "web")
    var legacy = Registry().put(komira(1))
    assert_equal(len(sources_of(legacy)), 0)
    var private = _registry().get("komira").value().repository.copy()
    private.access = "hosts"
    private.credential_file = "/etc/cred"
    assert_equal(len(sources_of(Registry().put(private^))), 0)
    # A descriptor that does not read names no macOS format.
    var broken = komira_added(1)
    broken.descriptor = List[UInt8]()
    assert_equal(len(sources_of(Registry().put(broken^))), 0)


def _release_of(var entries: List[Target]) -> Kept:
    var set = Dict[String, TargetList]()
    set["macos-arm64"] = list_of(entries^)
    return release_of(set, Optional[Digest]())


# Proves: a release that names no Mac's `.pkg` by version is left as it is (explicit-location entries included); one that does has
# each such entry resolved, the others kept in order, and an entry that does not resolve left out.
# Catches: a release with explicit `.pkg` locations rewritten, an entry that does not resolve ordered anyway, or a list reordered.
def test_a_release_is_resolved_entry_by_entry_and_an_explicit_one_is_left_alone() raises:
    """A release is resolved entry by entry and an explicit one is left alone."""
    var locations = List[Location]()
    locations.append(Location("komira-testing", "pkg/hostkeeper/1/x.pkg"))
    var explicit = Target(
        "macos-pkg", locations^, hex("b"), UInt64(5), Optional[Blob](), Optional[Manifest](),
        Optional[String](), Optional[String](),
    )
    var plain_entries = List[Target]()
    plain_entries.append(explicit.copy())
    var plain = _release_of(plain_entries^)
    assert_false(has_named(plain))
    assert_false(Bool(resolved("web", plain, _sources())))

    var named = macos_entry("web", "komira-testing", "2.0")
    var lost = macos_entry("web", "other-testing", "2.0")
    var mixed_entries = List[Target]()
    mixed_entries.append(explicit.copy())
    mixed_entries.append(named^)
    mixed_entries.append(lost^)
    var mixed = _release_of(mixed_entries^)
    assert_true(has_named(mixed))
    var kept = targets_of(resolved("web", mixed, _sources()).value())
    assert_equal(len(kept), 1)
    var entries = kept[0].list.entries.copy()
    assert_equal(len(entries), 2)
    assert_true(_same(entries[0], explicit))
    assert_equal(
        entries[1].locations[0].locator, "repositories/komira/pkg/web/2.0/web-2.0-macos-arm64.pkg"
    )
    # The release as stored is as it was.
    assert_equal(len(targets_of(mixed)[0].list.entries), 3)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
