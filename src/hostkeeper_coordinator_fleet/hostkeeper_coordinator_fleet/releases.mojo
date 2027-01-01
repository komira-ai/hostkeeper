# =============================================================================
# releases.mojo -- the targets a version was set with, judged and told in the audit.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/releases.rs that the store's `releases.mojo` (the release kept, its stored JSON,
# its reader, `Book`, `record_release`) does not hold: `checked` (the rules of a set's targets: no package digest beside them,
# a service the coordinator names, then the rules of hostkeeper_release), `release_of` (`Release::new` over typed lists),
# `targets_of` (the typed lists of a release, platform by platform in the order of their spelling) and `audit_reason` (the
# reason of the `set_desired` audit entry of a set with targets).
#
# The release the store keeps holds the targets as proto3 canonical JSON; a typed list is made from it with the lenient decoder
# of the proto codec, which leaves a field this build does not know out, as the Rust's `DynamicMessage` reading does. A release
# is made from typed lists as the codec writes them as JSON, with the members of every object in key order.
#
# Not ported: the releases file (`releases_path`, `encode_file`, `parse_file`, `parse_file_by`), which belongs to the files
# backend that is not ported, and `target_list`, the descriptor of the reflection reader.
#
# Differences from the Rust: `checked` raises `ReleaseRefused`, which says what `SetError::TargetInvalid` and `DesiredError`
# (`index_invalid`, `no such service`) say, where the Rust's `SetError` is the service layer's enum.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from proto_codec import decode_json_lenient, encode_json, encode_proto

from hostkeeper_config import ServiceName
from hostkeeper_proto.release import Target, TargetList
from hostkeeper_release.target import check_targets
from hostkeeper_release.target_error import TargetError
from hostkeeper_wire import Version

from hostkeeper_coordinator_store._json import ObjectWriter, parse_document
from hostkeeper_coordinator_store.errors import DesiredError
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.releases import canonical_json


struct ReleaseRefused(Copyable, Movable, Writable):
    """Why the targets of a set are refused: `index_invalid`, a service the coordinator does not manage (the desired state's
    own words), or a rule of the release (`target_invalid: ...`)."""

    var desired: Optional[DesiredError]
    """The refusal of the desired state, when it is one."""
    var target: Optional[TargetError]
    """The rule of the release that is broken, when it is one."""

    def __init__(out self, var desired: Optional[DesiredError], var target: Optional[TargetError]):
        self.desired = desired^
        self.target = target^

    def write_to(self, mut writer: Some[Writer]):
        if self.desired:
            writer.write(self.desired.value())
        elif self.target:
            writer.write("target_invalid: ", self.target.value())


struct PlatformList(Copyable, Movable):
    """The typed list of one platform of a release."""

    var platform: String
    """The platform's spelling."""
    var list: TargetList

    def __init__(out self, platform: String, var list: TargetList):
        self.platform = platform.copy()
        self.list = list^


def release_of(targets: Dict[String, TargetList], var index_digest: Optional[Digest]) -> Kept:
    """The release of `targets`, set with the index of SHA-256 `index_digest`, if any (`Release::new`): each list as proto3
    canonical JSON, the members of every object in key order."""
    var out = ObjectWriter(True)
    for item in targets.items():
        try:
            out.put(item.key, parse_document(encode_json(item.value)))
        except:
            pass  # A list the codec wrote is JSON: never reached.
    return Kept(canonical_json(out^.build()), index_digest^)


def targets_of(release: Kept) -> List[PlatformList]:
    """The typed lists of `release`, platform by platform in the order of their spelling (`Release::targets`)."""
    var out = List[PlatformList]()
    for i in range(release.targets.num_members()):
        try:
            var platform = release.targets.key_at(i)
            var list = decode_json_lenient[TargetList](release.targets.value_at(i).serialize())
            out.append(PlatformList(platform, list^))
        except:
            pass  # A release read has lists that read: never reached.
    return out^


def checked(
    service: String, targets: Dict[String, TargetList], has_package_digest: Bool, index_digest: Optional[Digest]
) raises ReleaseRefused -> Kept:
    """The release of a set of `service` with `targets`, once they pass: no package digest beside them
    (`has_package_digest`, `index_invalid`); a service the coordinator names; the rules of the release (`target_invalid`). The
    release index the set carried, of SHA-256 `index_digest`, is kept as its digest and its text is not read."""
    if has_package_digest:
        raise ReleaseRefused(
            Optional[DesiredError](DesiredError.index_invalid("targets are not set with a package digest")),
            Optional[TargetError](),
        )
    var name: ServiceName
    try:
        name = ServiceName.parse(service)
    except:
        raise ReleaseRefused(Optional[DesiredError](DesiredError.unknown_service()), Optional[TargetError]())
    try:
        check_targets(name, targets)
    except why:
        raise ReleaseRefused(Optional[DesiredError](), Optional[TargetError](why))
    return release_of(targets, index_digest.copy())


def sha256_hex(bytes: List[UInt8]) -> String:
    """The SHA-256 of `bytes` in lower-case hex (`ops_file::digest`)."""
    return String(hex_lower_array_32(sha256(Span(bytes))))


def _manifest_digest(entry: Target) raises -> String:
    """The SHA-256 of the encoding of the entry's manifest; that of no bytes for an entry without one."""
    if entry.manifest:
        return sha256_hex(encode_proto(entry.manifest.value()))
    return sha256_hex(List[UInt8]())


def audit_reason(version: Version, release: Kept, workflow: Optional[String]) raises -> String:
    """The reason of the `set_desired` audit entry of a set of `version` with `release`, made by CI with the workflow
    `workflow` when it is CI's: the version, `with targets`, CI's workflow (`by workflow <owner>/<repo>/<path>@<ref>`) and the
    release index (`and release index <digest>`) when there are, then for each platform in the order of its spelling its
    entries in order, each as its installer, its artifact's digest, and `manifest` with the SHA-256 of the manifest's encoding.
    A repository entry names, between its installer and its digest (the pin), `repository <name> package <manifest.package>
    package_version <version>` (packages-repositories.md section 2.2)."""
    var reason = String(version.as_str(), " with targets")
    if workflow:
        reason += String(" by workflow ", workflow.value())
    if release.index_digest:
        reason += String(" and release index ", release.index_digest.value())
    var platforms = List[String]()
    var lists = targets_of(release)
    for i in range(len(lists)):
        var entries = List[String]()
        for j in range(len(lists[i].list.entries)):
            var entry = lists[i].list.entries[j].copy()
            var from_ = String()
            if entry.repository:
                var package = String()
                if entry.manifest and entry.manifest.value().package:
                    package = entry.manifest.value().package.value()
                from_ = String(
                    " repository ",
                    entry.repository.value(),
                    " package ",
                    package,
                    " package_version ",
                    entry.package_version.or_else(String()),
                )
            entries.append(String(entry.installer, from_, " ", entry.digest, " manifest ", _manifest_digest(entry)))
        platforms.append(String(lists[i].platform, " ", ", ".join(entries)))
    return String(reason, ": ", "; ".join(platforms))
