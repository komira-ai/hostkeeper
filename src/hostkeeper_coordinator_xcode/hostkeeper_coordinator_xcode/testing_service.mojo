# =============================================================================
# testing_service.mojo -- what the tests of the Xcode calls and the daily job stand on.
# =============================================================================
#
# Ports the helpers of crates/hostkeeper-coordinator/src/xcode_service_tests.rs and xcode_job_tests.rs (`stored`, `Farm`, `removal`,
# `remove_of`): a coordinator over a world of groups (the groups' `World`: an in-memory store and an enrollment that can be told to
# fail) that keeps Xcode archives in a scratch directory of its own, the archives a test stores, and the audit entry a removal
# makes. Public, because a test cannot import another test file.
# =============================================================================

from hostkeeper_proto.hostgroups import MaintenancePolicy, RolloutPolicy
from hostkeeper_proto.hostgroups import LinuxScope as ProtoLinuxScope
from hostkeeper_proto.xcode import ListXcodeRequest, RemoveXcodeRequest

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import XCODE_REMOVE
from hostkeeper_coordinator_groups.testing_host_groups import SELF, World, empty_policy, packages_of
from hostkeeper_coordinator_xcode.testing_store import FaultyFs, Scratch, exists, make_dir
from hostkeeper_coordinator_xcode.xcode_fs import RealFs, StoreFs
from hostkeeper_coordinator_xcode.xcode_service import xcode_list, xcode_remove
from hostkeeper_coordinator_xcode.xcode_known import KnownError, KnownReleases, MemoryReleases, NoXcodeStore, XcodeHeld
from hostkeeper_coordinator_xcode.xcode_state import Xcode
from hostkeeper_coordinator_xcode.xcode_store import Archive, Digesting, XcodeStore, bytes_of
from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeRelease, XcodeVersion

comptime AT: UInt64 = 1_800_000_000
"""The time the archives of the tests were stored, in unix seconds."""

comptime WHY: StaticString = "superseded by a newer build"
"""The reason of the operator's removals."""

comptime FarmXcode = Xcode[MemoryReleases, NoXcodeStore, RealFs]
"""The Xcode of a test's coordinator: the list in memory, the store over the real file calls."""


struct FakeHeld(XcodeHeld):
    """An Xcode store that holds `ids`, or cannot be read (`down`)."""

    var ids: List[XcodeId]
    """What it holds."""
    var down: Bool
    """Whether it cannot be read."""

    def __init__(out self, var ids: List[XcodeId], down: Bool = False):
        self.ids = ids^
        self.down = down

    def held_releases(mut self) raises KnownError -> List[XcodeId]:
        if self.down:
            raise KnownError("the store is down")
        return self.ids.copy()


struct Failing(KnownReleases):
    """A list whose keep fails with `why`; what it was given it does not keep."""

    var why: String
    """The reason of the failure."""

    def __init__(out self, why: String):
        self.why = why.copy()

    def keep(mut self, releases: List[XcodeRelease]) raises KnownError:
        raise KnownError(self.why)

    def known(mut self) raises KnownError -> List[XcodeRelease]:
        return List[XcodeRelease]()


def list_refusal[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](core: Core[B], mut xcode: Xcode[K, H, F], caller: Caller) -> Int:
    """The number of the refusal `Xcode.List` answers the caller with; 0 when it answers."""
    try:
        _ = xcode_list(core, xcode, caller, ListXcodeRequest())
    except refused:
        return refused.number
    return 0


def remove_refusal[
    B: Backend, K: KnownReleases, H: XcodeHeld, F: StoreFs
](core: Core[B], mut xcode: Xcode[K, H, F], caller: Caller, sha256: String, reason: String) -> Int:
    """The number of the refusal `Xcode.Remove` of `sha256` for `reason` answers the caller with; 0 when it removes."""
    try:
        _ = xcode_remove(core, xcode, caller, remove_of(sha256, reason))
    except refused:
        return refused.number
    return 0


def xcode_id(version: String, build: String) raises -> XcodeId:
    """The Xcode `version` of build `build`."""
    return XcodeId(XcodeVersion.parse(version), build)


def stored[F: StoreFs](mut store: XcodeStore[F], version: String, build: String, bytes: List[UInt8]) raises -> Archive:
    """Stores `bytes` in `store` as the archive of `version` and `build`, uploaded by `uploader`: its SHA-256 is the bytes' own."""
    var digest = Digesting()
    digest.feed(bytes)
    var sha256 = digest^.finish()
    var made = store.upload_file(sha256)
    made.file.write_all(bytes)
    var archive = Archive(sha256, xcode_id(version, build), UInt64(len(bytes)), "uploader", AT)
    _ = store.changing()
    store.commit(made.path, archive)
    store.done_changing()
    return archive^


def remove_of(sha256: String, reason: String) -> RemoveXcodeRequest:
    """`Xcode.Remove` of `sha256` for `reason`."""
    return RemoveXcodeRequest(sha256.copy(), reason.copy())


def subject_text(archive: Archive) -> String:
    """The subject the audit says a removal of `archive` concerned: `Xcode 27.2 (27B52) <sha256>`."""
    return "Xcode " + String(archive.id.version) + " (" + archive.id.build + ") " + archive.sha256


def removal(seq: UInt64, by: String, archive: Archive, reason: String) -> AuditEntry:
    """The entry `archive`'s removal by `by` for `reason` is audited as, by its number `seq`."""
    var entry = AuditEntry.new(by, String(XCODE_REMOVE))
    entry.seq = seq
    entry.reason = Optional[String](reason.copy())
    entry.subject = Optional[String](subject_text(archive))
    return entry^


def pruned_reason(archive: Archive) -> String:
    """The reason the prune of `archive` is audited with."""
    return "pruned: Xcode " + String(archive.id.version) + " (" + archive.id.build + "), sha256 " + archive.sha256


def keeping(keep: UInt32) -> RolloutPolicy:
    """A policy whose maintenance table keeps `keep` Xcode releases."""
    var table = MaintenancePolicy(0, Optional[String](), False, ProtoLinuxScope(0), Optional[UInt32](), Optional[UInt32](), 0, 0)
    table.xcode_keep = keep
    var policy = empty_policy()
    policy.maintenance = Optional[MaintenancePolicy](table^)
    return policy^


struct Farm(Movable):
    """A coordinator over a world of groups that keeps Xcode archives in a directory of its own."""

    var world: World
    """The groups' world: the coordinator and its enrollment."""
    var xcode: FarmXcode
    """What the coordinator has of Xcode, with the store over `dir`."""
    var dir: String
    """The store's directory."""

    def __init__(out self, max_bytes: UInt64 = 1 << 20) raises:
        """A farm whose store takes archives of at most `max_bytes` (1 MiB)."""
        self.world = World()
        self.dir = Scratch().at("xcode")
        make_dir(self.dir)
        self.xcode = FarmXcode(MemoryReleases(), NoXcodeStore()).with_store(
            XcodeStore[RealFs].open(RealFs(), self.dir, max_bytes, 0)
        )

    def add(mut self, version: String, build: String) raises -> Archive:
        """Stores an archive whose bytes name the build."""
        return stored(self.xcode.store.value(), version, build, bytes_of("xip of " + build))

    def group_keeping(mut self, name: String, keep: UInt32) raises:
        """Puts the group `name` keeping `keep` Xcode releases."""
        _ = self.world.put_with(name, packages_of(String(SELF)), Optional[RolloutPolicy](keeping(keep)))

    def removals(self) raises -> List[AuditEntry]:
        """The `xcode_remove` entries of the audit, oldest first."""
        var out = List[AuditEntry]()
        var all = self.world.audit()
        for i in range(len(all)):
            if all[i].action == String(XCODE_REMOVE):
                out.append(all[i].copy())
        return out^

    def held(mut self) raises -> List[String]:
        """The SHA-256 of each archive the store holds, newest release first."""
        var out = List[String]()
        var archives = self.xcode.store.value().archives()
        for i in range(len(archives)):
            out.append(archives[i].sha256.copy())
        return out^

    def files_gone(mut self, archive: Archive) raises -> Bool:
        """Whether neither file of `archive` is left."""
        return not exists(self.xcode.store.value().archive_path(archive.sha256)) and not exists(
            self.xcode.store.value().record_path(archive.sha256)
        )



struct FaultyFarm(Movable):
    """A coordinator over a world of groups whose Xcode store is over `FaultyFs`: a `Farm` whose store calls a test can make fail."""

    var world: World
    """The groups' world: the coordinator and its enrollment."""
    var xcode: Xcode[MemoryReleases, NoXcodeStore, FaultyFs]
    """What the coordinator has of Xcode, with the store over `dir` and `FaultyFs`, no fault set."""
    var dir: String
    """The store's directory."""

    def __init__(out self, max_bytes: UInt64 = 1 << 20) raises:
        """A farm whose store takes archives of at most `max_bytes` (1 MiB)."""
        self.world = World()
        self.dir = Scratch().at("xcode")
        make_dir(self.dir)
        self.xcode = Xcode[MemoryReleases, NoXcodeStore, FaultyFs](MemoryReleases(), NoXcodeStore()).with_store(
            XcodeStore[FaultyFs].open(FaultyFs(), self.dir, max_bytes, 0)
        )
