# =============================================================================
# desired_store.mojo -- the desired-state store: the desired state of each service, in memory over its backend.
# =============================================================================
#
# The port of the store half of crates/hostkeeper-coordinator/src/desired.rs (`DesiredStore`, `Recorded`, `Staging`) and of
# `DesiredStore`'s impl in desired_edit.rs (`staging`, `commit_staged`, `refresh` and the decision's seams); `Staged` is
# desired_edit.mojo's. The store keeps the state in memory under a lock of its own, and a change is made under its writers'
# lock: staged on the state in memory (`Staged`: `before` and `after`), committed through the backend as one commit, and
# taken into memory only when the commit landed. Over a backend that keeps write records (Postgres) a write also raises the
# service's generation by one in the same commit, and one that names `if_generation` is made only over that generation.
#
# Differences from the Rust code. (1) `DesiredStore::open(path, legacy)` and `open_syncing` are the files backend's (not ported,
# Decision D5): `open(backend)` reads what the backend holds, and the store makes no `NotSynced` of its own. (2) The Rust
# `keep: impl Fn(&Version) -> bool` is a `Keep`, a struct; `|_| true` is `KeepAll`. (3) The store holds its backend behind an
# `ArcPointer`, so that the edit that commits through the backend's own commit can name it (`Via`). (4) A store's writers' lock
# is taken for a `who` that each change makes up (a number that counts up from 2^32), as no thread's id can be read; the
# decision's seams (`hold_writers`) take the `who` the decision chose. (5) Not ported: `seed_repository`,
# `forget_repositories` (test helpers of the repositories' sets, the fleet's), `with_repositories` is `repositories()`, and
# `take_landed` (`Landing::desired_over` is the Postgres store's row converter and is not ported). (6) `set_group_version`
# (desired_groups.rs) is here, since only the store can stage in an edit; the reads of a group's desired state
# (`group_desired`, `of_def`) are the fleet's `desired_groups.mojo`.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, warn

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.desired import Desired, Held
from hostkeeper_coordinator_store.desired_edit import DesiredCell, Staged
from hostkeeper_coordinator_store.edit import Edit, Part, Scope
from hostkeeper_coordinator_store.errors import StoreError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName
from hostkeeper_coordinator_store.ordered import OrderedMap, key_less
from hostkeeper_coordinator_store.registry import Digest, Keep, Registry, Release
from hostkeeper_coordinator_store.releases import Release as Kept, record_release
from hostkeeper_coordinator_store.repositories import Registry as RepositoryRegistry
from hostkeeper_coordinator_store.via import Via
from hostkeeper_coordinator_store.write_record import Replaced, WriteAsk, WriteError, WriteId, WriteRecord
from hostkeeper_coordinator_store.writers import Writers, Writing


struct KeepAll(Keep, Copyable, Movable):
    """Keeps every version: nothing is dropped past the registry's cap (the Rust `|_| true`)."""

    def __init__(out self):
        pass

    def keeps(self, version: Version) -> Bool:
        return True


struct Recorded(Equatable, ImplicitlyCopyable, Copyable, Movable, Writable):
    """Whether a record wrote anything."""

    var _kind: UInt8

    comptime UNCHANGED = Recorded(0)
    """The state and the registry were what was asked: nothing was committed."""
    comptime WRITTEN = Recorded(1)
    """The state was committed."""

    def __init__(out self, kind: UInt8):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        if self._kind == 0:
            writer.write("Unchanged")
        else:
            writer.write("Written")


struct ServiceVersion(Copyable, Movable):
    """A service and one of its versions, named by a caller of `DesiredStore.releases_of`."""

    var service: String
    var version: Version

    def __init__(out self, var service: String, var version: Version):
        self.service = service^
        self.version = version^


struct ServiceRelease(Copyable, Movable):
    """The release a service's version was set with."""

    var service: String
    var version: String
    var release: Kept

    def __init__(out self, var service: String, var version: String, var release: Kept):
        self.service = service^
        self.version = version^
        self.release = release^


struct _Digests(Copyable, Movable):
    """The version and the digest or index a record puts in the service's registry."""

    var version: Version
    var release: Release

    def __init__(out self, var version: Version, var release: Release):
        self.version = version^
        self.release = release^


struct DesiredStore[B: Backend](Movable):
    """The desired state of each service, in memory over a backend."""

    var _backend: ArcPointer[Self.B]
    var _cell: ArcPointer[DesiredCell]
    var _writing: Writers

    def __init__(out self, var backend: Self.B, var held: Held):
        self._backend = ArcPointer[Self.B](backend^)
        self._cell = ArcPointer[DesiredCell](DesiredCell(held^))
        self._writing = Writers()

    @staticmethod
    def over(var backend: Self.B, var held: Held) -> Self:
        """A store over `backend` holding `held`, as the backend loaded it."""
        return Self(backend^, held^)

    @staticmethod
    def open(var backend: Self.B) raises StoreError -> Self:
        """A store over `backend` holding what it holds. Raises when the backend cannot read it."""
        var held: Held
        try:
            held = backend.load().desired.copy()
        except e:
            raise e^.into_store()
        return Self(backend^, held^)

    # ---- reads -----------------------------------------------------------------------------------

    def _who(self) -> UInt64:
        """A number for one change to take the writers' lock with."""
        self._cell[].mutex.lock()
        var who = self._cell[].next_who
        self._cell[].next_who += 1
        self._cell[].mutex.unlock()
        return who

    def _held(self) -> Held:
        self._cell[].mutex.lock()
        var out = self._cell[].held.copy()
        self._cell[].mutex.unlock()
        return out^

    def get(self, service: String) -> Optional[Desired]:
        """The desired state of `service`, if it has one."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.desired.get(service)
        self._cell[].mutex.unlock()
        return out^

    def all(self) -> OrderedMap[Desired]:
        """The desired state of every service, by service."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.desired.copy()
        self._cell[].mutex.unlock()
        return out^

    def digests(self, service: String) -> Registry:
        """The registry of digests of `service`: empty for one with none."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.digests_of(service)
        self._cell[].mutex.unlock()
        return out^

    def repositories(self) -> RepositoryRegistry:
        """The registry of package repositories held."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.repositories.copy()
        self._cell[].mutex.unlock()
        return out^

    def release(self, service: String, version: String) -> Optional[Kept]:
        """The release `version` of `service` was set with, if one was kept."""
        self._cell[].mutex.lock()
        var out = Optional[Kept]()
        var book = self._cell[].held.releases.get(service)
        if book:
            out = book.value().get(version)
        self._cell[].mutex.unlock()
        return out^

    def releases_of(self, other: List[ServiceVersion]) -> List[ServiceRelease]:
        """The releases kept of the version each service has as its desired state, and of `other`, by service and version,
        each once; a version with none kept is left out."""
        var held = self._held()
        var wanted = List[ServiceVersion]()
        for i in range(len(held.desired)):
            wanted.append(ServiceVersion(held.desired.key_at(i), held.desired.value_at(i).version.copy()))
        for i in range(len(other)):
            wanted.append(other[i].copy())
        var out = List[ServiceRelease]()
        for i in range(len(wanted)):
            var book = held.releases.get(wanted[i].service)
            if not book:
                continue
            var kept = book.value().get(wanted[i].version.as_str())
            if not kept:
                continue
            var at = len(out)
            var present_ = False
            for j in range(len(out)):
                if out[j].service == wanted[i].service and out[j].version == wanted[i].version.as_str():
                    present_ = True
                    break
                if _before(wanted[i].service, wanted[i].version.as_str(), out[j].service, out[j].version):
                    at = j
                    break
            if not present_:
                out.insert(at, ServiceRelease(wanted[i].service.copy(), wanted[i].version.as_str(), kept.take()))
        return out^

    def keeps_write_records(self) -> Bool:
        """Whether the backend keeps each service's write record."""
        return self._backend[].keeps_write_records()

    def write_record(self, service: String) -> Optional[WriteRecord]:
        """The record of `service`'s writes, over a backend that keeps them: the default for a service never written. None
        over one that keeps none."""
        if not self._backend[].keeps_write_records():
            return Optional[WriteRecord]()
        self._cell[].mutex.lock()
        var out = self._cell[].held.record_of(service)
        self._cell[].mutex.unlock()
        return Optional[WriteRecord](out^)

    # ---- writes ----------------------------------------------------------------------------------

    def set(self, service: String, var desired: Desired) raises StoreError:
        """Sets `service`'s state, with no release: committed first, in memory only when it landed."""
        _ = self._replace(service, desired^, Optional[_Digests](), KeepAll())

    def record[K: Keep](self, service: String, var desired: Desired, keep: K) raises StoreError -> Recorded:
        """Sets `service`'s state, and keeps the digest or index it names in the service's registry in the same commit.
        `Recorded.UNCHANGED` when the state and the registry are what was asked and the backend keeps no write record."""
        var digests = self._digests_of(desired)
        return self._replace(service, desired^, digests^, keep)

    def record_as[
        K: Keep
    ](
        self,
        service: String,
        var desired: Desired,
        keep: K,
        ask: WriteAsk,
        var release: Optional[Kept],
    ) raises WriteError -> Optional[WriteRecord]:
        """`record`, as the write `ask` asks: over the generation it names, with the write id it carries, and with
        `release` kept beside the version. Answers the service's record after the write, over a backend that keeps them.
        Raises `WriteError`: the generation is not the one asked, the backend keeps no record, or the store failed."""
        var digests = self._digests_of(desired)
        var staged = self._staged(service, desired^, digests^, release^, ask.write_id.copy(), keep, False)
        self._admit(staged.before, service, ask)
        var record = staged.after.records.get(service)
        try:
            _ = self.commit_staged(staged^)
        except e:
            raise WriteError.of_store(e)
        return record^

    def admits(self, service: String, ask: WriteAsk) raises WriteError:
        """Whether a write that asks `ask` may be made now."""
        self._admit(self._held(), service, ask)

    def _admit(self, held: Held, service: String, ask: WriteAsk) raises WriteError:
        if ask.needs_records() and not self._backend[].keeps_write_records():
            raise WriteError.unrecorded()
        ask.admits(held.record_of(service).generation)

    def _digests_of(self, desired: Desired) -> Optional[_Digests]:
        var release = desired.release()
        if not release:
            return Optional[_Digests]()
        return Optional[_Digests](_Digests(desired.version.copy(), release.take()))

    def _replace[
        K: Keep
    ](
        self, service: String, var desired: Desired, var digests: Optional[_Digests], keep: K
    ) raises StoreError -> Recorded:
        var staged = self._staged(service, desired^, digests^, Optional[Kept](), Optional[WriteId](), keep, False)
        return self.commit_staged(staged^)

    # ---- staging ---------------------------------------------------------------------------------

    def stage[K: Keep](self, service: String, var desired: Desired, keep: K) -> Staged[Self.B]:
        """`service`'s state staged under the writers' lock, to be committed with the operations state's entries (a force):
        no edit is begun, and nothing is committed."""
        var digests = self._digests_of(desired)
        return self._staged(service, desired^, digests^, Optional[Kept](), Optional[WriteId](), keep, True)

    def stage_group_set[
        K: Keep
    ](
        self,
        groups: List[GroupName],
        package: String,
        desired: Desired,
        var release: Optional[Kept],
        keep: K,
        ask: WriteAsk,
    ) raises WriteError -> Staged[Self.B]:
        """The desired version of `package` in each of `groups`, set to `desired`'s, staged under the writers' lock with the
        operations state's change (a force of a host group's package, `stage_group_set` of desired_groups.rs): each group's
        generation is raised (1 for a group with none), the version it replaces is kept (the one it had when that is
        another, else the one it had replaced), and the write id is the ask's; `release` and the digest of `desired` are
        recorded as the registry records them, `keep` keeping the versions it names past the cap. Nothing is committed.
        Raises `WriteError.CONFLICT` when the write names a generation, and it is not that of a group's desired version of
        the package (0 before the first write): nothing is staged and the lock is let go."""
        var staged = self._staging_with_ops()
        for i in range(len(staged.after.host_groups.groups)):
            var name = staged.after.host_groups.groups.key_at(i)
            var listed = False
            for j in range(len(groups)):
                if groups[j].as_str() == name:
                    listed = True
            if not listed:
                continue
            var group = staged.after.host_groups.groups.value_at(i)
            var old = group.desired.get(package)
            var seen = UInt64(0)
            if old:
                seen = old.value().generation
            try:
                ask.admits(seen)
            except why:
                staged^.abandon()
                raise why^
            var replaced = Optional[Version]()
            var generation = UInt64(1)
            if old:
                replaced = old.value().replaced_version.copy()
                if old.value().version != desired.version:
                    replaced = Optional[Version](old.value().version.copy())
                generation = old.value().generation
                if generation != UInt64.MAX:
                    generation += 1
            var write_id = Optional[String]()
            if ask.write_id:
                write_id = Optional[String](ask.write_id.value().as_str())
            _ = group.desired.insert(package, GroupDesired(desired.version.copy(), generation, write_id^, replaced^))
            _ = staged.after.host_groups.groups.insert(name, group^)
        if release:
            var book = staged.after.releases.get(package)
            var made = OrderedMap[Kept]()
            if book:
                made = book.take()
            record_release(made, desired.version, release.take(), keep)
            _ = staged.after.releases.insert(package, made^)
        var wanted = desired.release()
        if wanted:
            var registry = staged.after.digests_of(package)
            registry.record(desired.version, wanted.take(), keep)
            _ = staged.after.digests.insert(package, registry^)
        return staged^

    def set_group_version(self, name: GroupName, package: String, version: Version) raises StoreError -> Recorded:
        """Sets the desired version of `package` in the group `name` to `version`, as a rollback does (`set_group_version`
        of desired_groups.rs): the group's generation is raised, the version it replaces is kept, and the write names no id.
        Nothing changes for a package the group has no desired version for. Raises `StoreError`, as `set`: on `IO` nothing
        changed."""
        var staged = self._staging()
        var found = staged.after.host_groups.groups.get(name.as_str())
        if found:
            var group = found.take()
            var wanted = group.desired.get(package)
            if wanted:
                var one = wanted.take()
                one.replaced_version = Optional[Version](one.version.copy())
                one.version = version.copy()
                if one.generation != UInt64.MAX:
                    one.generation += 1
                one.write_id = Optional[String]()
                _ = group.desired.insert(package, one^)
                _ = staged.after.host_groups.groups.insert(name.as_str(), group^)
        return self.commit_staged(staged^)

    def stage_open(self) -> Staged[Self.B]:
        """The desired state staged under the writers' lock with nothing changed: the caller edits `after` (the
        repositories, the host groups), and the operations store commits it with its entries."""
        return self._staging_with_ops()

    def _staged[
        K: Keep
    ](
        self,
        service: String,
        var desired: Desired,
        var digests: Optional[_Digests],
        var kept: Optional[Kept],
        var id: Optional[WriteId],
        keep: K,
        with_ops: Bool,
    ) -> Staged[Self.B]:
        var staged: Staged[Self.B]
        if with_ops:
            staged = self._staging_with_ops()
        else:
            staged = self._staging()
        if self._backend[].keeps_write_records():
            var old = Optional[Replaced]()
            var before = staged.before.desired.get(service)
            if before:
                old = Optional[Replaced](Replaced(before.value().version.copy(), before.value().min_up.copy()))
            var record = staged.before.record_of(service).after(old^, desired.version, id^)
            _ = staged.after.records.insert(service, record^)
        if kept:
            var book = staged.after.releases.get(service)
            var made = OrderedMap[Kept]()
            if book:
                made = book.take()
            record_release(made, desired.version, kept.take(), keep)
            _ = staged.after.releases.insert(service, made^)
        _ = staged.after.desired.insert(service, desired^)
        if digests:
            var registry = staged.after.digests_of(service)
            var put = digests.take()
            registry.record(put.version, put.release.copy(), keep)
            _ = staged.after.digests.insert(service, registry^)
        return staged^

    def _staging(self) -> Staged[Self.B]:
        """The change staged under the writers' lock in an edit begun there (`Scope.DESIRED`): what the edit read afresh is
        taken into memory first."""
        var guard = self._writing.hold(self._who())
        var edit = Optional[Edit[Self.B.Txn]]()
        var failed = Optional[BackendError]()
        try:
            var begun = self._backend[].begin(Scope.DESIRED)
            var fresh = begun.take_desired()
            if fresh:
                self._cell[].mutex.lock()
                self._cell[].held = fresh.take()
                self._cell[].mutex.unlock()
            edit = Optional[Edit[Self.B.Txn]](begun^)
        except e:
            failed = Optional[BackendError](e^)
        return Staged[Self.B](self._cell.copy(), guard^, self._held(), edit^, failed^)

    def _staging_with_ops(self) -> Staged[Self.B]:
        """The change staged under the writers' lock on memory, its edit left to the operations store."""
        var guard = self._writing.hold(self._who())
        return Staged[Self.B](
            self._cell.copy(), guard^, self._held(), Optional[Edit[Self.B.Txn]](), Optional[BackendError]()
        )

    def commit_staged(self, var staged: Staged[Self.B]) raises StoreError -> Recorded:
        """Commits what `staged` changes of the desired state, and takes it into memory only when it landed. A stage that
        changes nothing commits nothing (`Recorded.UNCHANGED`); a commit the backend refuses leaves memory as it was."""
        if not staged.part_changed():
            staged^.abandon()
            return Recorded.UNCHANGED
        var begin_failed = staged.take_begin_error()
        if begin_failed:
            raise begin_failed.take().into_store()
        var edit = staged.take_edit()
        var change = Commit()
        change.desired = Optional[Pair[Held]](Pair[Held](staged.before.copy(), staged.after.copy()))
        var via = Via[Self.B](self._backend.copy())
        var failure = Optional[StoreError]()
        try:
            if edit:
                var open = edit.take()
                open^.commit_or(change, via)
            else:
                var passing = Edit[Self.B.Txn].passing()
                passing^.commit_or(change, via)
        except e:
            failure = Optional[StoreError](e^.into_store())
        if failure:
            if failure.value().kind == StoreError.NOT_SYNCED:
                staged^.finish()
            else:
                staged^.abandon()
            raise failure.take()
        staged^.finish()
        return Recorded.WRITTEN

    def refresh(self):
        """Reads the desired state again when the backend's rows moved on since memory's copy was read, unless a change
        holds the writers' lock (it reads its part afresh itself)."""
        var guard = self._writing.try_hold(self._who())
        if not guard:
            return
        try:
            var fresh = self._backend[].reload(Part.DESIRED)
            if fresh.desired:
                self._cell[].mutex.lock()
                self._cell[].held = fresh.desired.take()
                self._cell[].mutex.unlock()
        except e:
            warn["the desired state could not be read again", "hostkeeper_coordinator_store.desired_store"](
                Field("why", ArgStr(String(e)))
            )
        guard.value().release()

    # ---- the decision's seams --------------------------------------------------------------------

    def hold_writers(self, who: UInt64) -> Writing:
        """The writers' lock taken for `who`, which the decision that holds it chose: a change `who` makes takes it again."""
        return self._writing.hold(who)

    def take_decided(self, var held: Held):
        """Memory takes `held`, the state a decision read afresh."""
        self._cell[].mutex.lock()
        self._cell[].held = held^
        self._cell[].mutex.unlock()

    def held_copy(self) -> Held:
        """A copy of the state in memory, for a decision to put back (`rewind`)."""
        return self._held()

    def rewind(self, var held: Held):
        """Memory takes `held` back, the copy a decision that did not land took."""
        self.take_decided(held^)


def _before(a_service: String, a_version: String, b_service: String, b_version: String) -> Bool:
    """Whether `(a_service, a_version)` sorts before `(b_service, b_version)` by the bytes of the names."""
    if a_service != b_service:
        return key_less(a_service, b_service)
    return key_less(a_version, b_version)
