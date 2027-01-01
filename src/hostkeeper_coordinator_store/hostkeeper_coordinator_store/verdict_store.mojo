# =============================================================================
# verdict_store.mojo -- the verdicts acknowledged and counted, in memory over a backend.
# =============================================================================
#
# The port of `VerdictFile` of crates/hostkeeper-coordinator/src/verdict_file.rs (the types and `parse` are verdicts.mojo's):
# the last verdict acknowledged to each host of each service (`standing`) and the verdicts counted toward an automatic
# rollback (`counted`). A change is committed to the backend before it is in memory, and nothing is committed when nothing
# changes, so a heartbeat that resends the verdict it sent before costs no write.
#
# Differences from the Rust:
# - the store is generic over its backend, as `OpsStore` and `DesiredStore` are, and shares the backend behind an `ArcPointer`;
#   `VerdictFile::volatile` is `volatile_verdicts`, a store over a fresh `Fake`; `open(path)` is the files backend's (D5);
# - `Heard` carries a flag the caller sets: whether the verdict stands for nothing (the verdict of a `clear_record` order or of
#   a force the coordinator ordered by itself, which fleet's `clear_record` and `auto_force` read and this package does not);
# - `take_landed` (laying a commit of unknown outcome that landed over memory) is not ported, as H8's stores do not port it.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, warn

from sync import SpinMutex

from hostkeeper_wire import HostId, UpdateResult

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.edit import Edit, Part, Scope
from hostkeeper_coordinator_store.errors import StoreError, VerdictsError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.verdicts import Counted, Held, Kept
from hostkeeper_coordinator_store.via import Via


struct VerdictCell(Movable):
    """What the verdict store keeps in memory, under a lock of its own that holds nothing else."""

    var mutex: SpinMutex
    var held: Held

    def __init__(out self, var held: Held):
        self.mutex = SpinMutex()
        self.held = held^


struct Heard(Copyable, Movable):
    """What one heartbeat said of a service's verdict: the service, and the host's `last_update` for it as the heartbeat
    carried it."""

    var service: String
    """The service."""
    var last: Optional[UpdateResult]
    """The verdict, if the heartbeat carried one."""
    var stands_for_nothing: Bool
    """Whether it is the verdict of a `clear_record` order or of a force the coordinator ordered by itself: it never stands
    for the host, and `record` skips it."""

    def __init__(out self, var service: String, var last: Optional[UpdateResult], stands_for_nothing: Bool = False):
        self.service = service^
        self.last = last^
        self.stands_for_nothing = stands_for_nothing


struct ServiceCounted(Copyable, Movable):
    """The verdicts the fleet counts of one service."""

    var service: String
    var verdicts: List[Counted]

    def __init__(out self, var service: String, var verdicts: List[Counted]):
        self.service = service^
        self.verdicts = verdicts^


struct CountedBy(Copyable, Movable):
    """One verdict counted: the service, the host and its report."""

    var service: String
    var node_id: HostId
    var report: UpdateResult

    def __init__(out self, var service: String, var node_id: HostId, var report: UpdateResult):
        self.service = service^
        self.node_id = node_id^
        self.report = report^


def _ackable(report: UpdateResult) -> Bool:
    """Whether `report` names its order and try, which an ack needs."""
    return Bool(report.order_id) and Bool(report.order_try)


def _verdicts_error(var why: BackendError) -> VerdictsError:
    """The backend's error as the verdicts' own."""
    if why.kind == BackendError.VERDICTS:
        return why.verdicts.copy()
    return VerdictsError.io(why^.into_store())


def _standing_of(held: Held, service: String, host: HostId) -> Optional[UpdateResult]:
    var kept = held.services.get(service)
    if not kept:
        return Optional[UpdateResult]()
    return kept.value().standing.get(host.as_str())


def _changes(held: Held, host: HostId, heard: List[Heard], counted: List[ServiceCounted]) -> Bool:
    """Whether `record` of `heard` and `counted` from `host` changes `held`: looked up entry by entry, so a heartbeat that
    changes nothing costs no copy of the store."""
    for i in range(len(heard)):
        if heard[i].stands_for_nothing:
            continue
        var now = _standing_of(held, heard[i].service, host)
        if heard[i].last:
            var report = heard[i].last.value().copy()
            if _ackable(report):
                if not now or now.value() != report:
                    return True
            elif now:
                return True
    for i in range(len(counted)):
        var kept = held.services.get(counted[i].service)
        var have = List[Counted]()
        if kept:
            have = kept.value().counted.copy()
        if len(have) != len(counted[i].verdicts):
            return True
        for j in range(len(have)):
            if have[j].node_id != counted[i].verdicts[j].node_id or have[j].report != counted[i].verdicts[j].report:
                return True
    return False


struct VerdictFile[B: Backend](Movable):
    """The verdicts stored, and the backend a change of them is committed to."""

    var _backend: ArcPointer[Self.B]
    var _cell: ArcPointer[VerdictCell]

    def __init__(out self, var backend: Self.B, var held: Held):
        self._backend = ArcPointer[Self.B](backend^)
        self._cell = ArcPointer[VerdictCell](VerdictCell(held^))

    @staticmethod
    def over(var backend: Self.B, var held: Held) -> Self:
        """The verdicts `held`, as loaded from `backend`, to which their changes are committed."""
        return Self(backend^, held^)

    def _held(self) -> Held:
        self._cell[].mutex.lock()
        var out = self._cell[].held.copy()
        self._cell[].mutex.unlock()
        return out^

    def standing(self, service: String, host: HostId) -> Optional[UpdateResult]:
        """The last verdict about `service` acknowledged to `host`, if one stands."""
        self._cell[].mutex.lock()
        var out = _standing_of(self._cell[].held, service, host)
        self._cell[].mutex.unlock()
        return out^

    def counted(self) -> List[CountedBy]:
        """Every verdict counted: the service, the host and its report."""
        var held = self._held()
        var out = List[CountedBy]()
        for i in range(len(held.services)):
            var kept = held.services.value_at(i)
            for j in range(len(kept.counted)):
                out.append(CountedBy(held.services.key_at(i), kept.counted[j].node_id.copy(), kept.counted[j].report.copy()))
        return out^

    def _begin(self) raises VerdictsError -> Edit[Self.B.Txn]:
        """Begins the edit of a heartbeat's change of the verdicts (`Scope.VERDICTS`: it never waits for the gate), and takes
        into memory what it read afresh. The caller holds the lock of the cell. Raises when no edit can be begun now (the
        gate is held, the store is lost): the host's next heartbeat says its verdicts again."""
        try:
            var edit = self._backend[].begin(Scope.VERDICTS)
            var fresh = edit.take_verdicts()
            if fresh:
                self._cell[].held = fresh.take()
            return edit^
        except e:
            raise _verdicts_error(e^)

    def _commit(self, var edit: Edit[Self.B.Txn], before: Held, after: Held) raises VerdictsError:
        """Commits `after` in place of `before` through `edit`."""
        var change = Commit()
        change.verdicts = Optional[Pair[Held]](Pair[Held](before.copy(), after.copy()))
        var via = Via[Self.B](self._backend.copy())
        try:
            edit^.commit_or(change, via)
        except e:
            raise _verdicts_error(e^)

    def supersede(self, service: String, host: HostId) raises VerdictsError:
        """Forgets the verdict about `service` that stands for `host`, if one does: a later heartbeat of the host showed it
        superseded. Written before it is gone from memory; raises when it was not written, and nothing changed in memory."""
        self._cell[].mutex.lock()
        try:
            self._supersede_locked(service, host)
        except e:
            self._cell[].mutex.unlock()
            raise e^
        self._cell[].mutex.unlock()

    def _supersede_locked(self, service: String, host: HostId) raises VerdictsError:
        var edit = self._begin()
        var next = self._cell[].held.copy()
        var kept = next.services.get(service)
        if kept:
            var one = kept.take()
            _ = one.standing.remove(host.as_str())
            _ = next.services.insert(service, one^)
        _retain_nonempty(next)
        self._commit(edit^, self._cell[].held, next)
        self._cell[].held = next^

    def record(self, host: HostId, heard: List[Heard], counted: List[ServiceCounted]) raises VerdictsError:
        """Stores what a heartbeat of `host` said: each verdict `heard` that can be acknowledged stands for the host in
        place of the one before, one that cannot ends it, and a service the host said nothing of keeps its own; `counted`
        replaces the verdicts counted of each service it names. Written before it is in memory, and only when it changes
        something; raises when it was not written, and nothing changed in memory."""
        self._cell[].mutex.lock()
        try:
            self._record_locked(host, heard, counted)
        except e:
            self._cell[].mutex.unlock()
            raise e^
        self._cell[].mutex.unlock()

    def _record_locked(self, host: HostId, heard: List[Heard], counted: List[ServiceCounted]) raises VerdictsError:
        if not _changes(self._cell[].held, host, heard, counted):
            return
        var edit = self._begin()
        var next = self._cell[].held.copy()
        for i in range(len(heard)):
            if heard[i].stands_for_nothing:
                continue
            var kept = next.services.get(heard[i].service).or_else(Kept())
            if heard[i].last:
                var report = heard[i].last.value().copy()
                if _ackable(report):
                    _ = kept.standing.insert(host.as_str(), report^)
                else:
                    _ = kept.standing.remove(host.as_str())
            _ = next.services.insert(heard[i].service, kept^)
        for i in range(len(counted)):
            var kept = next.services.get(counted[i].service).or_else(Kept())
            kept.counted = counted[i].verdicts.copy()
            _ = next.services.insert(counted[i].service, kept^)
        _retain_nonempty(next)
        self._commit(edit^, self._cell[].held, next)
        self._cell[].held = next^

    # ---- the decision's seams --------------------------------------------------------------------

    def take_decided(self, var held: Held):
        """Takes `held`, the verdicts a heartbeat's decision read afresh under the gate, into memory."""
        self._cell[].mutex.lock()
        self._cell[].held = held^
        self._cell[].mutex.unlock()

    def copy(self) -> Held:
        """The verdicts in memory, which a decision that does not land puts back."""
        return self._held()

    def refresh(self):
        """Reads the verdicts again when the backend's rows moved on since memory's copy was read; not while a change holds
        them, which reads the part afresh itself."""
        if not self._cell[].mutex.try_lock():
            return
        try:
            var fresh = self._backend[].reload(Part.VERDICTS)
            if fresh.verdicts:
                self._cell[].held = fresh.verdicts.take()
        except e:
            warn["the verdicts could not be read again", "hostkeeper_coordinator_store.verdict_store"](
                Field("why", ArgStr(String(e)))
            )
        self._cell[].mutex.unlock()


def _retain_nonempty(mut held: Held):
    """Drops the services that hold no standing and no counted verdict."""
    var kept = List[String]()
    for i in range(len(held.services)):
        if not held.services.value_at(i).is_empty():
            kept.append(held.services.key_at(i))
    var all = held.services.keys()
    for i in range(len(all)):
        var keep = False
        for j in range(len(kept)):
            if kept[j] == all[i]:
                keep = True
        if not keep:
            _ = held.services.remove(all[i])


def volatile_verdicts() -> VerdictFile[Fake]:
    """A store that keeps the verdicts in memory only, for a coordinator with no state file: a fake backend, each write taken
    as done (`VerdictFile::volatile`)."""
    return VerdictFile[Fake].over(Fake(), Held())
