# =============================================================================
# force_release.mojo -- the release a force records, and the versions the registry keeps for it.
# =============================================================================
#
# The port of `recorded` of crates/hostkeeper-coordinator/src/force.rs and of `kept` of service.rs. A version set with
# targets is forced as its release: each host is ordered the entry picked for it, and the ops file records the release as one
# digest, the digest of the release index set with the targets, else the SHA-256 of the release's stored form. The registry of
# digests keeps a version past its cap whatever its age when it is its service's last good version or marked bad (`KeptMarks`),
# and in a group's package when a group recorded it as good or it is marked bad (`KeptVersions`).
#
# Differences from the Rust: `Keep` is a trait where the Rust passes a closure, so `kept` is the struct `KeptMarks`.
# =============================================================================

from crypto import hex_lower_array_32, sha256

from hostkeeper_wire import Version

from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.registry import Digest, Keep, Release
from hostkeeper_coordinator_store.releases import Release as Kept


struct KeptMarks(Keep, Copyable, Movable):
    """Whether the registry of digests keeps a version at its cap, whatever its age: the service's last good version and the
    versions marked bad, which `marks` holds."""

    var marks: ServiceOps

    def __init__(out self, var marks: ServiceOps):
        self.marks = marks^

    def keeps(self, version: Version) -> Bool:
        if self.marks.last_good and self.marks.last_good.value() == version:
            return True
        for i in range(len(self.marks.bad)):
            if self.marks.bad[i] == version:
                return True
        return False


struct KeptVersions(Keep, Copyable, Movable):
    """The versions the registry keeps at its cap whatever their age: those listed."""

    var versions: List[Version]

    def __init__(out self, var versions: List[Version]):
        self.versions = versions^

    def keeps(self, version: Version) -> Bool:
        for i in range(len(self.versions)):
            if self.versions[i] == version:
                return True
        return False


def recorded(release: Kept) -> Optional[Release]:
    """The release a force of a version set with targets records in the ops file, which names one digest: the digest of the
    release index set with the targets, else the SHA-256 of the release's stored form."""
    if release.index_digest:
        return Optional[Release](Release.package(release.index_digest.value().copy()))
    var bytes = List[UInt8]()
    var text = release.to_json().serialize()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        bytes.append(raw[i])
    return Optional[Release](Release.package(Digest(_checked=hex_lower_array_32(sha256(Span(bytes))))))
