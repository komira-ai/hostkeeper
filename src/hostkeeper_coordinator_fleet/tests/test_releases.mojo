# =============================================================================
# test_releases.mojo -- the targets a version was set with, judged and told in the audit.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/releases_tests.rs, for what releases.mojo holds:
# targets_are_refused_for_a_package_digest_a_service_and_the_rules, an_index_set_beside_targets_is_kept_as_its_digest,
# the_audit_reason_names_the_version_the_workflow_the_index_and_every_entry,
# the_audit_reason_names_a_manifest_by_the_sha256_of_its_encoding, a_repository_entry_is_stored_with_its_repository_and_package_version
# and the_audit_reason_names_a_repository_entrys_repository_package_and_version.
#
# Not ported here, and why: a_release_is_read_back_from_its_json_as_it_was,
# releases_are_equal_by_encoded_targets_and_index_digest, a_stored_release_that_is_none_is_refused_by_reason and
# a_field_this_build_does_not_know_is_kept_as_read (the store's `Release` is the store's own, ported there in
# test_types_releases.mojo, the equality one as releases_are_equal_by_canonical_targets_and_index_digest), the four cap tests
# (ported in the store's test_registry_cap.mojo), the releases file tests
# (the_releases_file_is_written_as_this_text_and_read_back, a_releases_file_that_is_none_is_refused_by_reason,
# the_releases_file_is_beside_the_state_file) and
# the_previous_coordinators_reader_starts_on_a_releases_file_with_a_repository_entry (the releases file and the descriptor of the
# reflection reader, which are not ported at all). Every test of this file is a port; none is new.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower_array_32, sha256
from proto_codec import encode_proto

from hostkeeper_proto.release import Blob, Location, Manifest, Target, TargetList
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.registry import Digest

from hostkeeper_coordinator_fleet.releases import audit_reason, checked, release_of, targets_of
from hostkeeper_coordinator_fleet.testing_releases import (
    archive_targets,
    hex,
    list_of,
    manifest,
    repository_entry,
    repository_targets,
    targets,
)

comptime ARCHIVE_MANIFEST: StaticString = "ef988f5193350fca65f09260a1a6a02deacbb965292afdd4a760e03de317ea00"
"""The SHA-256 of the encoding of the manifest `min_hostkeeper = "0.4.0"` alone."""
comptime EMPTY: StaticString = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
"""The SHA-256 of no bytes: the manifest of an entry that has none."""


def _digest(c: String) raises -> Optional[Digest]:
    return Optional[Digest](Digest.parse(hex(c)))


def _refusal(service: String, set: Dict[String, TargetList], has_package_digest: Bool) raises -> String:
    """The text a set is refused with; fails when it is accepted."""
    try:
        _ = checked(service, set, has_package_digest, Optional[Digest]())
    except why:
        return String(why)
    raise Error("the targets were accepted")


def _sha_of(manifest: Manifest) raises -> String:
    return String(hex_lower_array_32(sha256(Span(encode_proto(manifest)))))


def _same(a: TargetList, b: TargetList) raises -> Bool:
    """Whether two lists encode to the same bytes."""
    return encode_proto(a) == encode_proto(b)


def _bare(installer: String, c: String) -> Target:
    return Target(
        installer, List[Location](), hex(c), UInt64(0), Optional[Blob](), Optional[Manifest](), Optional[String](),
        Optional[String](),
    )


# Proves: targets are judged before an index: with a package digest beside them, with a name that is no service, by the rules of
# the release (`target_invalid`, here no platform), in that order.
def test_targets_are_refused_for_a_package_digest_a_service_and_the_rules() raises:
    """Targets are refused for a package digest, a service and the rules, in that order."""
    assert_equal(
        _refusal("web", targets("web"), True), "index_invalid: targets are not set with a package digest"
    )
    assert_equal(_refusal("Not A Service", targets("web"), False), "no such service")
    assert_equal(
        _refusal("web", Dict[String, TargetList](), False), "target_invalid: the targets name no platform"
    )
    var ok = checked("web", targets("web"), False, Optional[Digest]())
    assert_true(ok == release_of(targets("web"), Optional[Digest]()))


# Proves: a release index set beside the targets is kept as its digest alone: the release holds the targets as set and the
# digest, whatever the targets and whatever text the index had.
def test_an_index_set_beside_targets_is_kept_as_its_digest() raises:
    """An index set beside targets is kept as its digest."""
    var ok = checked("web", archive_targets("web"), False, _digest("9"))
    assert_equal(ok.index_digest.value().as_str(), hex("9"))
    var set = archive_targets("web")
    var held = targets_of(ok)
    assert_equal(len(held), 2)
    assert_equal(held[0].platform, "linux-x86_64")
    assert_true(_same(held[0].list, set["linux-x86_64"]))
    assert_equal(held[1].platform, "macos-arm64")
    assert_true(_same(held[1].list, set["macos-arm64"]))
    var none = checked("web", targets("web"), False, Optional[Digest]())
    assert_false(Bool(none.index_digest))


# Proves: the audit reason names the version, the workflow when CI set it, the release index when there is one, then each platform
# in spelling order with its entries in list order, each as installer, digest and `manifest` with the SHA-256 of the manifest's
# encoding (that of no bytes for an entry without one), platforms apart by `; ` and entries by `, `.
def test_the_audit_reason_names_the_version_the_workflow_the_index_and_every_entry() raises:
    """The audit reason names the version, the workflow, the index and every entry."""
    var set = Dict[String, TargetList]()
    var x86 = List[Target]()
    x86.append(_bare("tarball", "b"))
    x86.append(_bare("deb", "a"))
    set["linux-x86_64"] = list_of(x86^)
    var arm = List[Target]()
    arm.append(_bare("rpm", "c"))
    set["linux-arm64"] = list_of(arm^)
    var platforms = String(
        "linux-arm64 rpm ", hex("c"), " manifest ", EMPTY, "; linux-x86_64 tarball ", hex("b"), " manifest ", EMPTY,
        ", deb ", hex("a"), " manifest ", EMPTY,
    )
    var release = release_of(set, Optional[Digest]())
    var version = Version.parse("2.0")
    assert_equal(audit_reason(version, release, Optional[String]()), String("2.0 with targets: ", platforms))
    assert_equal(
        audit_reason(version, release, Optional[String]("org/repo/set.yml@refs/heads/main")),
        String("2.0 with targets by workflow org/repo/set.yml@refs/heads/main: ", platforms),
    )
    var indexed = release_of(set, _digest("9"))
    assert_equal(
        audit_reason(version, indexed, Optional[String]()),
        String("2.0 with targets and release index ", hex("9"), ": ", platforms),
    )
    assert_equal(
        audit_reason(version, indexed, Optional[String]("w@r")),
        String("2.0 with targets by workflow w@r and release index ", hex("9"), ": ", platforms),
    )


# Proves: an entry's manifest is named by the SHA-256 of its protobuf encoding, by a golden digest of the encoding of a manifest
# with one field set.
def test_the_audit_reason_names_a_manifest_by_the_sha256_of_its_encoding() raises:
    """An entry's manifest is named by the SHA-256 of its protobuf encoding."""
    var set = Dict[String, TargetList]()
    var one = List[Target]()
    var archive = _bare("hostkeeper-archive", "a")
    archive.manifest = Optional[Manifest](manifest("web", "hostkeeper-archive"))
    one.append(archive^)
    set["linux-x86_64"] = list_of(one^)
    assert_equal(
        audit_reason(Version.parse("2.0"), release_of(set, Optional[Digest]()), Optional[String]()),
        String("2.0 with targets: linux-x86_64 hostkeeper-archive ", hex("a"), " manifest ", ARCHIVE_MANIFEST),
    )


# Proves: a release with a repository entry is stored with the entry's `repository` and `packageVersion` keys, as proto3 JSON
# spells them, beside its pin and manifest and no artifact key, and reads back as the lists it was made of.
# Catches: either field left out of the stored JSON, written under another key, or lost on the way back.
def test_a_repository_entry_is_stored_with_its_repository_and_package_version() raises:
    """A repository entry is stored with its repository and package version."""
    var release = release_of(repository_targets("web"), Optional[Digest]())
    var stored = release.to_json()
    var first = stored.get("targets").get("linux-x86_64").get("entries").element_at(0)
    assert_equal(first.get("installer").text, "apt")
    assert_equal(first.get("digest").text, hex("a"))
    assert_equal(first.get("repository").text, "komira-testing")
    assert_equal(first.get("packageVersion").text, "1:1.6.0-1")
    assert_equal(first.get("manifest").get("package").text, "web")
    assert_false(first.has("locations"))
    assert_false(first.has("attestation"))
    assert_false(stored.has("release_index_digest"))
    var set = repository_targets("web")
    var held = targets_of(release)
    assert_equal(len(held), 1)
    assert_true(_same(held[0].list, set["linux-x86_64"]))


# Proves: the audit reason names a repository entry by its installer, `repository` and its name, `package` and the manifest's
# package, `package_version` and its version, the pin and the manifest's SHA-256; an artifact entry beside it as before.
# Catches: a repository entry audited as an artifact, with no word of where it comes from.
def test_the_audit_reason_names_a_repository_entrys_repository_package_and_version() raises:
    """The audit reason names a repository entry's repository, package and version."""
    var set = repository_targets("web")
    var entries = set["linux-x86_64"].entries.copy()
    var release = release_of(set, Optional[Digest]())
    assert_equal(
        audit_reason(Version.parse("2.0"), release, Optional[String]()),
        String(
            "2.0 with targets: linux-x86_64 apt repository komira-testing package web package_version 1:1.6.0-1 ",
            hex("a"), " manifest ", _sha_of(entries[0].manifest.value()), ", tarball ", hex("c"), " manifest ",
            _sha_of(entries[1].manifest.value()),
        ),
    )
    # A repository entry with no manifest (never one a set keeps) is named all the same.
    var bare = repository_entry("web", "komira-testing")
    bare.manifest = Optional[Manifest]()
    bare.package_version = Optional[String]()
    bare.digest = hex("b")
    var lone = Dict[String, TargetList]()
    var only = List[Target]()
    only.append(bare^)
    lone["linux-x86_64"] = list_of(only^)
    assert_equal(
        audit_reason(Version.parse("2.0"), release_of(lone, Optional[Digest]()), Optional[String]()),
        String(
            "2.0 with targets: linux-x86_64 apt repository komira-testing package  package_version  ", hex("b"),
            " manifest ", EMPTY,
        ),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
